//! Version private runtime Arrays so old scalar reads keep their source value.
use crate::{
    arrays::{returning, scalar_array},
    builtins::Failure,
    expr::{self, ArrayEdit, Expr, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn private_scalar(m: &Machine, array: &Value) -> bool {
    let Value::Dynamic { id, types: Types::ARRAY } = array else { return false };
    let arena = m.expressions.borrow();
    let node = match arena.split_result(array).unwrap_or(&arena.nodes[id.0 as usize]) {
        Expr::ReadBacktrace { value: Value::Dynamic { id, .. } } => &arena.nodes[id.0 as usize],
        node => node,
    };
    (matches!(
        node,
        Expr::Split { .. } | Expr::SplitFields { .. } | Expr::ArrayCopy { .. }
            | Expr::ArrayConcat { .. } | Expr::ArrayWithPrefix { .. } | Expr::Iterate { .. }
            | Expr::ScanOutput { part: expr::ScanPart::Column { .. }, .. }
            | Expr::ArrayEdit { .. } | Expr::ArrayWindow { .. }
            | Expr::HandlerValue { .. } | Expr::BacktraceConcat { .. }
    ) || matches!(node, Expr::BacktracePrefix { tail, .. } if *tail != Value::Nil))
        && arena.element(array).is_some_and(|(types, _)| types.subset(Types(15)))
}

// A callback can replace a private Array allocated in its own scope.
// Rebinding an outer Array would lose the mutations on the next trip.
// Follow snapshots to the allocation, even if the read itself is local.
pub(crate) fn allocated_in_callback(arena: &expr::Expressions, scope: Option<crate::ids::ExprId>, array: &Value) -> bool {
    let Some(scope) = scope else { return false };
    let mut value = array;
    while let Value::Dynamic { id, .. } = value {
        if arena.scopes.get(id) != Some(&scope) { return false; }
        match arena.nodes.get(id.0 as usize) {
            Some(Expr::Snapshot { value: source, .. }) => value = source,
            Some(Expr::ArrayEdit { edit, .. }) if matches!(edit.as_ref(), ArrayEdit::UniqueIntegers) => return true,
            Some(Expr::Split { .. } | Expr::SplitFields { .. } | Expr::ArrayCopy { .. }
                | Expr::ArrayConcat { .. } | Expr::ArrayWindow { .. } | Expr::Iterate { .. }) => return true,
            _ => break,
        }
    }
    false
}

pub(crate) fn local_mapping(arena: &expr::Expressions, scope: crate::ids::ExprId, key: &Value, value: &Value) -> bool {
    let (Value::Dynamic { id, types: Types::ARRAY }, Value::Dynamic { id: mapped, types: Types::ARRAY }) =
        (key, value) else { return false };
    if matches!(arena.nodes[id.0 as usize], Expr::EachArray { shared: false, .. }) {
        return arena.scopes.get(id) == Some(&scope) && arena.scopes.get(mapped) == Some(&scope)
            && crate::array_facts::allocation(arena, value).is_some();
    }
    allocated_in_callback(arena, Some(scope), key) && (
        matches!(&arena.nodes[mapped.0 as usize], Expr::Iterate { array, .. } if array == key)
        || (matches!(arena.nodes[id.0 as usize], Expr::Iterate { .. })
            || matches!(&arena.nodes[id.0 as usize],
                Expr::ArrayEdit { edit, .. } if matches!(edit.as_ref(), ArrayEdit::UniqueIntegers))
            || arena.split_result(key).is_some())
            && arena.scopes.get(mapped) == Some(&scope) && crate::array_facts::allocation(arena, value).is_some())
}

fn frozen(m: &Machine, array: &Value) -> bool {
    m.state.frozen_arrays.contains(array)
        || array.local().is_ok_and(|id| m.state.frozen.contains(&id))
}

pub(crate) fn mutable(m: &Machine, array: &Value) -> Result<(), Failure> {
    if frozen(m, array) {
        return Err(error("FrozenError", Value::text("can't modify frozen Array")));
    }
    Ok(())
}

pub(crate) fn rotation_count(m: &Machine, args: &[Value]) -> Result<Value, Failure> {
    match args {
        [] => Ok(Value::int(1)),
        [count] if m.expressions.borrow().integer_interval(count, 64).is_some() => Ok(count.clone()),
        [_] => Err("Array rotation requires a represented Integer count".into()),
        _ => Err(Failure::Ruby(Value::error("ArgumentError"))),
    }
}

fn transform(
    m: &mut Machine, array: &Value, name: &str, args: &[Value], destination: usize,
) -> Result<Option<Step>, Failure> {
    if name == "uniq" && args.is_empty()
        && (private_scalar(m, array) || matches!(m.expressions.borrow().ordered_result(array), Some(Expr::Iterate { .. })))
        && m.expressions.borrow().element(array).is_some_and(|(items, _)| items == Types::INT)
    {
        // Blockless uniq preserves the first occurrence. Only bypass the
        // Ruby traversal when equality and the seen-key operations are core.
        for (owner, selector) in [("Integer", "eql?"), ("Integer", "hash"), ("Array", "each"),
            ("Array", "<<"), ("Hash", "key?"), ("Hash", "[]=")] {
            crate::dynamic::verify(m, owner, selector, false)?;
        }
        let result = m.expressions.borrow_mut().fresh(
            Expr::ArrayEdit { array: array.clone(), edit: ArrayEdit::UniqueIntegers.into() }, Types::ARRAY,
        );
        return returning(m, result, destination);
    }
    let reverse = match name {
        "reverse" | "reverse!" => true,
        "rotate" | "rotate!" => false,
        _ => return Ok(None),
    };
    let mutation = name.ends_with('!');
    if reverse && !args.is_empty() {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    let edit = if reverse {
        ArrayEdit::Reverse
    } else {
        ArrayEdit::Rotate(rotation_count(m, args)?)
    };
    if mutation && !private_scalar(m, array) {
        return Ok(None);
    }
    if mutation {
        mutable(m, array)?;
    }
    let next = m.expressions.borrow_mut().fresh(
        Expr::ArrayEdit { array: array.clone(), edit: edit.into() }, Types::ARRAY,
    );
    if !mutation {
        return returning(m, next, destination);
    }
    m.state = m.state.put_alias(array.clone(), next.clone())?;
    returning(m, next, destination)
}

pub(crate) fn send(
    m: &mut Machine,
    array: &Value,
    name: &str,
    args: &[Value],
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if let Some(step) = transform(m, array, name, args, destination)? {
        return Ok(Some(step));
    }
    let (min, max) = match name {
        "push" => (0, usize::MAX),
        "<<" | "replace" => (1, 1),
        "pop" => (0, 1),
        "[]=" => (2, 3),
        "clear" | "freeze" | "frozen?" => (0, 0),
        _ => return Ok(None),
    };
    if !private_scalar(m, array) {
        return Ok(None);
    }
    if !(min..=max).contains(&args.len()) {
        let expected = if min == max { min.to_string() } else { format!("{min}..{max}") };
        let message = format!("wrong number of arguments (given {}, expected {expected})", args.len());
        return Err(error("ArgumentError", Value::text(&message)));
    }
    if matches!((name, args), ("pop", [_]) | ("[]=", [_, _, _])) {
        return Ok(None);
    }
    match (name, args) {
        ("frozen?", []) => return returning(m, Value::Bool(m.state.frozen_arrays.contains(array)), destination),
        ("freeze", []) => {
            m.state.frozen_arrays.insert(array.clone());
            return returning(m, array.clone(), destination);
        }
        _ => {}
    }
    mutable(m, array)?;
    let (edit, result) = match (name, args) {
        ("pop", []) => {
            let (element, _) = m.expressions.borrow().element(array).ok_or("Array pop element")?;
            let item = m.expressions.borrow_mut().apply(
                PureOp::ArrayAt, vec![array.clone(), Value::int(-1)], element.union(Types::NIL),
            );
            (ArrayEdit::Pop, Some(item))
        }
        ("clear", []) => (ArrayEdit::Clear, None),
        ("replace", [source]) => {
            if source == array {
                return returning(m, array.clone(), destination);
            }
            let value = scalar_array(m, source)?;
            let arena = m.expressions.borrow();
            if !arena.element(&value).is_some_and(|(types, _)| types.subset(Types(15))) {
                return Err("runtime Array replace needs represented scalar elements".into());
            }
            let items = if let Value::Dynamic { id, .. } = &value {
                match &arena.nodes[id.0 as usize] {
                    Expr::ArrayLiteral { items } => items.clone(),
                    _ => Vec::new(),
                }
            } else {
                Vec::new()
            };
            drop(arena);
            for item in &items {
                retain(m, item)?;
            }
            (ArrayEdit::Replace(value), None)
        }
        ("push", []) => return returning(m, array.clone(), destination),
        ("push", items) | ("<<", items @ [_]) => {
            for item in items {
                retain(m, item)?;
            }
            let values = m.expressions.borrow_mut().fresh(
                Expr::ArrayLiteral { items: items.to_vec() }, Types::ARRAY,
            );
            (ArrayEdit::Append(values), None)
        }
        ("[]=", [index, item]) => {
            let (low, high) = m.expressions.borrow().integer_interval(index, 64)
                .ok_or("runtime Array assignment needs a bounded Integer index")?;
            if low < -(1 << 20) || high > 1 << 20 {
                return Err("runtime Array assignment index outside supported range".into());
            }
            if low < 0 {
                let (minimum, test) = {
                    let mut arena = m.expressions.borrow_mut();
                    let length = arena.apply(PureOp::ByteSize, vec![array.clone()], Types::INT);
                    let minimum = arena.apply(PureOp::Subtract, vec![Value::int(0), length], Types::INT);
                    let test = arena.apply(
                        PureOp::GreaterEqual, vec![index.clone(), minimum.clone()], Types::BOOL,
                    );
                    (minimum, test)
                };
                match crate::branch_facts::known(m, &test) {
                    None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
                    Some(false) => return Err(index_error(m, index, minimum)),
                    Some(true) => {}
                }
            }
            retain(m, item)?;
            (
                ArrayEdit::Set { index: index.clone(), item: item.clone(), may_gap: high > 0 },
                Some(item.clone()),
            )
        }
        _ => return Ok(None),
    };
    let next = m.expressions.borrow_mut().fresh(
        Expr::ArrayEdit { array: array.clone(), edit: edit.into() }, Types::ARRAY,
    );
    m.state = m.state.put_alias(array.clone(), next.clone())?;
    returning(m, result.unwrap_or(next), destination)
}

pub(crate) fn retain(m: &mut Machine, value: &Value) -> Result<(), Failure> {
    let types = expr::types(value).filter(|types| types.subset(Types(15)))
        .ok_or("runtime Array write needs a represented scalar")?;
    if types.contains(Types::BYTES) {
        if let Value::Dynamic { id, .. } = value {
            m.expressions.borrow_mut().note_string_escape(value);
            m.state.escaped_bytes.insert(value.clone());
            m.state.escaped_bytes.insert(Value::Dynamic { id: *id, types: Types::BYTES });
        }
    }
    Ok(())
}

pub(crate) fn index_error(m: &Machine, index: &Value, minimum: Value) -> Failure {
    let mut arena = m.expressions.borrow_mut();
    let prefix = if let Ok(index) = index.small() {
        Value::text(&format!("index {index} too small for array; minimum: "))
    } else {
        let index = arena.apply(PureOp::ToString, vec![index.clone()], Types::BYTES);
        let prefix = arena.apply(PureOp::Concat, vec![Value::text("index "), index], Types::BYTES);
        arena.apply(
            PureOp::Concat,
            vec![prefix, Value::text(" too small for array; minimum: ")],
            Types::BYTES,
        )
    };
    let minimum = arena.apply(PureOp::ToString, vec![minimum], Types::BYTES);
    let message = arena.apply(PureOp::Concat, vec![prefix, minimum], Types::BYTES);
    error("IndexError", message)
}

pub(crate) fn error(class: &str, message: Value) -> Failure {
    Failure::Ruby(Value::Error {
        class: class.into(),
        message: Box::new(message),
        identity: Box::new(Value::Nil),
        backtrace: Box::new(Value::Nil),
        cause: Box::new(Value::Nil),
        cause_explicit: false,
    })
}
