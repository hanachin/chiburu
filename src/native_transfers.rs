//! The exit status selects a continuation with the exact source tag and value.
use crate::{expr::{Encoding, Types}, machine::{Machine, ReturnTo}, value::Value};
use std::{collections::{BTreeMap, BTreeSet}, rc::Rc};

/// The dynamic caller determines whether a non-local exit can resume.
/// Keep this in the native signature so that an uncaught exit is never
/// reused in a call whose rescue or ensure can inspect the edited array.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Targets {
    pub(crate) tags: BTreeSet<Rc<str>>,
    pub(crate) terminal_raise: bool,
}

pub(crate) fn raises_terminate(machine: &Machine) -> bool {
    crate::load_hints::inputs::throw_targets();
    let terminal = match &machine.native_frame {
        Some(frame) => frame.transfer_targets.terminal_raise,
        None => matches!(machine.entry_result, Some(crate::application::EntryResult::Text)),
    };
    terminal && !machine.may_resume_on_raise()
}

pub(crate) fn targets(machine: &Machine) -> Targets {
    let terminal_raise = raises_terminate(machine);
    let mut tags = machine.native_frame.as_ref().map(|frame| frame.transfer_targets.tags.clone()).unwrap_or_default();
    tags.extend(machine.stack.iter().filter_map(|frame| match &frame.return_to {
        ReturnTo::Catch(Value::Symbol(tag)) => Some(tag.clone()),
        _ => None,
    }));
    Targets { tags, terminal_raise }
}

pub(crate) fn has_target(machine: &Machine, tag: &str) -> bool {
    crate::load_hints::inputs::throw_targets();
    machine.stack.iter().rev().any(|frame| matches!(
        &frame.return_to, ReturnTo::Catch(Value::Symbol(name)) if name.as_ref() == tag
    )) || machine.native_frame.as_ref().is_some_and(|frame| frame.transfer_targets.tags.contains(tag))
}

// Lexical returns occupy a separate status, disjoint from every Ruby Symbol.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, serde::Serialize)]
#[serde(untagged)]
pub(crate) enum Exit {
    Tag(Rc<str>),
    Home,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Throws {
    tags: BTreeMap<Exit, Payload>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Payload {
    pub(crate) types: Types,
    pub(crate) encoding: Option<Encoding>,
    pub(crate) array_values: Option<Types>,
    pub(crate) array_shape: Option<crate::array_facts::Shape>,
    pub(crate) hash_values: Option<Types>,
    pub(crate) regions: Option<crate::heap_regions::Regions>,
    pub(crate) unknown_regions: bool,
}

impl Throws {
    pub(crate) fn observe(&mut self, tag: Exit, payload: Payload) {
        self.tags.entry(tag).and_modify(|old| {
            if payload.types.contains(Types::BYTES) {
                if !old.types.contains(Types::BYTES) {
                    old.encoding = payload.encoding;
                } else if old.encoding != payload.encoding {
                    old.encoding = None;
                }
            }
            if payload.types.contains(Types::ARRAY) {
                if !old.types.contains(Types::ARRAY) {
                    old.array_shape = payload.array_shape.clone();
                } else {
                    old.array_shape = old.array_shape.as_ref().zip(payload.array_shape.as_ref())
                        .and_then(|(left, right)| left.join(right));
                }
            }
            old.types = old.types.union(payload.types);
            let union = |left: Option<Types>, right: Option<Types>| match (left, right) {
                (Some(left), Some(right)) => Some(left.union(right)),
                (left, right) => left.or(right),
            };
            old.array_values = union(old.array_values, payload.array_values);
            old.hash_values = union(old.hash_values, payload.hash_values);
            if let Some(regions) = &payload.regions {
                old.regions = Some(old.regions.as_ref().map_or_else(|| regions.clone(), |old| old.join(regions)));
            }
            old.unknown_regions |= payload.unknown_regions;
        }).or_insert(payload);
    }

    pub(crate) fn cases(&self) -> impl Iterator<Item = (&Exit, &Payload)> {
        self.tags.iter()
    }
}

pub(crate) fn exit(transfer: &Value) -> Option<Exit> {
    let Value::Transfer { kind, target, .. } = transfer else { return None };
    match (kind.as_ref(), target.as_ref()) {
        ("throw", Value::Symbol(tag)) => Some(Exit::Tag(tag.clone())),
        ("lexical_return", Value::Nil) => Some(Exit::Home),
        _ => None,
    }
}

pub(crate) fn known_throw(transfer: &Value) -> bool {
    exit(transfer).is_some()
}
