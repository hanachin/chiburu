//! Scalarize private Instance bindings at an outlined source call.
use crate::{
    expr::{self, Types},
    machine::{Call, Machine},
    opcode::Opcode,
    state::State,
    value::Value,
};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Binding {
    receiver: Value,
    field: String,
}

#[derive(Debug)]
pub(crate) struct Bindings {
    receiver: Value,
    fields: indexmap::IndexSet<String>,
}

/// A private field whose presence and value crossed a region separately.
/// Both values are snapshots. Shallow copies can share the snapshots and
/// later assignments replace the field in just one Instance.
const OPTIONAL_SLOT: &str = "optional-instance-slot";

pub(crate) fn slot_value(value: &Value) -> &Value {
    match value {
        Value::Record(kind, parts) if kind.as_ref() == OPTIONAL_SLOT => &parts[0],
        _ => value,
    }
}

pub(crate) fn slot_presence(value: &Value) -> Value {
    match value {
        Value::Record(kind, parts) if kind.as_ref() == OPTIONAL_SLOT => parts[1].clone(),
        _ => Value::Bool(true),
    }
}

pub(crate) fn slot(value: Value, present: Value) -> Option<Value> {
    match present {
        Value::Bool(false) => None,
        Value::Bool(true) => Some(value),
        test => Some(Value::Record(OPTIONAL_SLOT.into(), std::rc::Rc::new(vec![value, test]))),
    }
}

#[derive(PartialEq, Eq)]
pub(crate) struct Slot {
    name: String,
    optional: bool,
}

impl Slot {
    pub(crate) fn name(&self) -> &str {
        &self.name
    }

    pub(crate) fn optional(&self) -> bool {
        self.optional
    }
}

/// Receiver inputs and the single binding returned by a native body.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Projection {
    pub(crate) class: String,
    pub(crate) graph: crate::projection_reads::Graph,
    pub(crate) object_inputs: bool,
    // The sole Ruby argument is the same request environment that the
    // isolated body reconstructs from the learned key demands.
    pub(crate) environment_argument: bool,
    // Ordered keyword names are part of the call signature. Their values
    // follow the positional arguments, before the projected receiver fields.
    pub(crate) keywords: Vec<Value>,
    pub(crate) field: Option<String>,
}

impl Projection {
    pub(crate) fn candidate(machine: &Machine, call: &Call) -> Option<(Self, Binding, Vec<Value>)> {
        // General bindings are discovered from a completed inline region.
        crate::recursive_methods::observe_restart_admission(machine, call.rid);
        if !machine.native_admission.borrow().selected(call.rid)
            || (machine.native_frame.is_some() && !crate::return_region::native_body(machine))
            || crate::control_context::active(&machine.stack) != Value::Nil
        {
            return None;
        }
        let [argument] = call.args.as_slice() else { return None };
        if !matches!(machine.resolve(argument), Value::Dynamic { types, .. }
            if types.contains(Types::BYTES) && types.subset(Types::OPTIONAL_BYTES))
        {
            return None;
        }
        let binding = Bindings::candidate(machine, call)?.single()?;
        let receiver = machine.state.object(&call.receiver).ok()?;
        let pass = machine.native_admission.borrow();
        if pass.fields.writable(call.rid).any(|path| path.as_slice() != [binding.field.as_str()]) {
            return None;
        }
        let (graph, arguments) = crate::projection_reads::Graph::capture(
            &machine.state, &call.receiver, pass.fields.paths(call.rid),
            |value| crate::recursive_methods::projected_field(machine, value),
        )?;
        Some((Self { class: receiver.class.clone(), graph, keywords: vec![], field: Some(binding.field.clone()), object_inputs: false, environment_argument: false }, binding, arguments))
    }

    pub(crate) fn array_result_mode() -> &'static str {
        static MODE: std::sync::OnceLock<&str> = std::sync::OnceLock::new();
        MODE.get_or_init(|| match std::env::var("CHIBURU_PROJECTED_ARRAY_RESULTS").as_deref() {
            Ok("1") => "1",
            Ok("shared-hash") => "shared-hash",
            Ok("late") => "late",
            _ => "0",
        })
    }

    /// Consider source methods that assemble an Array on a receiver holding a
    /// Hash subclass. The isolated body must still prove the actual return.
    pub(crate) fn array_result(
        machine: &Machine, call: &Call, record: &crate::flow::Record, receiver: &crate::state::Instance,
    ) -> bool {
        let mode = Self::array_result_mode();
        if mode == "0" || !call.args.is_empty()
            || !record.catch_handlers.is_empty() || !record.children.is_empty()
        {
            return false;
        }
        let [.., array, ret] = record.instructions.as_slice() else { return false };
        if !matches!(array.op, Opcode::Array | Opcode::Array2) || ret.op != Opcode::Return
            || array.args.first() != ret.args.first()
        {
            return false;
        }
        let mut has_subclass = false;
        for id in receiver.ivars.values().filter_map(|value| value.local().ok()) {
            let Some(field) = machine.state.heap.get(&id) else { continue };
            if field.kind == "Hash" && field.class != "Hash" {
                has_subclass = true;
                if mode == "shared-hash" && !machine.state.runtime_hashes.contains_key(&id) {
                    return false;
                }
            }
        }
        has_subclass
    }

    pub(crate) fn shared(
        machine: &Machine, call: &Call, paths: &std::collections::BTreeSet<crate::projection_reads::Path>,
        object_inputs: bool,
    ) -> Option<(Self, Vec<Value>)> {
        let receiver = machine.state.object(&call.receiver).ok()?;
        let lift_scalars = Self::array_result_mode() == "late"
            && machine.records.get(&call.rid).is_some_and(|record| Self::array_result(machine, call, record, receiver));
        let (graph, arguments) = crate::projection_reads::Graph::capture_inputs(
            &machine.state, &call.receiver, paths, if object_inputs { &call.args } else { &[] },
            machine.native_admission.borrow().fields.arguments(call.rid),
            lift_scalars,
            |value| {
                use crate::recursive_methods::Kind;
                let (kind, actual) = crate::recursive_methods::projected_field(machine, value)?;
                let kind = if lift_scalars {
                    match kind {
                        // Keep a small over-approximation so that neighboring
                        // inputs can share the proof without a broad domain.
                        Kind::ProjectedInt { types: Types::INT, low, high } if (low & !3) == (high & !3) =>
                            Kind::ProjectedInt { types: Types::INT, low: low & !3, high: high | 3 },
                        kind => kind,
                    }
                } else { kind };
                Some((kind, actual))
            },
        )?;
        Some((Self { class: receiver.class.clone(), graph, keywords: vec![], field: None, object_inputs,
            environment_argument: call.args == [Value::Environment] }, arguments))
    }

    pub(crate) fn observe(
        machine: &Machine, call: &Call, capture: &crate::projection_reads::Capture, needs_collection: bool,
    ) {
        let [argument] = call.args.as_slice() else { return };
        if capture.reads == capture.writes
            || !matches!(machine.resolve(argument), Value::Dynamic { types, .. }
                if types.contains(Types::BYTES) && types.subset(Types::OPTIONAL_BYTES))
        {
            return;
        }
        let Some(binding) = Bindings::candidate(machine, call).and_then(Bindings::single) else { return };
        if capture.writes.iter().any(|path| path.as_slice() != [binding.field.as_str()]) {
            return;
        }
        let graph = crate::projection_reads::Graph::capture(
            &machine.state, &call.receiver, &capture.reads,
            |value| crate::recursive_methods::projected_field(machine, value),
        );
        if graph.is_some_and(|(graph, _)| !needs_collection
            || graph.parameters.iter().any(crate::recursive_methods::Kind::collection))
        {
            let mut pass = machine.native_admission.borrow_mut();
            pass.select_binding(call.rid, capture);
        }
    }

    pub(crate) fn verify_exit(
        &self, machine: &Machine, formal: &crate::projection_reads::Formal,
        completion: &crate::machine::Completion, arguments: &[Value],
    ) -> Result<(), crate::builtins::Failure> {
        use crate::machine::Completion;
        let Some(field) = &self.field else {
            if let (Completion::Raise(_), Some(saved)) = (completion, &self.graph.saved) {
                if let Some(exit) = saved.terminal_state(&machine.state, formal)? {
                    return formal.verify(&exit, None, false);
                }
            }
            return formal.verify(&machine.state, None, false);
        };
        match completion {
            Completion::Return(result) => {
                formal.verify(&machine.state, Some(field), true)?;
                let object = machine.state.object(&formal.receiver())?;
                if object.ivars.get(field).map(|value| machine.resolve(value)).as_ref() != Some(result)
                    || !expr::types(result).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES))
                    || !crate::return_region::private_string(
                        &machine.expressions.borrow(), result, 0, arguments, 0,
                    )
                {
                    return Err(format!("native binding return must be the assigned private value: {result:?}").into());
                }
            }
            Completion::Raise(_) => formal.verify(&machine.state, Some(field), false)?,
            _ => return Err("native binding changes receiver on abrupt completion".into()),
        }
        Ok(())
    }
}

/// Prepare shared storage on a speculative caller copy. Only field paths
/// demanded by the analyzed source may be replaced by runtime cells.
pub(crate) fn prepare_fields(
    machine: &mut Machine, receiver: &Value, paths: impl IntoIterator<Item = impl AsRef<[String]>>,
    fresh: &mut Vec<crate::projection_reads::inputs::Fresh>,
    domains: &std::collections::BTreeMap<crate::projection_reads::Path, Option<crate::request_environment::Domain>>,
) -> Result<Vec<crate::runtime_hashes::Allocation>, crate::builtins::Failure> {
    let mut allocations = Vec::new();
    'path: for path in paths {
        let path = path.as_ref();
        let (field, parents) = path.split_last().ok_or("empty source field path")?;
        if path.iter().any(|part| part.starts_with(':')) {
            // Selected Hash edges are read-only. Retain the complete
            // caller state for writes through any of their aliases.
            if domains.contains_key(path) {
                return Err("write through a projected Hash needs the caller".into());
            }
            let mut owner = receiver;
            for part in path {
                machine.check_projected_field(owner, part, false)?;
                let Ok(object) = machine.state.object(owner) else { break };
                let Some(next) = crate::projection_reads::field_value(object, part) else { break };
                owner = next;
            }
            continue;
        }
        let mut owner = receiver;
        for name in parents {
            machine.check_projected_field(owner, name, false)?;
            let Some(next) = machine.state.object(owner)?.ivars.get(name) else { continue 'path };
            if !machine.state.object(next).is_ok_and(|object| object.kind == "Instance") {
                continue 'path;
            }
            owner = next;
        }
        let owner = owner.clone();
        machine.check_projected_field(&owner, field, domains.contains_key(path))?;
        let binding = machine.state.object(&owner)?.ivars.get(field).cloned();
        if let Some((_, current)) = binding.as_ref().and_then(crate::request_environment::shared) {
            if let Some(observed) = domains.get(path).copied().flatten().filter(|seen| current.union(*seen) != current) {
                if let Some((formal, _)) = machine.native_frame.as_ref().and_then(|frame| frame.projection.as_ref()) {
                    if formal.contains(&owner) {
                        return Err(formal.widen(&owner, field, observed));
                    }
                }
                return Err("source field requires a wider shared domain".into());
            }
            continue;
        }
        let Some(written) = domains.get(path) else {
            if let Some(value @ Value::Local(_)) = binding {
                if machine.state.object(&value).is_ok_and(|object| matches!(object.kind.as_str(), "Array" | "Hash")) {
                    if crate::projection_reads::request_symbol_hash(&machine.state, &value) {
                        continue;
                    }
                    let subclass = machine.state.object(&value).is_ok_and(|object| object.kind == "Hash"
                        && object.class != "Hash" && crate::runtime_hashes::native_receiver(machine, &value).is_none());
                    let (_, pending) = if subclass {
                        // A nested Hash can outlive the projected method, for
                        // example when a handler edits a reply returned by
                        // its caller. Promoting it here erases exact keys and
                        // values from every later lookup and enumeration.
                        // Keep the call inline until storage is already shared.
                        if !parents.is_empty() {
                            return Err("nested Hash receiver needs the caller's exact entries".into());
                        }
                        crate::fresh_result::share_hash_receiver(machine, &value)?
                            .ok_or("source Hash receiver needs shared storage")?
                    } else {
                        crate::request_environment::represented(machine, &value)?
                    };
                    allocations.extend(pending);
                }
            }
            continue;
        };
        if machine.state.frozen.contains(&owner.local()?) {
            return Err("source field owner is frozen".into());
        }
        let present = binding.as_ref().map_or(Value::Bool(false), slot_presence);
        let value = binding.as_ref().map_or(&Value::Nil, slot_value);
        let (value, pending) = crate::request_environment::represented(machine, value)?;
        allocations.extend(pending);
        let initial = crate::request_environment::Domain::for_field(machine, &value, &present)
            .ok_or("source field value domain")?;
        let domain = written.map_or(initial, |observed| initial.union(observed));
        let (binding, allocation) = crate::request_environment::prepare_cell(
            machine, &value, present, domain,
        );
        if domain.candidates().is_some() {
            let (pointer, _) = crate::request_environment::shared(&binding).unwrap();
            fresh.push(crate::projection_reads::inputs::Fresh {
                pointer: pointer.clone(), owner: owner.clone(), field: field.clone(),
            });
        }
        crate::runtime_hashes::mark_escape(machine, &value);
        machine.state = machine.state.write(&owner, field, binding)?;
        allocations.push(allocation);
    }
    Ok(allocations)
}

/// Match the represented-integer arm of the native field ABI. A deferred
/// decimal can use it only when materializing it needs no new failure edge.
pub(crate) fn integer_value(machine: &Machine, value: &Value) -> Option<(Value, (i64, i64))> {
    let types = expr::types(value)?;
    if !types.contains(Types::INT) || !types.subset(Types::INT.union(Types::NIL)) {
        return None;
    }
    let value = match crate::decimal_integer::materialize(&mut machine.expressions.borrow_mut(), value) {
        Some((value, None)) => value,
        Some((_, Some(_))) => return None,
        None => value.clone(),
    };
    let present = match &value {
        Value::Dynamic { id, .. } => Value::Dynamic { id: *id, types: Types::INT },
        _ => value.clone(),
    };
    let (low, high) = machine.expressions.borrow().integer_interval(&present, 64)?;
    if low < crate::integer_limits::MINIMUM || high > crate::integer_limits::MAXIMUM {
        return None;
    }
    Some((value, (low as i64, high as i64)))
}

impl Bindings {
    pub(crate) fn candidate(machine: &Machine, call: &Call) -> Option<Self> {
        if (machine.array_callback_depth != 0 && !crate::return_region::native_body(machine))
            || call.closure != Value::Nil
            || call.block != Value::Nil
            || !call.keywords.is_empty()
        {
            return None;
        }
        let id = call.receiver.local().ok()?;
        let receiver = machine.state.object(&call.receiver).ok()?;
        if receiver.kind != "Instance" || machine.state.frozen.contains(&id) {
            return None;
        }
        let record = machine.records.get(&call.rid)?;
        if record.instructions.len() > 96
            || !record.instructions.iter().any(|ins| crate::flow::conditional(&ins.op))
            || crate::activation_cycles::reenters(
                call.rid, &call.receiver,
                machine.stack.iter().map(|frame| (frame.record.id, &frame.receiver)),
            )
        {
            return None;
        }
        let fields = record.instructions.iter().filter(|ins| ins.op == Opcode::SetIvar)
            .map(|ins| record.symbols.get(usize::try_from(*ins.args.get(1)?).ok()?).cloned())
            .collect::<Option<indexmap::IndexSet<_>>>()?;
        (!fields.is_empty()).then(|| Self { receiver: call.receiver.clone(), fields })
    }

    fn single(self) -> Option<Binding> {
        if self.fields.len() != 1 {
            return None;
        }
        Some(Binding { receiver: self.receiver, field: self.fields.into_iter().next()? })
    }

    pub(crate) fn entry_field<'a>(&self, state: &'a State, name: &str) -> Option<&'a Value> {
        state.object(&self.receiver).ok()?.ivars.get(name)
    }

    /// Check the order of existing fields and writes, then restore the input
    /// fields for the caller-state proof. Missing and nil have separate bits.
    pub(crate) fn restore(&self, entry: &State, exit: &Machine) -> Option<(State, Vec<(Slot, Value, Value)>)> {
        let before = entry.object(&self.receiver).ok()?;
        let after = exit.state.object(&self.receiver).ok()?;
        if !before.ivars.keys().eq(after.ivars.keys().take(before.ivars.len())) {
            return None;
        }
        let new_fields = self.fields.iter().filter(|name| !before.ivars.contains_key(*name));
        if !after.ivars.keys().skip(before.ivars.len()).eq(
            new_fields.clone().filter(|name| after.ivars.contains_key(*name)),
        ) {
            return None;
        }
        let stored = before.ivars.keys().filter(|name| self.fields.contains(*name))
            .chain(new_fields)
            .map(|name| {
                let previous = before.ivars.get(name);
                let optional = previous.is_none_or(|value| slot_presence(value) != Value::Bool(true));
                let (value, present) = after.ivars.get(name).map_or(
                    (Value::Nil, Value::Bool(false)),
                    |value| (exit.resolve(slot_value(value)), exit.resolve(&slot_presence(value))),
                );
                (Slot { name: name.clone(), optional }, value, present)
            }).collect();
        let restored = exit.state.update(&self.receiver, |object| {
            for name in &self.fields {
                if let Some(value) = before.ivars.get(name) {
                    object.ivars.insert(name.clone(), value.clone());
                } else {
                    object.ivars.shift_remove(name);
                }
            }
        }).ok()?;
        Some((restored, stored))
    }

    pub(crate) fn outputs(&self, slots: Vec<Slot>, values: Vec<Value>) -> Vec<(String, Value)> {
        let mut presence = values.iter().skip(slots.len());
        slots.into_iter().zip(&values).filter_map(|(slot, value)| {
            let present = if slot.optional {
                presence.next().expect("optional binding presence")
            } else {
                &Value::Bool(true)
            };
            self::slot(value.clone(), present.clone()).map(|value| (slot.name, value))
        }).collect()
    }

    pub(crate) fn store(&self, state: &State, values: Vec<(String, Value)>) -> Result<State, String> {
        state.update_ivars(&self.receiver, values)
    }
}

impl Binding {
    pub(crate) fn store(&self, state: &State, result: Value) -> Result<State, String> {
        state.write(&self.receiver, &self.field, result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::World;

    #[test]
    fn nested_hash_subclass_keeps_its_local_entries_until_shared() {
        let snapshot = serde_json::json!({
            "classes": {"Object": {"id": 1}}, "methods": {}, "objects": [], "ireps": []
        });
        let mut m = Machine::new(World::new(snapshot).unwrap()).unwrap();
        let (map, state) = m.state.allocate("Labels", "Hash", Default::default(), vec![]);
        let (item, state) = state.allocate("Item", "Instance", Default::default(), vec![]);
        let (owner, state) = state.allocate("Owner", "Instance", Default::default(), vec![]);
        m.state = state.write(&item, "@labels", map.clone()).unwrap()
            .write(&owner, "@item", item.clone()).unwrap();
        let nested = vec!["@item".to_string(), "@labels".to_string()];
        let prepare = |m: &mut Machine, target: &Value, path: &[String]| {
            prepare_fields(m, target, [path], &mut vec![], &Default::default())
        };
        assert!(prepare(&mut m, &owner, &nested).is_err());
        assert!(m.state.object(&map).is_ok());
        assert_eq!(prepare(&mut m, &item, &nested[1..]).unwrap().len(), 1);
        assert!(m.state.runtime_hashes.contains_key(&map.local().unwrap()));
        assert!(prepare(&mut m, &owner, &nested).unwrap().is_empty());
    }
}
