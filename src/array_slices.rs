//! Read and splice ranges of a runtime Array without changing older versions.
use crate::{
    array_edits::{error, index_error, mutable, private_scalar, retain},
    arrays::{returning, scalar_array},
    builtins::Failure,
    dynamic::verify,
    expr::{self, ArrayEdit, Expr, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

type ResultStep = Result<Option<Step>, Failure>;

/// Follow the old span calculation for a source-known Array. The slice RHS
/// is copied before an edit so assignment from the receiver itself is safe.
pub(crate) fn local(
    m: &mut Machine, array: &Value, owner: &str, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> ResultStep {
    if !matches!(name, "[]" | "slice" | "[]=" | "slice!") {
        return Ok(None);
    }
    let assign = name == "[]=";
    let (selectors, rhs) = if assign {
        let Some((value, selectors)) = args.split_last() else { return Ok(None) };
        (selectors, Some(value))
    } else {
        (args, None)
    };
    let size = m.state.object(array)?.data.len() as i128;
    let numeric = |value: &Value| -> Option<i128> {
        if let Value::Float(bits) = value {
            let number = f64::from_bits(*bits);
            if !(i64::MIN as f64..-(i64::MIN as f64)).contains(&number) { return None; }
            return Some(i128::from(number as i64));
        }
        value.small().ok().map(i128::from)
    };
    let normalize = |i| if i < 0 { size + i } else { i };
    let (start, count, span) = match selectors {
        [key] => {
            if let Some(bounds) = range(m, key)? {
                let start = if bounds.start == Value::Nil { Some(0) } else { numeric(&bounds.start).map(normalize) };
                let end = if bounds.end == Value::Nil { Some(size) } else {
                    numeric(&bounds.end).map(|end| normalize(end) + i128::from(!bounds.exclusive))
                };
                let (Some(start), Some(end)) = (start, end) else { return Ok(None) };
                (start, (end - start).max(0), true)
            } else {
                if name == "[]" && !matches!(key, Value::Float(_)) { return Ok(None); }
                let Some(start) = numeric(key).map(normalize) else { return Ok(None) };
                (start, 1, false)
            }
        }
        [index, count] => {
            let (Some(start), Some(count)) = (numeric(index).map(normalize), numeric(count)) else { return Ok(None) };
            (start, count, true)
        }
        _ => return Ok(None),
    };
    verify(m, owner, name, implicit)?;
    if selectors.iter().any(|value| matches!(value, Value::Float(_))) {
        verify(m, "Float", "to_int", false)?;
    }
    if assign || name == "slice!" { mutable(m, array)?; }
    if start < 0 || count < 0 || (!assign && (start > size || !span && start == size)) {
        if rhs.is_some() {
            if count < 0 {
                return Err(crate::array_core::error("IndexError", &format!("negative length ({count})")));
            }
            if selectors.len() == 1 && range(m, &selectors[0])?.is_some() {
                return Err(crate::array_core::error("RangeError", "range out of bounds"));
            }
            return Err(crate::array_core::error("IndexError", "index too small for array"));
        }
        return returning(m, Value::Nil, destination);
    }
    let mut items = m.state.object(array)?.data.clone();
    let start: usize = start.try_into().map_err(|_| "Array slice start exceeds static budget")?;
    let end = start + count.min((size - start as i128).max(0)) as usize;
    if let Some(rhs) = rhs {
        let replacement = if span && crate::collection_equality::known_kind(m, rhs)? == Some("Array") {
            m.state.object(rhs)?.data.clone()
        } else {
            if span {
                let owner = m.world.owner(rhs, &m.state)?;
                if expr::types(rhs).is_some_and(|types| types.contains(Types::ARRAY))
                    || crate::reflection::presence(&m.world, &owner, "to_ary")?.0
                {
                    return Ok(None);
                }
            }
            vec![rhs.clone()]
        };
        if start.max(items.len()).saturating_add(replacement.len()).saturating_sub(end - start) > 4096 {
            return Err("Array slice assignment exceeds static budget".into());
        }
        if start > items.len() { items.resize(start, Value::Nil); }
        items.splice(start..end, replacement);
        m.state = m.state.replace_data(array, items)?;
        return returning(m, rhs.clone(), destination);
    }
    let selected = items[start..end].to_vec();
    if name == "slice!" {
        items.drain(start..end);
        m.state = m.state.replace_data(array, items)?;
    }
    if !span {
        return returning(m, selected.into_iter().next().unwrap_or(Value::Nil), destination);
    }
    let (copy, state) = m.state.allocate("Array", "Array", Default::default(), selected);
    m.state = state;
    returning(m, copy, destination)
}

pub(crate) fn send(
    m: &mut Machine,
    array: &Value,
    name: &str,
    args: &[Value],
    destination: usize,
) -> ResultStep {
    match (name, args) {
        ("first" | "last" | "pop" | "shift", [count]) => {
            ends(m, array, name, Some(count), destination)
        }
        ("shift", []) => ends(m, array, name, None, destination),
        ("unshift" | "prepend", items) => prepend(m, array, items, destination),
        ("insert", [index, items @ ..]) => insert(m, array, index, items, destination),
        ("delete_at" | "slice!", [index]) if expr::types(index) == Some(Types::INT) => {
            delete_at(m, array, name, index, destination)
        }
        ("[]" | "slice" | "slice!", [start, count]) => {
            let (start, count) = (start.clone(), count.clone());
            slice(m, array, name, start, count, false, destination)
        }
        ("[]=" | "[]" | "slice" | "slice!", [first, ..]) => {
            let Some(range) = range(m, first)? else {
                return if let ("[]=", [start, count, value]) = (name, args) {
                    assign(m, array, start, count, value, None, destination)
                } else {
                    Ok(None)
                };
            };
            match (name, args) {
                ("[]=", [_, value]) => {
                    assign(m, array, &range.start, &Value::Nil, value, Some(&range), destination)
                }
                ("[]" | "slice" | "slice!", [_]) => {
                    let (start, count) = range.window(m, array)?;
                    slice(m, array, name, start, count, true, destination)
                }
                _ => Ok(None),
            }
        }
        _ => Ok(None),
    }
}

fn op(m: &Machine, op: PureOp, lhs: Value, rhs: Value, types: Types) -> Value {
    m.expressions.borrow_mut().apply(op, vec![lhs, rhs], types)
}

fn length(m: &Machine, array: &Value) -> Value {
    m.expressions.borrow_mut().apply(PureOp::ByteSize, vec![array.clone()], Types::INT)
}

fn bound(m: &Machine, value: &Value) -> Result<(i128, i128), Failure> {
    m.expressions.borrow().integer_interval(value, 64)
        .filter(|&(low, high)| low >= -(1 << 20) && high <= 1 << 20)
        .ok_or_else(|| "runtime Array slice requires a bounded Integer position or count".into())
}

// A found index and the position immediately following it are both
// legal slice boundaries, including the empty suffix at the array end.
fn valid_boundary(m: &Machine, array: &Value, position: &Value) -> bool {
    let arena = m.expressions.borrow();
    if arena.array_position(array, position).is_some() { return true; }
    let Value::Dynamic { id, types: Types::INT } = position else { return false };
    matches!(&arena.nodes[id.0 as usize], Expr::Apply { op: PureOp::Add, args }
        if arena.array_position(array, &args[0]).is_some() && args[1].small() == Ok(1))
}

fn normalize(m: &Machine, raw: &Value, size: Value) -> Result<Value, Failure> {
    let (low, high) = bound(m, raw)?;
    if low >= 0 {
        return Ok(raw.clone());
    }
    let adjusted = op(m, PureOp::Add, raw.clone(), size, Types::INT);
    if high < 0 {
        return Ok(adjusted);
    }
    let negative = op(m, PureOp::Less, raw.clone(), Value::int(0), Types::BOOL);
    Ok(m.expressions.borrow_mut().select(negative, adjusted, raw.clone())?)
}

fn nonnegative(m: &Machine, value: &Value) -> Value {
    op(m, PureOp::GreaterEqual, value.clone(), Value::int(0), Types::BOOL)
}

fn refine(test: Value) -> ResultStep {
    Ok(Some(Step::Refine { value: test, nil_test: false }))
}

fn window(m: &Machine, array: &Value, start: Value, count: Value, nullable: bool) -> Value {
    let types = if nullable { Types::ARRAY.union(Types::NIL) } else { Types::ARRAY };
    m.expressions.borrow_mut().fresh(Expr::ArrayWindow { array: array.clone(), start, count: count.into() }, types)
}

/// Multiple assignment makes a fresh Array even if the prefix exhausted
/// the input. A short suffix is filled left to right, then padded with nil.
pub(crate) fn rest_assignment(
    m: &Machine, input: &Value, pre: usize, post: usize,
) -> Result<(Value, Vec<Value>, Option<crate::runtime_hashes::Action>), Failure> {
    let shared = crate::runtime_hashes::shared_array(m, input);
    let array = shared.as_ref().or_else(|| match input {
        Value::Local(id) => m.state.runtime_arrays.get(id),
        _ => None,
    }).unwrap_or(input);
    let Some((items, _)) = m.expressions.borrow().element(array) else {
        return Err("rest destructuring needs a known Array layout".into());
    };
    if expr::types(array) != Some(Types::ARRAY) || !items.subset(Types(15))
        || shared.is_some() && (post != 0 || !m.building_graph() || m.pure_array_callback)
    {
        return Err("rest destructuring needs a known Array layout".into());
    }
    let size = length(m, array);
    let prefix = Value::int(pre as i64);
    let enough = op(m, PureOp::GreaterEqual, size.clone(), prefix.clone(), Types::BOOL);
    let start = m.expressions.borrow_mut().select(enough, prefix, size.clone())?;
    let available = op(m, PureOp::Subtract, size, start.clone(), Types::INT);
    let count = if post == 0 { available } else {
        let rest = op(m, PureOp::Subtract, available, Value::int(post as i64), Types::INT);
        let positive = nonnegative(m, &rest);
        m.expressions.borrow_mut().select(positive, rest, Value::int(0))?
    };
    let rest = window(m, array, start.clone(), count.clone(), false);
    if shared.is_some() {
        // Copy the slots now, before a later instruction can mutate an alias.
        let (copy, read) = crate::predicate_values::snapshot(m, rest)?;
        return Ok((copy, vec![], Some(read)));
    }
    let mut suffix = Vec::with_capacity(post);
    if post > 0 {
        let end = op(m, PureOp::Add, start, count, Types::INT);
        for offset in 0..post {
            let index = op(m, PureOp::Add, end.clone(), Value::int(offset as i64), Types::INT);
            suffix.push(op(m, PureOp::ArrayAt, array.clone(), index, items.union(Types::NIL)));
        }
    }
    Ok((rest, suffix, None))
}

fn update(
    m: &mut Machine,
    array: &Value,
    edit: ArrayEdit,
    result: Option<Value>,
    destination: usize,
) -> ResultStep {
    let next = m.expressions.borrow_mut().fresh(
        Expr::ArrayEdit { array: array.clone(), edit: edit.into() }, Types::ARRAY,
    );
    m.state = m.state.put_alias(array.clone(), next.clone())?;
    returning(m, result.unwrap_or(next), destination)
}

fn ends(
    m: &mut Machine,
    array: &Value,
    name: &str,
    count: Option<&Value>,
    destination: usize,
) -> ResultStep {
    let edit = matches!(name, "pop" | "shift");
    if edit {
        if !private_scalar(m, array) {
            return Ok(None);
        }
        mutable(m, array)?;
    }
    let zero = Value::int(0);
    let size = length(m, array);
    let requested = count.cloned().unwrap_or_else(|| Value::int(1));
    let (low, _) = bound(m, &requested)?;
    if low < 0 {
        let test = nonnegative(m, &requested);
        match crate::branch_facts::known(m, &test) {
            None => return refine(test),
            Some(false) if name == "shift" => {
                let empty = op(m, PureOp::Equal, size.clone(), zero.clone(), Types::BOOL);
                return match crate::branch_facts::known(m, &empty) {
                    None => refine(empty),
                    Some(false) => Err(error("ArgumentError", Value::text("negative array shift"))),
                    Some(true) => returning(m, window(m, array, zero.clone(), zero, false), destination),
                };
            }
            Some(false) => return Err(error("ArgumentError", Value::text("negative array size"))),
            Some(true) => {}
        }
    }
    let in_bounds = op(m, PureOp::LessEqual, requested.clone(), size.clone(), Types::BOOL);
    let taken = m.expressions.borrow_mut().select(in_bounds, requested, size.clone())?;
    let rest = op(m, PureOp::Subtract, size, taken.clone(), Types::INT);
    let tail = matches!(name, "last" | "pop");
    let start = if tail { rest.clone() } else { zero.clone() };
    let result = if count.is_some() {
        window(m, array, start, taken.clone(), false)
    } else {
        let (types, _) = m.expressions.borrow().element(array).ok_or("Array shift element")?;
        op(m, PureOp::ArrayAt, array.clone(), zero.clone(), types.union(Types::NIL))
    };
    if edit {
        let remainder = window(m, array, if tail { zero } else { taken }, rest, false);
        m.state = m.state.put_alias(array.clone(), remainder)?;
    }
    returning(m, result, destination)
}

fn slice(
    m: &mut Machine,
    array: &Value,
    name: &str,
    mut start: Value,
    count: Value,
    range: bool,
    destination: usize,
) -> ResultStep {
    let edit = name == "slice!";
    if edit {
        if !private_scalar(m, array) {
            return Ok(None);
        }
        mutable(m, array)?;
    }
    let size = length(m, array);
    if !range {
        bound(m, &count)?;
        start = normalize(m, &start, size.clone())?;
    }
    if !edit {
        let present = range && valid_boundary(m, array, &start);
        return returning(m, window(m, array, start, count, !present), destination);
    }
    for test in [
        nonnegative(m, &start),
        nonnegative(m, &count),
        op(m, PureOp::LessEqual, start.clone(), size, Types::BOOL),
    ] {
        match crate::branch_facts::known(m, &test) {
            None => return refine(test),
            Some(false) => return returning(m, Value::Nil, destination),
            Some(true) => {}
        }
    }
    let result = window(m, array, start.clone(), count.clone(), false);
    update(m, array, ArrayEdit::Splice { start, count, replacement: None, may_gap: false },
           Some(result), destination)
}

fn delete_at(
    m: &mut Machine, array: &Value, name: &str, index: &Value, destination: usize,
) -> ResultStep {
    if !private_scalar(m, array) {
        return Ok(None);
    }
    if name == "slice!" {
        mutable(m, array)?;
    }
    let size = length(m, array);
    let start = normalize(m, index, size.clone())?;
    for test in [
        nonnegative(m, &start),
        op(m, PureOp::Less, start.clone(), size, Types::BOOL),
    ] {
        match crate::branch_facts::known(m, &test) {
            None => return refine(test),
            Some(false) => return returning(m, Value::Nil, destination),
            Some(true) => {}
        }
    }
    if name == "delete_at" {
        mutable(m, array)?;
    }
    let (types, _) = m.expressions.borrow().element(array).ok_or("Array delete element")?;
    let result = op(m, PureOp::ArrayAt, array.clone(), start.clone(), types);
    update(m, array, ArrayEdit::Splice {
        start, count: Value::int(1), replacement: None, may_gap: false,
    }, Some(result), destination)
}

fn prepend(m: &mut Machine, array: &Value, items: &[Value], destination: usize) -> ResultStep {
    if !private_scalar(m, array) {
        return Ok(None);
    }
    mutable(m, array)?;
    if items.is_empty() {
        return returning(m, array.clone(), destination);
    }
    let replacement = literal(m, items)?;
    update(m, array, ArrayEdit::Splice {
        start: Value::int(0), count: Value::int(0), replacement: Some(replacement), may_gap: false,
    }, None, destination)
}

fn insert(m: &mut Machine, array: &Value, index: &Value, items: &[Value], destination: usize) -> ResultStep {
    if !private_scalar(m, array) {
        return Ok(None);
    }
    mutable(m, array)?;
    if items.is_empty() {
        return returning(m, array.clone(), destination);
    }
    let size = length(m, array);
    let origin = op(m, PureOp::Add, size, Value::int(1), Types::INT);
    let start = normalize(m, index, origin.clone())?;
    let test = nonnegative(m, &start);
    match crate::branch_facts::known(m, &test) {
        None => return refine(test),
        Some(false) => {
            let minimum = op(m, PureOp::Subtract, Value::int(0), origin, Types::INT);
            return Err(index_error(m, index, minimum));
        }
        Some(true) => {}
    }
    let replacement = literal(m, items)?;
    update(m, array, ArrayEdit::Splice {
        start, count: Value::int(0), replacement: Some(replacement), may_gap: true,
    }, None, destination)
}

fn literal(m: &mut Machine, items: &[Value]) -> Result<Value, Failure> {
    for item in items {
        retain(m, item)?;
    }
    Ok(m.expressions.borrow_mut().fresh(
        Expr::ArrayLiteral { items: items.to_vec() }, Types::ARRAY,
    ))
}

fn replacement(m: &mut Machine, value: &Value) -> Result<Value, Failure> {
    let array = expr::types(value) == Some(Types::ARRAY)
        || matches!(value, Value::Local(_) if m.state.object(value)?.kind == "Array");
    if array {
        verify(m, "Array", "to_ary", false)?;
        let array = scalar_array(m, value)?;
        let arena = m.expressions.borrow();
        if !arena.element(&array).is_some_and(|(types, _)| types.subset(Types(15))) {
            return Err("runtime Array splice needs represented scalar elements".into());
        }
        let items = match &array {
            Value::Dynamic { id, .. } => match &arena.nodes[id.0 as usize] {
                Expr::ArrayLiteral { items } => items.clone(),
                _ => Vec::new(),
            },
            _ => Vec::new(),
        };
        drop(arena);
        for item in &items {
            retain(m, item)?;
        }
        return Ok(array);
    }
    let types = expr::types(value).filter(|types| types.subset(Types(15)))
        .ok_or("runtime Array splice needs an Array or represented scalar")?;
    for (kind, _, class) in m.world.runtime_classes.clone().iter() {
        if types.contains(kind) && crate::reflection::presence(&m.world, class, "to_ary")?.0 {
            return Err("runtime Array splice needs analyzed to_ary conversion".into());
        }
    }
    literal(m, std::slice::from_ref(value))
}

fn assign(
    m: &mut Machine,
    array: &Value,
    index: &Value,
    count: &Value,
    value: &Value,
    range: Option<&Range>,
    destination: usize,
) -> ResultStep {
    if !private_scalar(m, array) {
        return Ok(None);
    }
    mutable(m, array)?;
    let size = length(m, array);
    let (start, count) = if let Some(range) = range {
        range.window(m, array)?
    } else {
        let (low, _) = bound(m, count)?;
        if low < 0 {
            let test = nonnegative(m, count);
            match crate::branch_facts::known(m, &test) {
                None => return refine(test),
                Some(false) => {
                    let mut arena = m.expressions.borrow_mut();
                    let number = arena.apply(PureOp::ToString, vec![count.clone()], Types::BYTES);
                    let prefix = arena.apply(PureOp::Concat, vec![Value::text("negative length ("), number], Types::BYTES);
                    let message = arena.apply(PureOp::Concat, vec![prefix, Value::text(")")], Types::BYTES);
                    return Err(error("IndexError", message));
                }
                Some(true) => {}
            }
        }
        (normalize(m, index, size.clone())?, count.clone())
    };
    let test = nonnegative(m, &start);
    match crate::branch_facts::known(m, &test) {
        None => return refine(test),
        Some(false) => {
            return Err(if let Some(range) = range {
                range.out_of_range(m)
            } else {
                let minimum = op(m, PureOp::Subtract, Value::int(0), size, Types::INT);
                index_error(m, index, minimum)
            });
        }
        Some(true) => {}
    }
    let replacement = replacement(m, value)?;
    update(m, array, ArrayEdit::Splice { start, count, replacement: Some(replacement), may_gap: true },
           Some(value.clone()), destination)
}

struct Range {
    start: Value,
    end: Value,
    exclusive: bool,
}

fn range(m: &mut Machine, value: &Value) -> Result<Option<Range>, Failure> {
    let Value::Local(_) = value else { return Ok(None) };
    let object = m.state.object(value)?;
    if object.kind != "Range" || object.class != "Range" {
        return Ok(None);
    }
    let [start, end, Value::Bool(exclusive)] = object.data.as_slice() else {
        return Err("Array slice Range layout".into());
    };
    let range = Range { start: m.resolve(start), end: m.resolve(end), exclusive: *exclusive };
    for selector in ["begin", "end", "exclude_end?"] {
        verify(m, "Range", selector, false)?;
    }
    Ok(Some(range))
}

impl Range {
    fn window(&self, m: &Machine, array: &Value) -> Result<(Value, Value), Failure> {
        let size = length(m, array);
        let zero = Value::int(0);
        let start = if self.start == Value::Nil {
            zero.clone()
        } else if valid_boundary(m, array, &self.start) {
            self.start.clone()
        } else {
            normalize(m, &self.start, size.clone())?
        };
        let end = if self.end == Value::Nil {
            size
        } else {
            let end = if valid_boundary(m, array, &self.end) { self.end.clone() }
                else { normalize(m, &self.end, size)? };
            if self.exclusive { end } else { op(m, PureOp::Add, end, Value::int(1), Types::INT) }
        };
        let count = op(m, PureOp::Subtract, end, start.clone(), Types::INT);
        let positive = nonnegative(m, &count);
        Ok((start, m.expressions.borrow_mut().select(positive, count, zero)?))
    }

    fn out_of_range(&self, m: &Machine) -> Failure {
        let mut arena = m.expressions.borrow_mut();
        let mut message = Value::text("");
        for part in [
            self.start.clone(),
            Value::text(if self.exclusive { "..." } else { ".." }),
            self.end.clone(),
            Value::text(" out of range"),
        ] {
            if part != Value::Nil {
                let part = if expr::types(&part) == Some(Types::INT) {
                    arena.apply(PureOp::ToString, vec![part], Types::BYTES)
                } else {
                    part
                };
                message = arena.apply(PureOp::Concat, vec![message, part], Types::BYTES);
            }
        }
        error("RangeError", message)
    }
}
