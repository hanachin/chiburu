//! Materialize reads of mutable collections at the operation that returns them.
use crate::{
    builtins::Failure,
    expr::{self, Expr, Expressions, PureOp, Types},
    machine::Machine,
    runtime_hashes::Action,
    value::Value,
};
use std::collections::HashSet;

pub(crate) fn capture(m: &mut Machine, value: &Value) -> Result<Option<(Value, Action)>, Failure> {
    let result = capture_result(m, value, false)?;
    if matches!(value, Value::Dynamic { types: Types::BOOL, .. }) {
        crate::branch_facts::observe_membership(m, value, result.as_ref().map_or(value, |(saved, _)| saved));
    }
    // A snapshot preserves a Boolean even across a later String write.
    // Keep its relation to the current bytes only until that write.
    if let (Some((saved, _)), Value::Dynamic { id, types: Types::BOOL }) = (&result, value) {
        if let Expr::Apply { op: PureOp::AsciiOnly, args } = &m.expressions.borrow().nodes[id.0 as usize] {
            if let [Value::Dynamic { id, .. }] = args.as_slice() {
                m.state.assumptions.insert(crate::branch_facts::ascii_observation(*id), saved.clone());
            }
        }
    }
    Ok(result)
}

/// Fused stages bypass the usual capture at each Ruby instruction.
pub(crate) fn capture_fused(m: &mut Machine, value: &Value) -> Result<Option<(Value, Action)>, Failure> {
    capture_result(m, value, true)
}

fn capture_result(m: &mut Machine, value: &Value, fused: bool) -> Result<Option<(Value, Action)>, Failure> {
    if m.pure_array_callback {
        return Ok(None);
    }
    if let Some(saved) = capture_split(m, value)? {
        return Ok(Some(saved));
    }
    if needs_snapshot(m, value, fused) {
        return snapshot(m, value.clone()).map(Some);
    }
    Ok(None)
}

/// Predict the ordered read before a straight-line instruction consumes
/// it. Only the actual send may allocate the snapshot and its event.
pub(crate) fn needs_snapshot(m: &Machine, value: &Value, fused: bool) -> bool {
    let save_string_result = {
        let arena = m.expressions.borrow();
        // A scoped String operation is otherwise evaluated at every use,
        // including in separate branches of a native method.
        let scoped_character_operation = arena.scope.is_some()
            && matches!(value, Value::Dynamic { id, .. } if matches!(
                &arena.nodes[id.0 as usize], Expr::StringIndex { .. } | Expr::StringSearch { .. }
                    | Expr::StringCharacter { .. } | Expr::StringOrdinal { .. } | Expr::StringUnits { .. }
                    | Expr::Apply {
                        op: PureOp::StringSymbol | PureOp::CharacterLength | PureOp::CharSlice | PureOp::CountByte(_)
                            | PureOp::StringNeedleSlice | PureOp::StringOrder
                            | PureOp::Base64Encode { .. } | PureOp::Base64Decode { .. }
                            | PureOp::UnpackIntegers { .. },
                        ..
                    }
            ));
        // A shared write can reach a copy through another reference.
        // Pin that header across uses. Merely allowing runtime encoding
        // tags does not require an ordered effect for every copy.
        let copied_header = (arena.pin_string_copies || arena.shared_string_writes && arena.shared_string_retags)
            && matches!(value, Value::Dynamic { id, .. }
                if matches!(arena.nodes[id.0 as usize], Expr::Copy { value: Value::Dynamic { .. } }));
        copied_header || scoped_character_operation || text_dependency(&arena, value, fused)
    };
    save_string_result || !m.state.runtime_hashes.is_empty() && reads_current_heap(&m.expressions.borrow(), value)
}

/// A parameterized expression otherwise runs at every use. A Ruby split
/// produces one Array in this activation, even if its length and items are
/// read in separate continuations.
pub(crate) fn capture_split(m: &Machine, value: &Value) -> Result<Option<(Value, Action)>, Failure> {
    if m.pure_array_callback {
        return Ok(None);
    }
    let Value::Dynamic { id, .. } = value else { return Ok(None) };
    {
        let arena = m.expressions.borrow();
        if !arena.scopes.contains_key(id) || !matches!(arena.nodes[id.0 as usize], Expr::Split { .. }
            | Expr::Apply { op: PureOp::StringSplitLimit | PureOp::StringLines { .. }, .. }) {
            return Ok(None);
        }
    }
    snapshot(m, value.clone()).map(Some)
}

pub(crate) fn snapshot(m: &Machine, value: Value) -> Result<(Value, Action), Failure> {
    // Ruby observes the original bytes when #to_i runs. A deferred
    // decimal is not an int61 until a later use has checked its range.
    let decimal = crate::decimal_integer::source(&m.expressions.borrow(), &value).cloned();
    if let Some(source) = decimal {
        let bytes = m.expressions.borrow_mut().fresh_copy(source);
        let (saved, action) = snapshot(m, bytes)?;
        let parsed = m.expressions.borrow_mut().apply(PureOp::IntegerParse, vec![saved], Types::INT);
        return Ok((parsed, action));
    }
    let types = expr::types(&value).ok_or("ordered result needs a represented type")?;
    let ascii = types.contains(Types::BYTES) && types.subset(Types::OPTIONAL_BYTES)
        && crate::branch_facts::ascii_content(m, &value);
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let captured = arena.fresh(Expr::Snapshot { event, value: value.clone(), frozen: false, ascii }, types);
    if let Some(shape) = crate::arrays::objects::live::shape(&arena, &value) {
        crate::arrays::objects::live::bind(&mut arena, &captured, shape);
    }
    Ok((captured, Action::Snapshot { event, value }))
}

pub(crate) fn reads_mutable_text(arena: &Expressions, value: &Value) -> bool {
    text_dependency(arena, value, false)
}

// Ordinarily the operands have already been evaluated. Only walk into
// their definitions when the entire expression is evaluated as one unit.
fn text_dependency(arena: &Expressions, value: &Value, fused: bool) -> bool {
    if !arena.mutates_strings() {
        return false;
    }
    let Value::Dynamic { id, .. } = value else { return false };
    let mut pending = vec![*id];
    let mut seen = HashSet::new();
    while let Some(id) = pending.pop() {
        if !seen.insert(id) {
            continue;
        }
        let reads_contents = match &arena.nodes[id.0 as usize] {
            Expr::Select { test, yes, no } => {
                if let Value::Dynamic { id, .. } = test.as_ref() {
                    pending.push(*id);
                }
                if !fused { continue; }
                for input in [yes, no] {
                    if let Value::Dynamic { id, .. } = input {
                        pending.push(*id);
                    }
                }
                continue;
            }
            Expr::Apply { op: PureOp::Truth | PureOp::IsNil | PureOp::Not, args } => {
                if let Value::Dynamic { id, .. } = &args[0] {
                    pending.push(*id);
                }
                continue;
            }
            Expr::Apply { op: PureOp::ArrayEqual, args }
                if args.iter().any(|array| arena.element(array)
                    .is_some_and(|(types, _)| types.contains(Types::BYTES))) => return true,
            Expr::Apply { op: PureOp::ArrayJoin | PureOp::ArrayInclude
                | PureOp::JoinEncoding | PureOp::JoinWithEncoding, args }
                if arena.element(&args[0]).is_some_and(|(types, _)| types.contains(Types::BYTES)) =>
            {
                return true;
            }
            // The input cache holds the String header for both kinds of
            // field. Returning it reads a pointer, even after a byte write.
            // Only an application-level conversion reads the current bytes.
            Expr::Encoded { request_input: true, .. }
            | Expr::Apply { op: PureOp::ArrayAt | PureOp::ArrayLength, .. }
            | Expr::Snapshot { .. } | Expr::KnownBytes { .. } | Expr::ArrayLiteral { .. }
            | Expr::SamePointer { .. } | Expr::StringFrozen { .. }
            | Expr::TypeTest { .. } | Expr::HashReadSlot { .. } | Expr::NativeValue { .. }
            | Expr::NativeErrorField { .. } | Expr::Parameter { .. } | Expr::Field(_)
            | Expr::HandlerValue { .. } | Expr::RegionValue { .. } => continue,
            Expr::EncodingIs { .. } if !arena.shared_string_retags => continue,
            expr => expr,
        };
        let mut reads = false;
        reads_contents.visit_inputs(|input| {
            reads |= arena.mutable_string_content(input)
                || (arena.shared_string_retags && arena.may_alias_retagged_string(input));
            // A fused expression can consume a String indirectly, e.g.
            // a sum of byte lengths. Preserve the value at the original
            // read, stopping at already materialized results above.
            if fused {
                if let Value::Dynamic { id, .. } = input {
                    pending.push(*id);
                }
            }
        });
        if reads {
            return true;
        }
    }
    false
}

fn reads_current_heap(arena: &Expressions, value: &Value) -> bool {
    let mut pending = vec![value.clone()];
    let mut seen = HashSet::new();
    while let Some(value) = pending.pop() {
        let Value::Dynamic { id, .. } = value else { continue };
        if !seen.insert(id) {
            continue;
        }
        let node = &arena.nodes[id.0 as usize];
        match node {
            // A captured predicate has a value slot and will not read its old inputs again.
            Expr::Snapshot { .. } => {}
            Expr::HashLookup { .. } => return true,
            Expr::Apply { op: PureOp::Empty | PureOp::ByteSize, args }
                if expr::types(&args[0]).is_some_and(|types| {
                    types.contains(Types::HASH.union(Types::QUERY_PARAMS))
                }) => return true,
            _ => node.visit_inputs(|input| pending.push(input.clone())),
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_ordered_ascii_observation_only_describes_the_current_content() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"Object": {"id": 1}}, "methods": {}, "objects": [], "ireps": []
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (subject, test) = {
            let mut arena = m.expressions.borrow_mut();
            arena.shared_string_writes = true;
            let subject = arena.intern(Expr::Field(b"HEADER".to_vec()), Types::BYTES);
            let test = arena.apply(PureOp::AsciiOnly, vec![subject.clone()], Types::BOOL);
            (subject, test)
        };
        let (saved, _) = capture(&mut m, &test).unwrap().unwrap();
        let mut after_write = m.clone();
        crate::string_replace::invalidate(&mut after_write);
        after_write.state.assume(saved.clone(), true);
        assert!(!crate::branch_facts::ascii_content(&after_write, &subject));
        m.state.assume(saved.clone(), true);
        assert!(crate::branch_facts::ascii_content(&m, &subject));
        let (alias, _) = snapshot(&m, subject.clone()).unwrap();
        let copy = m.expressions.borrow_mut().fresh_copy(subject.clone());
        let (copy, _) = snapshot(&m, copy).unwrap();
        crate::string_replace::invalidate(&mut m);
        assert!(!crate::branch_facts::ascii_content(&m, &subject));
        assert!(!crate::branch_facts::ascii_content(&m, &alias));
        assert!(crate::branch_facts::ascii_content(&m, &copy));
        m.expressions.borrow_mut().note_string_escape(&copy);
        assert!(!crate::branch_facts::ascii_content(&m, &copy));
        assert_eq!(m.state.assumptions.get(&saved), Some(&Value::Bool(true)));
    }

    #[test]
    fn a_fused_sum_reads_bytes_until_its_operand_has_been_saved() {
        let mut arena = Expressions::default();
        arena.shared_string_writes = true;
        let field = arena.intern(Expr::Field(b"input".to_vec()), Types::BYTES);
        let input = arena.intern(Expr::Encoded {
            value: field, encoding: expr::Encoding::Binary, request_input: true,
        }, Types::BYTES);
        assert!(!reads_mutable_text(&arena, &input));
        let size = arena.apply(PureOp::ByteSize, vec![input], Types::INT);
        assert!(reads_mutable_text(&arena, &size));
        let sum = arena.apply(PureOp::Add, vec![Value::int(1), size.clone()], Types::INT);
        assert!(text_dependency(&arena, &sum, true));
        let saved = arena.fresh(Expr::Snapshot { event: 2, value: size, frozen: false, ascii: false }, Types::INT);
        let sum = arena.apply(PureOp::Add, vec![Value::int(1), saved], Types::INT);
        assert!(!text_dependency(&arena, &sum, true));
    }

    #[test]
    fn an_ordered_array_integer_is_independent_of_string_retags() {
        let mut arena = Expressions::default();
        arena.shared_string_retags = true;
        let value = arena.fresh(Expr::HashReadSlot {
            event: 0, types: Types::INT, encoding: None, environment_string: false, owned_string: false,
        }, Types::INT);
        crate::heap_strings::annotate(&mut arena, &value, crate::heap_strings::Slot::Array);
        let value = arena.apply(PureOp::KnownIntegers([201, 202, 202, 202, 202, 202]), vec![value], Types::INT);
        assert!(!reads_mutable_text(&arena, &value));
    }

    #[test]
    fn a_saved_comparison_does_not_read_the_collection_again() {
        let mut arena = Expressions::default();
        let lookup = arena.intern(
            Expr::HashLookup { hash: Value::Nil, key: Value::text("key"), contains: true },
            Types::BOOL,
        );
        let live = arena.apply(PureOp::Not, vec![lookup], Types::BOOL);
        assert!(reads_current_heap(&arena, &live));
        let snapshot = arena.fresh(Expr::Snapshot { event: 0, value: live, frozen: false, ascii: false }, Types::BOOL);
        let saved = arena.apply(PureOp::Not, vec![snapshot], Types::BOOL);
        assert!(!reads_current_heap(&arena, &saved));
    }
}
