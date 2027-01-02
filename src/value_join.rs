//! Store branch-specific values on incoming edges before sharing a continuation.
use crate::{
    expr::{self, Encoding, Expr, PureOp, Types},
    machine::Machine,
    runtime_hashes::Action,
    state::State,
    value::Value,
};
use std::rc::Rc;

const MIXED_COLLECTION: Types = Types(Types::ARRAY.0 | Types::HASH.0);

struct Slot {
    incoming: Vec<Value>,
    types: Types,
    encoding: Option<Encoding>,
    shared_string: bool,
    instance: Option<crate::arrays::objects::live::Shape>,
    bounds: Option<(i64, i64)>,
    regions: Option<crate::heap_regions::Regions>,
    element: Option<(Types, Option<Encoding>)>,
}

/// An edge can carry the original pointer without repeating a mutable
/// lookup or allocating another String. Input fields are cached on first use.
pub(crate) fn stored_string(arena: &expr::Expressions, value: &Value) -> bool {
    let Value::Dynamic { id, types } = value else { return false };
    if !types.contains(Types::BYTES) || !types.subset(Types::OPTIONAL_BYTES) { return false; }
    match arena.nodes.get(id.0 as usize) {
        Some(Expr::HashReadSlot { .. } | Expr::Snapshot { .. } | Expr::HandlerValue { .. }
            | Expr::NativeValue { field: 0, .. } | Expr::Parameter { .. } | Expr::HostSlot { .. }
            | Expr::RegionValue { field: None, .. } | Expr::Field(_) | Expr::TextInput | Expr::Body
            | Expr::Apply { op: PureOp::RequestRead { presence: false, .. }, .. }
            | Expr::Encoded { request_input: true, .. }) => true,
        // $to_s returns singleton strings for nil, true and false.
        // Formatting an Integer allocates a new String.
        Some(Expr::Apply { op: PureOp::ToString, args }) =>
            matches!(args.as_slice(), [Value::Nil | Value::Bool(_)]),
        _ => false,
    }
}

pub(crate) fn represented_collection(arena: &expr::Expressions, value: &Value, types: Types)
    -> Option<(crate::heap_regions::Regions, Option<(Types, Option<Encoding>)>)>
{
    let Value::Dynamic { id, types: actual } = value else { return None };
    if *actual != types { return None; }
    if !matches!(arena.nodes.get(id.0 as usize)?,
        Expr::CollectionSlot { .. } | Expr::HeapParameter { .. } | Expr::HostSlot { .. }
        | Expr::EachArray { shared: true, .. } | Expr::EachHash { .. }
        | Expr::HandlerValue { .. } | Expr::RegionValue { field: None, .. }
        | Expr::NativeValue { field: 0, .. }) {
        return None;
    }
    let regions = arena.heap_regions(value)?.clone();
    let element = if types == Types::ARRAY { Some(arena.element(value)?) } else { None };
    Some((regions, element))
}

// A closed tuple exposes only its elements. Reading its fixed index
// cannot repeat a mutable lookup. Carry the instance pointer, never
// reconstruct the object from its fields.
fn stored_instance(arena: &expr::Expressions, value: &Value) -> Option<crate::arrays::objects::live::Shape> {
    let Value::Dynamic { id, types: Types::INSTANCE } = value else { return None };
    let shape = crate::arrays::objects::live::shape(arena, value)?;
    match &arena.nodes[id.0 as usize] {
        Expr::HandlerValue { .. } | Expr::CollectionSlot { .. } => Some(shape),
        Expr::Apply { op: PureOp::ArrayAt, args } if arena.tuple_layouts.contains_key(&shape.rows)
            && matches!(&args[..], [Value::Dynamic { id: rows, .. }, Value::Integer(_)]
                if arena.instance_refs.get(rows) == Some(&shape)) => Some(shape),
        _ => None,
    }
}

pub(crate) fn stored_reference(arena: &expr::Expressions, value: &Value) -> bool {
    stored_string(arena, value) || stored_instance(arena, value).is_some() || expr::types(value).is_some_and(|types|
        matches!(types, Types::ARRAY | Types::HASH) && represented_collection(arena, value, types).is_some())
}

pub(crate) fn same_shape(left: &Machine, right: &Machine, allow_mixed: bool) -> bool {
    let a = &left.stack.last().unwrap().registers;
    let b = &right.stack.last().unwrap().registers;
    a.iter().zip(b).all(|(a, b)| compatible_value(a, b, true, allow_mixed))
        && same_store(&left.state, &right.state, Some(&left.expressions.borrow()))
}

pub(crate) fn stored_symbol(arena: &expr::Expressions, value: &Value) -> bool {
    matches!(value, Value::Symbol(_))
        || matches!(value, Value::Dynamic { id, types: Types::SYMBOL }
            if matches!(&arena.nodes[id.0 as usize], Expr::Snapshot { .. } | Expr::HandlerValue { .. }))
}

fn slot_type(value: &Value) -> Option<Types> {
    if matches!(value, Value::Symbol(_)) { Some(Types::SYMBOL) } else { expr::types(value) }
}

fn compatible_value(a: &Value, b: &Value, register: bool, allow_mixed: bool) -> bool {
    if a == b {
        return true;
    }
    if register && slot_type(a) == Some(Types::SYMBOL) && slot_type(b) == Some(Types::SYMBOL) {
        return true;
    }
    let (Some(a), Some(b)) = (expr::types(a), expr::types(b)) else { return false };
    let non_nil = Types(a.union(b).0 & !Types::NIL.0);
    matches!(non_nil, Types::BOOL | Types::INT)
        || register && (matches!(non_nil, Types::BYTES | Types::ARRAY | Types::HASH | Types::INSTANCE)
            || allow_mixed && non_nil == MIXED_COLLECTION)
}

/// Compare caller-visible topology, allowing primitive values of existing
/// private ivars to differ. A new field or a different reference stays on
/// its own path. This check also rejects changes to aliases and frozen state.
pub(crate) fn compatible_store(base: &State, end: &State) -> bool {
    same_store(base, end, None)
}

// Two exits can supply different runtime references to a private field.
// An entry-vs-exit check has no such edge assignment.
fn same_store(base: &State, end: &State, arena: Option<&expr::Expressions>) -> bool {
    crate::symbolic::join::Transition::new(base, end).fields_only(|a, b| {
        compatible_value(a, b, false, false) || arena.is_some_and(|arena| {
            compatible_value(a, b, true, false)
                && [a, b].iter().all(|v| **v == Value::Nil || stored_reference(arena, v))
        })
    })
}

impl Slot {
    fn new(incoming: Vec<Value>, machines: &[&Machine], first_expression: usize, allow_mixed: bool) -> Option<Self> {
        let types = incoming.iter().try_fold(Types(0), |set, value| {
            Some(set.union(slot_type(value)?))
        })?;
        if types == Types::SYMBOL {
            // Keep separate literal paths when the whole column is known.
            // A stored runtime Symbol already needs dynamic dispatch.
            let arena = machines[0].expressions.borrow();
            if machines[0].source_loop.is_none() || !incoming.iter().any(|v| matches!(v, Value::Dynamic { .. }))
                || !incoming.iter().all(|v| stored_symbol(&arena, v)) { return None; }
        }
        let non_nil = Types(types.0 & !Types::NIL.0);
        if !matches!(non_nil, Types::BOOL | Types::BYTES | Types::INT | Types::ARRAY | Types::HASH)
            && !matches!(types, Types::INSTANCE | Types::SYMBOL) && !(allow_mixed && non_nil == MIXED_COLLECTION) {
            return None;
        }
        let shared_string = non_nil == Types::BYTES && incoming.iter().zip(machines).all(|(value, m)|
            *value == Value::Nil || stored_string(&m.expressions.borrow(), value));
        let instance = if types == Types::INSTANCE {
            let arena = machines[0].expressions.borrow();
            let shape = stored_instance(&arena, &incoming[0])?;
            if !incoming.iter().all(|v| stored_instance(&arena, v) == Some(shape)) { return None; }
            Some(shape)
        } else { None };
        let mut encoding = None;
        let mut bounds: Option<(i64, i64)> = None;
        let mut regions: Option<crate::heap_regions::Regions> = None;
        let mut element: Option<(Types, Option<Encoding>)> = None;
        let mut carried = Vec::with_capacity(incoming.len());
        for (value, machine) in incoming.into_iter().zip(machines) {
            if value == Value::Nil {
                carried.push(value);
                continue;
            }
            if non_nil == Types::INT {
                let (value, (low, high)) = crate::instance_projection::integer_value(machine, &value)?;
                bounds = Some(bounds.map_or((low, high), |(min, max)| (min.min(low), max.max(high))));
                carried.push(value);
                continue;
            }
            if non_nil == Types::BYTES && !shared_string {
                let arena = machine.expressions.borrow();
                let source = arena.encoding(&value)?;
                if encoding.is_some_and(|mode| mode != source)
                    || !crate::return_region::private_string(&arena, &value, first_expression, &[], 0)
                    || crate::return_region::frozen_result(&arena, &value, &machine.state)
                    || crate::heap_strings::tracked(&arena, &value)
                    || crate::predicate_values::reads_mutable_text(&arena, &value)
                {
                    return None;
                }
                // Inputs sharing a source allocation with an older value
                // cannot be copied or recomputed by a phi edge.
                encoding = Some(source);
            }
            if matches!(non_nil, Types::ARRAY | Types::HASH | MIXED_COLLECTION) {
                // Only transport an existing runtime pointer. Re-evaluating an
                // ArrayLiteral or another allocation expression would change
                // object identity and invalidate aliases on the incoming edge.
                let arena = machine.expressions.borrow();
                let actual = expr::types(&value)?;
                if !matches!(actual, Types::ARRAY | Types::HASH) { return None; }
                let (incoming_regions, shape) = represented_collection(&arena, &value, actual)?;
                regions = Some(match regions {
                    Some(prior) => prior.join(&incoming_regions),
                    None => incoming_regions,
                });
                if actual == Types::ARRAY {
                    let shape = shape?;
                    element = Some(match element {
                        Some(prior) => expr::join_element_types(prior, shape),
                        None => shape,
                    });
                }
            }
            carried.push(value);
        }
        Some(Self { incoming: carried, types, encoding, shared_string, instance, bounds, regions, element })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine::Call, world::World};
    use serde_json::json;

    #[test]
    fn collection_join_requires_materialized_pointer_and_regions() {
        let mut arena = expr::Expressions::default();
        for types in [Types::ARRAY, Types::HASH] {
            let value = arena.fresh(Expr::CollectionSlot { event: 7, values: Some(Types::INT) }, types);
            assert!(represented_collection(&arena, &value, types).is_none());
            arena.set_heap_regions(&value, crate::heap_regions::Regions::shared(Types::INT, Types::INT));
            assert!(represented_collection(&arena, &value, types).is_some());
        }
        let literal = arena.fresh(Expr::ArrayLiteral { items: vec![Value::int(1)] }, Types::ARRAY);
        arena.set_heap_regions(&literal, crate::heap_regions::Regions::shared(Types::INT, Types::INT));
        assert!(represented_collection(&arena, &literal, Types::ARRAY).is_none());
    }

    #[test]
    fn edge_assignments_carry_the_original_pointer_and_join_its_domain() {
        let world = World::new(json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 4, "ilen": 1,
                      "instructions": [{"pc": 0, "op": "RETNIL"}]}]
        })).unwrap();
        let mut entry = Machine::new(world).unwrap();
        entry.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil,
            block: Value::Nil, keywords: vec![], entry: None, destination: 0,
        }).unwrap();
        for collections in [[Types::ARRAY, Types::ARRAY], [Types::HASH, Types::HASH], [Types::ARRAY, Types::HASH]] {
            let mixed_expected = collections[0] != collections[1];
            let mut arena = entry.expressions.borrow_mut();
            let inputs = [Types::INT, Types::NIL].into_iter().zip(collections).map(|(element, collection)| {
                let event = arena.nodes.len() as u32;
                let value = arena.fresh(
                    Expr::CollectionSlot { event, values: Some(element) }, collection,
                );
                let (array, hash) = if collection == Types::ARRAY {
                    (element, Types(0))
                } else {
                    (Types(0), element)
                };
                arena.set_heap_regions(&value, crate::heap_regions::Regions::shared(array, hash));
                value
            }).collect::<Vec<_>>();
            let first_expression = arena.nodes.len();
            drop(arena);
            let arms = inputs.clone().into_iter().map(|value| {
                let mut arm = entry.clone();
                let registers = &mut arm.stack.last_mut().unwrap().registers;
                registers[1] = value.clone();
                registers[2] = value;
                arm
            }).collect::<Vec<_>>();
            assert_eq!(same_shape(&arms[0], &arms[1], false), !mixed_expected);
            assert!(same_shape(&arms[0], &arms[1], true));
            if mixed_expected {
                assert!(merge(&[&arms[0], &arms[1]], &[&arms[0], &arms[1]], first_expression, false).is_none());
            }
            let (joined, edges, mixed) = merge(&[&arms[0], &arms[1]], &[&arms[0], &arms[1]], first_expression, true).unwrap();
            assert_eq!(mixed.mixed, mixed_expected);
            let registers = &joined.stack.last().unwrap().registers;
            assert_eq!(registers[1], registers[2]);
            assert_eq!(expr::types(&registers[1]), Some(collections[0].union(collections[1])));
            let arena = entry.expressions.borrow();
            let regions = arena.heap_regions(&registers[1]).unwrap();
            if mixed_expected {
                assert_eq!(regions.whole.values(Types::ARRAY), Some(Types::INT));
                assert_eq!(regions.whole.values(Types::HASH), Some(Types::NIL));
            } else {
                assert_eq!(regions.whole.values(collections[0]), Some(Types::INT.union(Types::NIL)));
            }
            for (edge, input) in edges.iter().zip(&inputs) {
                let Action::HandlerValues { values, .. } = edge else { panic!("phi edge expected") };
                assert_eq!(values.as_slice(), std::slice::from_ref(input));
            }
            drop(arena);
            check_emission(&entry, collections, inputs, registers[1].clone(), edges);
        }
    }

    fn check_emission(
        entry: &Machine, collections: [Types; 2], inputs: Vec<Value>, joined: Value, edges: Vec<Action>,
    ) {
        use crate::{
            application::{Application, Response, ResponseBody, ResponseHeaders},
            ids::NodeId,
            plan::{Node, Plan},
            runtime_hashes::Allocation,
        };
        let allocations = inputs.iter().zip(collections).map(|(value, collection)| {
            let Value::Dynamic { id, .. } = value else { unreachable!() };
            if collection == Types::ARRAY {
                Allocation::Array { event: id.0, items: vec![], frozen: false }
            } else {
                Allocation::Hash { event: id.0, pairs: vec![], types: collection, frozen: false }
            }
        }).collect();
        let mut arena = entry.expressions.borrow_mut();
        let test = arena.fresh(Expr::Field(b"X".to_vec()), Types::OPTIONAL_BYTES);
        let same_first = arena.fresh(Expr::SamePointer { left: joined.clone(), right: inputs[0].clone() }, Types::BOOL);
        let same_second = arena.fresh(Expr::SamePointer { left: joined.clone(), right: inputs[1].clone() }, Types::BOOL);
        let first_type = arena.fresh(Expr::TypeTest { value: joined.clone(), accepted: if collections[0] == Types::ARRAY { 16 } else { 64 } }, Types::BOOL);
        let second_type = arena.fresh(Expr::TypeTest { value: joined, accepted: if collections[1] == Types::ARRAY { 16 } else { 64 } }, Types::BOOL);
        let first_status = arena.fresh(Expr::Select { test: first_type.into(), yes: Value::int(200), no: Value::int(500) }, Types::INT);
        let second_status = arena.fresh(Expr::Select { test: second_type.into(), yes: Value::int(201), no: Value::int(500) }, Types::INT);
        let second_checked = arena.fresh(Expr::Select { test: same_second.into(), yes: second_status, no: Value::int(500) }, Types::INT);
        let status = arena.fresh(Expr::Select { test: same_first.into(), yes: first_status, no: second_checked }, Types::INT);
        drop(arena);

        let mut plan = Plan::default();
        plan.expressions = entry.expressions.clone();
        plan.root = Some(plan.push(Node::IteratorHash {
            action: (Action::Materialize { allocations }).into(), next: NodeId(1),
        }));
        plan.push(Node::Branch { test, yes: NodeId(2), no: NodeId(3) });
        for action in edges {
            plan.push(Node::IteratorHash { action: action.into(), next: NodeId(4) });
        }
        plan.push(Node::Response);
        let app = Application {
            source_records: 0,
            nested_shared_arrays: false,
            plan,
            regexp_definitions: None,
            responses: [(4, Some(Response {
                status, headers: ResponseHeaders::Fields(vec![]), body: ResponseBody::Chunks(vec![]),
            }))].into_iter().collect(),
        };
        let wasm = crate::wasm::emit(&app).unwrap().wasm;
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let name = if collections[0] != collections[1] { "mixed" } else if collections[0] == Types::ARRAY { "array" } else { "hash" };
            std::fs::write(std::path::Path::new(&directory).join(format!("collection-phi-{name}.wasm")), wasm).unwrap();
        }
    }
}

pub(crate) struct References {
    pub mixed: bool,
    pub extended: bool,
}

/// A pending split can carry inputs in several frames. Use the same slot
/// builder and edge representation as a join at one local instruction.
/// The caller has proved equality of the projected stores.
pub(crate) fn merge_arguments(
    machines: [&Machine; 2], edges: [&Machine; 2], rows: [&[Value]; 2],
) -> Option<(Machine, Vec<Action>, Vec<Value>)> {
    if rows[0].len() != rows[1].len() ||
        !rows[0].iter().zip(rows[1]).all(|(l,r)| compatible_value(l,r,true,false)) {
        return None;
    }
    let first_expression = machines[0].expressions.borrow().nodes.len();
    let mut bound = rows[0].to_vec();
    let (machine, assignments, _) = merge_columns(&machines, &edges, &rows, first_expression, false, Some(&mut bound))?;
    Some((machine, assignments, bound))
}

pub(crate) fn merge(machines: &[&Machine], edges: &[&Machine], first_expression: usize, allow_mixed: bool) -> Option<(Machine, Vec<Action>, References)> {
    let incoming = machines.iter().map(|m| m.stack.last().map(|frame| frame.registers.as_slice()))
        .collect::<Option<Vec<_>>>()?;
    merge_columns(machines, edges, &incoming, first_expression, allow_mixed, None)
}

/// Factor inputs that are already available on the incoming edge. An
/// expression that would repeat a read after unwinding is not eligible.
pub(crate) fn handler_inputs(machines: &[&Machine]) -> Option<(Vec<Machine>, Vec<Action>)> {
    let first = *machines.first()?;
    let frame = first.stack.last()?;
    let arena = first.expressions.borrow();
    let mut rows = vec![Vec::new(); machines.len()];
    let mut columns = Vec::new();
    let mut add = |target, values: Vec<&Value>| {
        if values.iter().all(|v| *v == values[0]) || !values.iter().all(|v| {
            matches!(v, Value::Nil | Value::Integer(_) | Value::Bool(_))
                || crate::effect_join::Boundary::materialized_scalar(&arena, v)
        }) { return; }
        columns.push(target);
        for (row, value) in rows.iter_mut().zip(values) { row.push(value.clone()); }
    };
    for index in 0..frame.registers.len() {
        let values = machines.iter().map(|m| m.stack.last()?.registers.get(index)).collect::<Option<_>>()?;
        add((index, None), values);
    }
    let mut objects = first.state.heap.iter().filter(|(id, obj)| obj.kind == "Instance"
        && machines[1..].iter().any(|m| m.state.heap.get(*id).is_some_and(|o| !Rc::ptr_eq(o, obj))))
        .collect::<Vec<_>>();
    objects.sort_unstable_by_key(|(id, _)| **id);
    for (&id, obj) in objects {
        for name in obj.ivars.keys() {
            let values = machines.iter().map(|m| m.state.heap.get(&id)?.ivars.get(name)).collect::<Option<_>>()?;
            add((0, Some((id, name))), values);
        }
    }
    if columns.is_empty() { return None; }
    let start = arena.nodes.len();
    drop(arena);
    let mut bound = rows[0].clone();
    let inputs = rows.iter().map(Vec::as_slice).collect::<Vec<_>>();
    let (_, actions, _) = merge_columns(machines, machines, &inputs, start, false, Some(&mut bound))?;
    let mut candidates = Vec::with_capacity(machines.len());
    for m in machines {
        let mut next = (*m).clone();
        for ((index, field), value) in columns.iter().zip(&bound) {
            if let Some((id, name)) = field {
                next.state = next.state.update(&Value::Local(*id), |obj| {
                    *obj.ivars.get_mut(*name).expect("checked field") = value.clone();
                }).ok()?;
            } else {
                next.stack.last_mut()?.registers[*index] = value.clone();
            }
        }
        next.flush().ok()?;
        candidates.push(next);
    }
    Some((candidates, actions))
}

fn merge_columns(machines: &[&Machine], edges: &[&Machine], incoming: &[&[Value]],
                 first_expression: usize, allow_mixed: bool, arguments: Option<&mut [Value]>)
    -> Option<(Machine, Vec<Action>, References)>
{
    let mut merged = (*machines.first()?).clone();
    merged.array_facts.fields = crate::arrays::objects::field_versions::Versions::merge(edges);
    if machines.len() < 2 { return None; }
    let mut slots: Vec<Slot> = Vec::new();
    let mut add_slot = |values: Vec<Value>| -> Option<Option<usize>> {
        let first = values.first()?;
        let before_branch = |value: &Value| !matches!(value, Value::Dynamic { id, .. } if id.0 as usize >= first_expression);
        if values.iter().all(|value| value == first) && before_branch(first) {
            return Some(None);
        }
        let slot = Slot::new(values, machines, first_expression, allow_mixed)?;
        // Equal columns share a slot. Distinct columns may alias on only
        // some paths. Both must carry the original pointers in that case.
        let field = if let Some(field) = slots.iter().position(|prior| prior.incoming == slot.incoming) {
            field
        } else {
            if slot.types.contains(Types::BYTES) && slots.iter().any(|prior|
                prior.types.contains(Types::BYTES) && !(slot.shared_string && prior.shared_string))
            {
                return None;
            }
            slots.push(slot);
            slots.len() - 1
        };
        u8::try_from(field).ok()?;
        Some(Some(field))
    };
    let mut registers = Vec::new();
    for index in 0..incoming[0].len() {
        let values = incoming.iter().map(|row| row[index].clone()).collect();
        if let Some(field) = add_slot(values)? {
            registers.push((index, field));
        }
    }
    let mut ivars = Vec::new();
    // Explicit rows already name every input to bind. Their pending
    // exceptions and unrelated objects have a separate proof.
    let mut objects = if arguments.is_some() { Vec::new() } else {
        merged.state.heap.iter().map(|(&id, object)| (id, object)).collect::<Vec<_>>()
    };
    objects.sort_unstable_by_key(|&(id, _)| id);
    for (id, object) in objects {
        if object.kind != "Instance" || machines.iter().all(|m| Rc::ptr_eq(object, &m.state.heap[&id])) {
            continue;
        }
        for (name, first) in &object.ivars {
            let values = machines.iter().map(|m| m.state.heap[&id].ivars[name].clone())
                .collect::<Vec<_>>();
            if values.iter().all(|value| value == first) {
                continue;
            }
            if let Some(field) = add_slot(values)? {
                ivars.push((id, name.clone(), field));
            }
        }
    }
    if slots.is_empty() {
        return None;
    }
    // A representation retry must not rediscover the same wider join
    // through an ordinary readonly boundary.
    let mut arena = merged.expressions.borrow_mut();
    let mut strings = slots.iter().filter(|slot| slot.shared_string);
    let extended = strings.next().is_some_and(|slot| strings.next().is_some() ||
        slot.incoming.iter().any(|v| matches!(v, Value::Dynamic { id, .. } if !matches!(
            arena.nodes[id.0 as usize], Expr::HashReadSlot { .. }
            | Expr::HandlerValue { shared_heap_read: true, .. } | Expr::NativeValue { field: 0, .. }
        ))));
    if extended && merged.native_admission.borrow().extended_continuation_joins.is_none() { return None; }
    let event = arena.nodes.len() as u32;
    let mut values = Vec::with_capacity(slots.len());
    for (field, slot) in slots.iter().enumerate() {
        // The incoming references keep their tags across the join unless a
        // write through another alias can change them. A nil arm adds no tag.
        let modes = (slot.shared_string && !arena.shared_string_retags).then(||
            slot.incoming.iter().fold(crate::heap_strings::Modes::EMPTY, |modes, v|
                modes.union(crate::heap_strings::expression_modes(&arena, v, 32))));
        // A shared pointer keeps its tag but not necessarily its bytes.
        // Only frozen ASCII alternatives can be ignored even after a write
        // through an alias. Keep the full modes for String#encoding.
        let non_ascii = modes.filter(|domain| domain.singleton().is_none()).and_then(|_| {
            let mut result = None;
            for (edge, source) in edges.iter().zip(&slot.incoming) {
                if source == &Value::Nil { continue; }
                // Escaping changes reachability, not the immutable contents
                // of the VM's nil/Boolean conversion singletons.
                if arena.ordered_result(source).is_some_and(crate::runtime_hashes::singleton_text) { continue; }
                if crate::string_mutability::definitely_frozen(&arena, source, &edge.state, 64)
                    && arena.ascii_known(source) { continue; }
                // A mutable input can acquire different contents after the
                // merge. Only its unconditional tag or a prior join with
                // the same lifetime guarantee survives that change.
                let tag = match source {
                    Value::Dynamic { id, .. } if matches!(arena.nodes[id.0 as usize],
                        Expr::HandlerValue { non_ascii: Some(_), .. }) => arena.non_ascii_encoding(source)?,
                    _ => arena.encoding(source)?,
                };
                if result.is_some_and(|prior| prior != tag) { return None; }
                result = Some(tag);
            }
            result
        });
        let raw = arena.fresh(Expr::HandlerValue {
            event, field: field as u8, non_ascii, joined_string: slot.encoding.is_some() || slot.shared_string,
            shared_heap_read: slot.regions.is_some() || slot.shared_string,
            encoding: slot.encoding.or_else(|| modes.and_then(crate::heap_strings::Modes::singleton)),
            modes, element: slot.element,
        }, slot.types);
        if let Some(shape) = slot.instance { crate::arrays::objects::live::bind(&mut arena, &raw, shape); }
        if let Some(regions) = &slot.regions {
            arena.set_heap_regions(&raw, regions.clone());
        }
        let value = if let Some((low, high)) = slot.bounds {
            arena.apply(PureOp::BoundedInteger { low, high }, vec![raw], slot.types)
        } else {
            raw
        };
        // Projection discards observations local to an arm. The new slot
        // holds an actual incoming pointer, so recover only facts proved
        // on every original edge that assigns it.
        if slot.types == Types::ARRAY {
            let mut summaries = edges.iter().zip(&slot.incoming).map(|(machine, source)|
                machine.array_facts.summary(source, &machine.iterator_hash_reads));
            let shape = summaries.next().flatten().and_then(|first|
                summaries.try_fold(first, |left, right| left.join(&right?)));
            if let Some(shape) = shape {
                merged.array_facts.install_return(&value, shape, &mut merged.iterator_hash_reads);
            }
        }
        if slot.types == Types::HASH {
            let keys = edges.iter().zip(&slot.incoming).try_fold(crate::hash_read_facts::Keys::new(),
                |keys, (machine, source)| {
                    let keys = keys.union(machine.iterator_hash_reads.bound(source)?.clone());
                    (keys.len() <= crate::hash_read_facts::Facts::KEY_LIMIT).then_some(keys)
                });
            if let Some(keys) = keys { merged.iterator_hash_reads.set_bound(value.clone(), keys); }
        }
        values.push(value);
    }
    let output = arguments.unwrap_or(&mut merged.stack.last_mut()?.registers);
    for (index, field) in registers {
        output[index] = values[field].clone();
    }
    for (id, name, field) in ivars {
        merged.state = merged.state.update(&Value::Local(id), |object| {
            *object.ivars.get_mut(&name).expect("existing ivar") = values[field].clone();
        }).ok()?;
    }
    let assignments = machines.iter().enumerate().map(|(index, _)| Action::HandlerValues {
        event, values: slots.iter().map(|slot| slot.incoming[index].clone()).collect(),
    }).collect();
    drop(arena);
    // A write through the original reference must update the same header
    // held by the continuation. Local alias substitution alone would leave
    // the edge slot pointing at the old String.
    for slot in slots.iter().filter(|s| s.shared_string) {
        for value in &slot.incoming {
            if !crate::string_mutability::shared(&merged, value) && !crate::string_mutability::frozen(&merged, value) {
                crate::runtime_hashes::mark_escape(&mut merged, value);
            }
        }
    }
    let mixed = slots.iter().any(|slot| Types(slot.types.0 & !Types::NIL.0) == MIXED_COLLECTION);
    Some((merged, assignments, References { mixed, extended }))
}
