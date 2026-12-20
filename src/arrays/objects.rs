//! Runtime-length maps whose elements have a fixed private object graph.
//! Only leaf values cross into Wasm. Rebuild the Ruby identities lazily on
//! indexed reads, with one cache per Array shared by all its aliases.
use super::*;
use std::{collections::BTreeMap, rc::Rc};

pub(crate) const KIND: &str = "object_rows";

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Layout(Vec<Object>);

#[derive(Debug, PartialEq, Eq)]
struct Object {
    class: String,
    frozen: bool,
    fields: Vec<(String, Field)>,
}

#[derive(Debug, PartialEq, Eq)]
enum Field {
    Link(usize),
    Constant(Value),
    Column { index: usize, ty: Types, encoding: Option<Encoding>, bound: Option<PureOp> },
}

impl Layout {
    // Number nodes before following their edges, including cycles. No local
    // IDs from the sample invocation may be stored in the shared layout.
    fn capture(arena: &expr::Expressions, first: u64, state: &State, root: Value) -> Option<(Self, Vec<Value>)> {
        let mut ids = BTreeMap::from([(root.local().ok()?, 0)]);
        let mut pending = vec![root];
        let mut nodes = vec![];
        let mut cells = vec![];
        let mut columns = std::collections::HashMap::new();
        while let Some(value) = pending.get(nodes.len()) {
            let id = value.local().ok()?;
            let obj = state.object(value).ok()?;
            if id < first || obj.kind != "Instance" || !obj.site.is_empty()
                || obj.default != Value::Nil || !obj.data.is_empty() || !obj.pairs.is_empty()
            { return None; }
            let mut fields = vec![];
            for (name, value) in &obj.ivars {
                let field = match value {
                    Value::Local(child) => Field::Link(*ids.entry(*child).or_insert_with(|| {
                        pending.push(value.clone());
                        pending.len() - 1
                    })),
                    Value::Nil | Value::Symbol(_) | Value::Class(_) | Value::Bool(_) | Value::Integer(_) =>
                        Field::Constant(value.clone()),
                    _ => {
                        let ty = expr::types(value)?;
                        if !matches!(ty, Types::INT | Types::BYTES | Types::BOOL) { return None; }
                        let bound = if ty == Types::INT {
                            let (lo, hi) = arena.integer_interval(value, 64)?;
                            if lo < crate::integer_limits::MINIMUM || hi > crate::integer_limits::MAXIMUM { return None; }
                            Some(PureOp::BoundedInteger { low: lo as i64, high: hi as i64 })
                        } else { None };
                        // A dynamic expression can allocate a String. Evaluate
                        // shared values once so both ivars see the same object.
                        let index = *columns.entry(value.clone()).or_insert_with(|| {
                            cells.push(value.clone());
                            cells.len() - 1
                        });
                        Field::Column { index, ty, encoding: arena.encoding(value), bound }
                    }
                };
                fields.push((name.clone(), field));
            }
            nodes.push(Object { class: obj.class.clone(), frozen: state.frozen.contains(&id), fields });
        }
        Some((Self(nodes), cells))
    }

    fn restore(&self, m: &mut Machine, row: &Value) -> R<Value> {
        let mut nodes = vec![];
        for obj in &self.0 {
            let (value, state) = m.state.allocate(&obj.class, "Instance", Default::default(), vec![]);
            m.state = state;
            nodes.push(value);
        }
        for (obj, value) in self.0.iter().zip(&nodes) {
            let mut fields = indexmap::IndexMap::new();
            for (name, field) in &obj.fields {
                let item = match field {
                    Field::Link(id) => nodes[*id].clone(),
                    Field::Constant(constant) => constant.clone(),
                    Field::Column { index, ty, encoding, bound } => {
                        let item = operation(m, PureOp::ArrayAt, vec![row.clone(), Value::int(*index as i64)], *ty);
                        if let Some(op) = bound {
                            operation(m, *op, vec![item], *ty)
                        } else if let Some(enc) = encoding {
                            m.expressions.borrow_mut().encoded(item, *enc, *ty)
                        } else { item }
                    }
                };
                fields.insert(name.clone(), item);
            }
            m.state = m.state.update(value, |o| o.ivars = fields)?;
            if obj.frozen { m.state.frozen.insert(value.local()?); }
        }
        Ok(nodes[0].clone())
    }
}

pub(crate) fn pack(m: &mut Machine, array: Value, parameter: ExprId, state: State,
    root: Value) -> R<(Value, crate::runtime_hashes::Action)>
{
    let (layout, items) = Layout::capture(&m.expressions.borrow(), m.state.next_id, &state, root)
        .ok_or("map needs a closed object graph with represented fields")?;
    // Even identical constant rows need distinct addresses. Binding the
    // literal to the loop parameter prevents request-wide memoization.
    let body = m.expressions.borrow_mut().fresh(Expr::ArrayLiteral { items }, Types::ARRAY);
    let Value::Dynamic { id, .. } = body else { unreachable!() };
    m.expressions.borrow_mut().scopes.insert(id, parameter);
    let rows = m.expressions.borrow_mut().fresh(Expr::Iterate {
        array, parameter, body, guard: None, mode: Iteration::Map,
    }, Types::ARRAY);
    let (saved, action) = crate::predicate_values::snapshot(m, rows)?;
    let Value::Dynamic { id, .. } = saved else { unreachable!() };
    m.expressions.borrow_mut().object_rows.insert(id, Rc::new(layout));
    let (cache, state) = m.state.allocate("Array", "RowCache", Default::default(), vec![]);
    m.state = state;
    let value = Value::Record(KIND.into(), Rc::new(vec![saved, cache]));
    Ok((value, action))
}

fn same_row(m: &Machine, left: &Value, right: &Value) -> Value {
    m.expressions.borrow_mut().intern(Expr::SamePointer {
        left: left.clone(), right: right.clone(),
    }, Types::BOOL)
}

fn lookup(m: &mut Machine, layout: &Layout, rows: &Value, cache: &Value, index: Value,
    destination: usize) -> R<Option<Step>>
{
    let row = operation(m, PureOp::ArrayAt, vec![rows.clone(), index.clone()], Types::ARRAY.union(Types::NIL));
    let missing = operation(m, PureOp::IsNil, vec![row.clone()], Types::BOOL);
    match crate::branch_facts::known(m, &missing) {
        None => return Ok(Some(Step::Refine { value: missing, nil_test: false })),
        Some(true) => return returning(m, Value::Nil, destination),
        Some(false) => (),
    }
    for (key, object) in &m.state.object(cache)?.pairs {
        if key == &row { return returning(m, object.clone(), destination); }
        let test = same_row(m, key, &row);
        match crate::branch_facts::known(m, &test) {
            None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
            Some(true) => return returning(m, object.clone(), destination),
            Some(false) => (),
        }
    }
    let value = layout.restore(m, &row)?;
    m.state = m.state.update(cache, |o| o.pairs.push((row, value.clone())))?;
    returning(m, value, destination)
}

/// A retained element remains owned by the Array. Include it in the
/// protected caller state when analyzing an object accumulator.
pub(crate) fn fold_input(m: &mut Machine, receiver: &Value)
    -> Option<(Value, ExprId, Value, Vec<(Value, Value)>)>
{
    let Value::Record(kind, parts) = receiver else { return None };
    if kind.as_ref() != KIND { return None; }
    let [rows @ Value::Dynamic { id, .. }, cache] = parts.as_slice() else { return None };
    let layout = m.expressions.borrow().object_rows.get(id)?.clone();
    let (parameter, row) = formal(m, Types::ARRAY, None, false);
    let item = layout.restore(m, &row).ok()?;
    let observed = m.state.object(cache).ok()?.pairs.iter()
        .map(|(key, value)| (same_row(m, key, &row), value.clone())).collect();
    Some((rows.clone(), parameter, item, observed))
}

pub(crate) fn send(m: &mut Machine, receiver: &Value, name: &str, args: &[Value],
    block: &Value, implicit: bool, destination: usize) -> R<Step>
{
    let Value::Record(_, parts) = receiver else { unreachable!() };
    let [rows @ Value::Dynamic { id, .. }, cache] = parts.as_slice() else { unreachable!() };
    let layout = m.expressions.borrow().object_rows.get(id).cloned().ok_or("missing object row layout")?;
    verify(m, "Array", name, implicit)?;
    let result = match (name, args, block) {
        ("size" | "length" | "empty?", [], Value::Nil) => {
            let (op, types) = if name == "empty?" { (PureOp::Empty, Types::BOOL) } else { (PureOp::ByteSize, Types::INT) };
            returning(m, operation(m, op, vec![rows.clone()], types), destination)?
        }
        ("first" | "last", [], Value::Nil) => {
            let index = Value::int(if name == "first" { 0 } else { -1 });
            lookup(m, &layout, rows, cache, index, destination)?
        }
        ("[]" | "at" | "slice", [index], Value::Nil) if expr::types(index) == Some(Types::INT) =>
            lookup(m, &layout, rows, cache, index.clone(), destination)?,
        ("to_a" | "to_ary", [], Value::Nil) => returning(m, receiver.clone(), destination)?,
        ("equal?", [other], Value::Nil) => returning(m, Value::Bool(receiver == other), destination)?,
        ("map" | "collect", [], Value::Block { strict: false, .. } | Value::Symbol(_))
        | ("reduce" | "inject", [_], Value::Block { strict: false, .. }) => {
            for helper in ["each", "length", "[]"] { verify(m, "Array", helper, false)?; }
            if matches!(block, Value::Symbol(_)) { verify(m, "Symbol", "to_proc", false)?; }
            let observed = m.state.object(cache)?.pairs.clone();
            let mut visits = 0;
            let mut invoke = |m: &mut Machine, parameter, row, mut args: Vec<Value>| {
                let entry = m.state.clone();
                args.push(layout.restore(m, &row).ok()?);
                let protected = m.state.clone();
                let mut result = total_callback(m, &protected, block, &args, Some(parameter), &mut visits)?;
                m.state = entry.clone();
                // A previously exposed object can have new fields or be
                // compared to a captured alias. Analyze it under its actual
                // identity and select its result only for that row.
                for (key, object) in &observed {
                    *args.last_mut()? = object.clone();
                    let updated = total_callback(m, &entry, block, &args, Some(parameter), &mut visits)?;
                    m.state = entry.clone();
                    let test = same_row(m, key, &row);
                    result = m.expressions.borrow_mut().select(test, updated, result).ok()?;
                }
                matches!(expr::types(&result)?, Types::INT | Types::BOOL | Types::BYTES).then_some(result)
            };
            let result = if let [initial] = args {
                crate::array_symbol::verify_fold(m, name)?;
                fold_pipeline(m, rows.clone(), initial, Types::ARRAY, None,
                    |m, p, acc, row| invoke(m, p, row, vec![acc])).ok_or("unsupported object Array fold")?
            } else {
                let (parameter, row) = formal(m, Types::ARRAY, None, false);
                let body = invoke(m, parameter, row, vec![]).ok_or("unsupported object Array map")?;
                m.expressions.borrow_mut().fresh(Expr::Iterate {
                    array: rows.clone(), parameter, body, guard: None, mode: Iteration::Map,
                }, Types::ARRAY)
            };
            m.nested_analysis_visits += visits;
            ordered_fold(m, result, destination)?
        }
        _ => return Err(format!("unsupported object Array operation {name}").into()),
    };
    result.ok_or("missing object Array continuation".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn object_rows_cannot_clone_a_callers_child() {
        let arena = expr::Expressions::default();
        let (child, entry) = State::default().allocate("Child", "Instance", Default::default(), vec![]);
        let fields = [("@child".to_string(), child)].into_iter().collect();
        let (parent, exit) = entry.allocate("Parent", "Instance", fields, vec![]);
        assert!(Layout::capture(&arena, entry.next_id, &exit, parent.clone()).is_none());
        assert!(Layout::capture(&arena, 0, &exit, parent).is_some());
    }

    #[test]
    fn a_shared_leaf_uses_one_column() {
        let mut arena = expr::Expressions::default();
        let value = arena.fresh_copy(Value::text("text"));
        let fields = [("@a".into(), value.clone()), ("@b".into(), value.clone())].into_iter().collect();
        let (root, state) = State::default().allocate("Pair", "Instance", fields, vec![]);
        let (layout, items) = Layout::capture(&arena, 0, &state, root).unwrap();
        assert_eq!(items, vec![value]);
        let fields = &layout.0[0].fields;
        assert_eq!(fields[0].1, fields[1].1);
    }
}
