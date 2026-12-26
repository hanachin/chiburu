//! The exit status selects a continuation with the exact source tag and value.
use crate::{expr::{Encoding, Types}, machine::{Machine, ReturnTo}, value::Value};
use std::{collections::{BTreeMap, BTreeSet}, rc::Rc};

pub(crate) fn targets(machine: &Machine) -> BTreeSet<Rc<str>> {
    crate::load_hints::inputs::throw_targets();
    let mut targets = machine.native_frame.as_ref().map(|frame| frame.throw_targets.clone()).unwrap_or_default();
    targets.extend(machine.stack.iter().filter_map(|frame| match &frame.return_to {
        ReturnTo::Catch(Value::Symbol(tag)) => Some(tag.clone()),
        _ => None,
    }));
    targets
}

pub(crate) fn has_target(machine: &Machine, tag: &str) -> bool {
    crate::load_hints::inputs::throw_targets();
    machine.stack.iter().rev().any(|frame| matches!(
        &frame.return_to, ReturnTo::Catch(Value::Symbol(name)) if name.as_ref() == tag
    )) || machine.native_frame.as_ref().is_some_and(|frame| frame.throw_targets.contains(tag))
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Throws {
    tags: BTreeMap<Rc<str>, Payload>,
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
    pub(crate) fn observe(&mut self, tag: Rc<str>, payload: Payload) {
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

    pub(crate) fn cases(&self) -> impl Iterator<Item = (&Rc<str>, &Payload)> {
        self.tags.iter()
    }
}

pub(crate) fn known_throw(transfer: &Value) -> bool {
    matches!(
        transfer,
        Value::Transfer { kind, target, .. }
            if kind.as_ref() == "throw" && matches!(target.as_ref(), Value::Symbol(_))
    )
}
