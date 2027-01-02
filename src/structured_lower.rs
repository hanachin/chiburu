//! Lower typed collection operations to the request-local Wasm heap.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, Types},
    machine::{Completion, Machine, Step},
    runtime_hashes::{Action, Allocation},
    value::Value,
};

#[chiburu_wasm_templates::lower]
pub(crate) fn wat() -> crate::wasm_commands::Code { include_str!("structured_lower.wat") }

pub(crate) fn promote_split(m: &mut Machine, value: &Value) -> Option<(Value, Allocation)> {
    share_split(m, value, false)
}

pub(crate) fn return_split(m: &mut Machine, value: &Value) -> Option<(Value, Allocation)> {
    share_split(m, value, true)
}

// A private split can be published with the object that stores it. A
// borrowed outer vector cannot acquire a new header on every iteration.
pub(crate) fn storable_split(m: &Machine, value: &Value) -> bool {
    if !matches!(value, Value::Dynamic { types: Types::ARRAY, .. }) || m.state.frozen_arrays.contains(value) {
        return false;
    }
    let arena = m.expressions.borrow();
    arena.split_result(value).is_some()
        && (arena.scope.is_none() || crate::array_edits::allocated_in_callback(&arena, arena.scope, value))
}

pub(crate) fn stored_split(m: &mut Machine, value: &Value) -> Option<(Value, Allocation)> {
    if !storable_split(m, value) { return None; }
    let (shared, allocation) = share_split(m, value, true)?;
    m.expressions.borrow_mut().set_heap_regions(&shared,
        crate::heap_regions::Regions::writable_array(Types::OPTIONAL_BYTES));
    Some((shared, allocation))
}

/// Transfer a fresh iterator collector at a native return. The dense
/// header belongs to this activation, but its items keep their identities.
pub(crate) fn return_collected(
    m: &mut Machine, value: &Value, first_local: u64, first_expression: usize,
) -> Option<(Value, Allocation)> {
    let Value::Local(local) = value else { return None; };
    if *local < first_local || m.state.escaped_arrays.contains(local) || m.state.frozen.contains(local) {
        return None;
    }
    let source = m.state.runtime_arrays.get(local)?.clone();
    let Value::Dynamic { id, types: Types::ARRAY } = &source else { return None; };
    let mut arena = m.expressions.borrow_mut();
    if (id.0 as usize) < first_expression || m.state.frozen_arrays.contains(&source) {
        return None;
    }
    let Expr::EachArray { shared: false, element, .. } = arena.nodes[id.0 as usize]
        else { return None; };
    let regions = arena.heap_regions(&source)?.clone();
    let event = arena.nodes.len() as u32;
    let pointer = arena.fresh(Expr::CollectionSlot { event, values: Some(element) }, Types::ARRAY);
    arena.set_heap_regions(&pointer, regions);
    Some((pointer, Allocation::SplitArray { event, source }))
}

// A pure map builds a dense vector. At the first escape, publish one
// shared header for its private version. In addition to immediates,
// the callback can retain the original String from a private split.
pub(crate) fn mapped_items(m: &Machine, value: &Value) -> Option<Types> {
    let Value::Dynamic { id, types: Types::ARRAY } = value else { return None; };
    let arena = m.expressions.borrow();
    if m.state.frozen_arrays.contains(value) || arena.scopes.get(id).copied() != arena.scope {
        return None;
    }
    if matches!(&arena.nodes[id.0 as usize],
        Expr::ArrayEdit { edit, .. } if matches!(edit.as_ref(), expr::ArrayEdit::UniqueIntegers))
    {
        return Some(Types::INT);
    }
    let immediate = Types::INT.union(Types::BOOL).union(Types::NIL).union(Types::SYMBOL);
    if let Expr::EachArray { shared: false, element, .. } = &arena.nodes[id.0 as usize] {
        return (element.0 != 0 && element.subset(immediate)).then_some(*element);
    }
    let Expr::Iterate { mode: expr::Iteration::Map | expr::Iteration::MapPrefix | expr::Iteration::MapLive(_),
        guard: None, body, array, parameter } = &arena.nodes[id.0 as usize] else { return None; };
    let items = crate::runtime_hashes::type_with_symbol(body)?;
    if items.subset(immediate) { return Some(items); }
    if !items.subset(immediate.union(Types::BYTES)) || arena.split_result(array).is_none() {
        return None;
    }
    // A String returned by one arm must be this iteration's input,
    // even when the other arms return values of entirely different types.
    let mut pending = vec![body];
    let mut seen = std::collections::BTreeSet::new();
    while let Some(value) = pending.pop() {
        if !crate::runtime_hashes::type_with_symbol(value)?.contains(Types::BYTES) { continue; }
        let Value::Dynamic { id, .. } = value else { return None; };
        if id == parameter || !seen.insert(*id) { continue; }
        let Expr::Select { yes, no, .. } = &arena.nodes[id.0 as usize] else { return None; };
        pending.extend([yes, no]);
    }
    Some(items)
}

pub(crate) fn share_map(m: &mut Machine, source: Value, items: Types) -> (Value, Allocation) {
    if items.contains(Types::BYTES) {
        let arena = m.expressions.borrow();
        if let Some(Expr::Iterate { array, .. }) = arena.ordered_result(&source) {
            let encoding = arena.element(array).and_then(|(_, encoding)| encoding);
            crate::heap_strings::store_unfrozen(m, crate::heap_strings::Slot::Array, encoding);
        }
    }
    let (event, shared) = crate::runtime_hashes::collection_slot(m, Types::ARRAY, Some(items));
    m.expressions.borrow_mut().set_heap_regions(&shared, crate::heap_regions::Regions::writable_array(items));
    m.state.aliases.insert(source.clone(), shared.clone());
    (shared, Allocation::SplitArray { event, source })
}

fn share_split(m: &mut Machine, value: &Value, native_exit: bool) -> Option<(Value, Allocation)> {
    let Value::Dynamic { id, types: Types::ARRAY } = value else { return None };
    let mut arena = m.expressions.borrow_mut();
    if arena.split_result(value).is_none()
        || m.state.frozen_arrays.contains(value)
        || (!native_exit && arena.scopes.contains_key(id))
    {
        return None;
    }
    let encoding = arena.element(value).and_then(|(_, encoding)| encoding);
    let event = arena.nodes.len() as u32;
    let shared = arena.fresh(
        Expr::CollectionSlot { event, values: Some(Types::OPTIONAL_BYTES) }, Types::ARRAY,
    );
    drop(arena);
    m.state.aliases.insert(value.clone(), shared.clone());
    crate::heap_strings::store_unfrozen(m, crate::heap_strings::Slot::Array, encoding);
    Some((shared, Allocation::SplitArray { event, source: value.clone() }))
}

pub(crate) fn join(
    m: &mut Machine, array: Value, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let separator = match args {
        [] => Value::text(""),
        [separator] if expr::types(separator) == Some(Types::BYTES) => separator.clone(),
        _ => return Ok(None),
    };
    if !crate::runtime_hashes::array_domain(m, &array).subset(Types::OPTIONAL_BYTES) {
        return Err("shared Array join needs String or nil elements".into());
    }
    verify(m, "Array", "join", implicit)?;
    verify(m, "String", "+", false)?;
    verify(m, "NilClass", "to_s", false)?;
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let result = arena.fresh(
        Expr::HashReadSlot { event, types: Types::OPTIONAL_BYTES, encoding: None, environment_string: false, owned_string: false }, Types::OPTIONAL_BYTES,
    );
    let missing = arena.apply(crate::expr::PureOp::IsNil, vec![result.clone()], Types::BOOL);
    let test = arena.apply(crate::expr::PureOp::Not, vec![missing], Types::BOOL);
    drop(arena);
    let Value::Dynamic { id, .. } = result else { unreachable!() };
    let result = Value::Dynamic { id, types: Types::BYTES };
    let failure = Completion::Raise(Value::error_with_message(
        "Encoding::CompatibilityError", Value::text("incompatible character encodings"),
    ));
    Ok(Some(Step::CheckedHash {
        action: Action::JoinArray { event, array, separator }, test, result, failure, destination,
    }))
}
