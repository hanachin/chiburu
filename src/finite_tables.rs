//! Read initialized integer and frozen String tables through the native Array ABI.
use crate::{
    arrays::returning,
    builtins::Failure,
    expr::{self, Expr, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn lookup(
    m: &mut Machine,
    mut items: Vec<Value>,
    index: &Value,
    (low, high): (i128, i128),
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(first) = items.iter().position(|value| *value != Value::Nil) else {
        return returning(m, Value::Nil, destination);
    };
    let last = items
        .iter()
        .rposition(|value| *value != Value::Nil)
        .unwrap();
    let occupied = &mut items[first..=last];
    let element = if occupied.iter().all(|value| {
        value
            .small()
            .is_ok_and(|number| (-(1i64 << 60)..(1i64 << 60)).contains(&number))
    }) {
        Types::INT
    } else {
        let mut trial = m.clone();
        let mut encoding = None;
        for value in occupied {
            let materialized = trial.materialize(value)?;
            if expr::types(&materialized) != Some(Types::BYTES)
                || !trial.state.frozen_bytes.contains(&materialized)
            {
                return Ok(None);
            }
            let Some((_, mode)) = m.expressions.borrow().literal_content(&materialized) else {
                return Ok(None);
            };
            if encoding.is_some_and(|previous| previous != mode) {
                return Ok(None);
            }
            encoding = Some(mode);
            *value = materialized;
        }
        m.state = trial.state;
        m.region_materializations = trial.region_materializations;
        Types::BYTES
    };

    let (first, last, size) = (first as i128, last as i128, items.len() as i128);
    let negative = (first - size, last - size);
    let positive = (first, last);
    let disjoint = |(start, end)| high < start || low > end;
    if disjoint(negative) && disjoint(positive) {
        return returning(m, Value::Nil, destination);
    }
    let contains = |(start, end)| start <= low && high <= end;
    let no_holes = first == 0 && last == size - 1 && contains((-size, size - 1));
    let types = if contains(negative) || contains(positive) || no_holes {
        element
    } else {
        element.union(Types::NIL)
    };
    let result = {
        let mut arena = m.expressions.borrow_mut();
        let table = arena.intern(Expr::ArrayLiteral { items }, Types::ARRAY);
        arena.apply(PureOp::ArrayAt, vec![table, index.clone()], types)
    };
    if let (Types::BYTES, Value::Dynamic { id, .. }) = (element, &result) {
        // The narrowed value used by a String send has the same expression ID.
        m.state.frozen_bytes.insert(Value::Dynamic {
            id: *id,
            types: Types::BYTES,
        });
    }
    returning(m, result, destination)
}
