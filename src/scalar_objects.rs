//! Scalar replacement for certified, non-escaping native String headers.
use crate::{
    expr::{Expr, Expressions},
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
                Expr::Field(_) | Expr::Body | Expr::Parameter { .. } | Expr::Copy { .. }
                | Expr::Encoded { .. }))
        {
            break;
        }
        source = inner;
        count += 1;
    }
    (source.clone(), count)
}
