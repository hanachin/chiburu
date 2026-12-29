//! Scalar replacement for certified, non-escaping native String headers.
use crate::{
    expr::{Expr, Expressions, PureOp, Types},
    value::Value,
};

pub(crate) fn length_source(arena: &Expressions, value: &Value) -> (Value, usize) {
    if arena.shared_string_writes {
        return (value.clone(), 0);
    }
    let mut source = value;
    let mut count = 0;
    while let Value::Dynamic { id, .. } = source {
        let inner = match &arena.nodes[id.0 as usize] {
            Expr::Copy { value } | Expr::Encoded { value, .. } => value,
            _ => break,
        };
        // Slot reads can be evaluated later than the source allocation. Do
        // not expose a mutable slot by erasing the first capture of it.
        if !matches!(inner, Value::Bytes(_) | Value::Nil)
            && !matches!(inner, Value::Dynamic { id, .. } if matches!(arena.nodes[id.0 as usize],
                Expr::Field(_) | Expr::TextInput | Expr::Body | Expr::Parameter { .. } | Expr::Copy { .. }
                | Expr::Encoded { .. }))
        {
            break;
        }
        source = inner;
        count += 1;
    }
    (source.clone(), count)
}

// A choice can be evaluated at a consumer only if the predicate has the
// same value there. In particular a slot may have another writer by then.
// Bound the work even for shared expression DAGs.
pub(crate) fn stable_scalar(arena: &Expressions, source: &Value) -> bool {
    fn stable(arena: &Expressions, value: &Value, fuel: &mut usize) -> bool {
        let Value::Dynamic { id, .. } = value else {
            return matches!(value, Value::Nil | Value::Integer(_) | Value::Bool(_) | Value::Bytes(_));
        };
        if *fuel == 0 || arena.scopes.contains_key(id) || arena.mutable_string_content(value)
            || arena.shared_string_retags && arena.may_alias_retagged_string(value)
        { return false; }
        *fuel -= 1;
        use PureOp::*;
        match &arena.nodes[id.0 as usize] {
            Expr::Field(_) | Expr::TextInput | Expr::Body => true,
            Expr::Encoded { value, .. } | Expr::Copy { value } => stable(arena, value, fuel),
            Expr::Apply { op: ByteSize | CharacterLength | Empty | IsNil | Not | Truth | Equal
                | Greater | GreaterEqual | Less | LessEqual | Add | Subtract | Multiply
                | BoundedInteger { .. } | KnownIntegers(_), args } =>
                args.iter().all(|arg| stable(arena, arg, fuel)),
            _ => false,
        }
    }
    stable(arena, source, &mut 24)
}

// Keep the full String for Ruby observers. A byte consumer can instead
// use the selected constant, provided no intervening write can affect it.
pub(crate) fn byte_source<'a>(arena: &'a Expressions, mut value: &'a Value) -> Option<&'a Value> {
    while let Value::Dynamic { id, types: Types::BYTES } = value {
        if arena.source_frames.contains(id) || arena.mutable_string_content(value) { return None; }
        match &arena.nodes[id.0 as usize] {
            Expr::Encoded { value: inner, request_input: false, .. } | Expr::Copy { value: inner } => value = inner,
            Expr::Select { yes: Value::Bytes(_), no: Value::Bytes(_), .. } => return Some(value),
            _ => return None,
        }
    }
    matches!(value, Value::Bytes(_)).then_some(value)
}

pub(crate) fn measure(arena: &mut Expressions, op: PureOp, value: &Value) -> Option<Value> {
    let Value::Dynamic { id, .. } = byte_source(arena, value)? else { return None; };
    let Expr::Select { test, yes: Value::Bytes(yes), no: Value::Bytes(no) } =
        &arena.nodes[id.0 as usize] else { return None; };
    if !stable_scalar(arena, test) { return None; }
    let result = |bytes: &[u8]| match op {
        PureOp::Empty => Some(Value::Bool(bytes.is_empty())),
        PureOp::ByteSize => Some(Value::int(bytes.len() as i64)),
        PureOp::CharacterLength if bytes.is_ascii() => Some(Value::int(bytes.len() as i64)),
        _ => None,
    };
    let (yes, no) = (result(yes)?, result(no)?);
    arena.select(test.as_ref().clone(), yes, no).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::expr::Encoding;

    #[test]
    fn measurement_preserves_the_ruby_value_and_uses_the_original_condition() {
        let mut arena = Expressions::default();
        let field = arena.intern(Expr::Field(b"path".to_vec()), Types::BYTES);
        let size = arena.apply(PureOp::ByteSize, vec![field], Types::INT);
        let test = arena.apply(PureOp::Greater, vec![size, Value::int(1)], Types::BOOL);
        let number = arena.select(test.clone(), Value::int(-12), Value::int(4)).unwrap();
        let text = arena.apply(PureOp::ToString, vec![number.clone()], Types::BYTES);
        let width = arena.select(test.clone(), Value::int(3), Value::int(1)).unwrap();
        for op in [PureOp::ByteSize, PureOp::CharacterLength] {
            assert_eq!(arena.apply(op, vec![text.clone()], Types::INT), width);
        }
        assert_eq!(arena.apply(PureOp::Empty, vec![text.clone()], Types::BOOL), Value::Bool(false));
        assert_eq!(arena.encoding(&text), Some(Encoding::Ascii));
        assert_ne!(text, arena.apply(PureOp::ToString, vec![number], Types::BYTES));

        let utf8 = arena.select(test, Value::text("あ"), Value::text("a")).unwrap();
        assert_eq!(measure(&mut arena, PureOp::ByteSize, &utf8), Some(width));
        assert_eq!(measure(&mut arena, PureOp::CharacterLength, &utf8), None);
    }

    #[test]
    fn a_copy_can_capture_an_earlier_condition_or_be_written_through_an_alias() {
        let mut arena = Expressions::default();
        let slot = arena.fresh(Expr::Parameter {
            encoding: None, valid: false, pair: None, private_pair: false,
        }, Types::BOOL);
        let bytes = arena.select(slot, Value::text("yes"), Value::text("no")).unwrap();
        let copy = arena.fresh_copy(bytes);
        assert_eq!(measure(&mut arena, PureOp::ByteSize, &copy), None);

        let field = arena.intern(Expr::Field(b"key".to_vec()), Types::OPTIONAL_BYTES);
        let bytes = arena.select(field, Value::text("a"), Value::text("")).unwrap();
        let copy = arena.fresh_copy(bytes);
        let encoded = arena.encoded(copy.clone(), Encoding::Ascii, Types::BYTES);
        assert!(byte_source(&arena, &encoded).is_some());
        arena.shared_string_writes = true;
        arena.note_string_escape(&copy);
        assert!(byte_source(&arena, &encoded).is_none());
    }
}
