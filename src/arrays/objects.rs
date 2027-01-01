//! Runtime-length maps whose elements have a fixed private object graph.
//! Indexed reads rebuild the identities lazily. Ordered loops use reference
//! storage. All aliases of an Array share one cache across this transition.
pub(crate) mod field_versions;
pub(crate) mod live;
pub(crate) mod tree;
pub(super) mod positions;
use super::*;
use crate::expr::FieldKey;
use std::{collections::BTreeMap, rc::Rc};

pub(crate) const KIND: &str = "object_rows";
const INDEX_WRITE: &str = "each_index modifies a mapped object";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Layout {
    objects: Vec<Object>,
    producers: BTreeSet<(u64, usize)>,
    variants: tree::Variants,
    array_fields: BTreeMap<String, Types>,
    hash_fields: tree::HashFields,
    string_maps: BTreeSet<String>,
    collectors: tree::Collectors,
    symbol_fields: tree::SymbolFields,
    record_fields: BTreeMap<String, u64>,
    // A single, non-null column can stand in for the entire object graph
    // regardless of which positions Ruby later observes.
    column: Option<(Types, Option<Encoding>)>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Object {
    class: String,
    frozen: bool,
    fields: Vec<(String, Field)>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Field {
    Link(usize),
    Constant(Value),
    // The optional source identifies the value produced by a pure
    // projection. It is not an address on the object.
    Column { key: FieldKey, source: Option<usize>, ty: Types, encoding: Option<Encoding>, bound: Option<PureOp> },
}

impl Layout {
    pub(crate) fn projection(&self, member: usize, field: &FieldKey) -> Option<usize> {
        self.objects.get(member)?.fields.iter().find_map(|(_, f)| match f {
            Field::Column { key, source, .. } if key == field => *source,
            _ => None,
        })
    }

    fn same_contract(&self, other: &Self) -> bool {
        self.objects == other.objects && self.column == other.column && self.variants == other.variants
            && self.array_fields == other.array_fields && self.hash_fields == other.hash_fields
            && self.string_maps == other.string_maps && self.collectors == other.collectors && self.symbol_fields == other.symbol_fields
            && self.record_fields == other.record_fields
    }

    pub(super) fn scan_field(&self) -> Option<(&str, &str, Option<PureOp>)> {
        let [object] = self.objects.as_slice() else { return None };
        let [(name, Field::Column { bound, .. })] = object.fields.as_slice() else { return None };
        (!object.frozen && self.column.is_some()).then_some((&object.class, name, *bound))
    }

    pub(super) fn after_scan(&self, mode: Option<Encoding>, range: Option<PureOp>) -> Self {
        let mut next = self.clone();
        let Field::Column { encoding, bound, ty, .. } = &mut next.objects[0].fields[0].1 else { unreachable!() };
        *encoding = mode;
        *bound = range;
        next.column = Some((*ty, mode));
        next
    }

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
                        if ty == Types(0) || !ty.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)) {
                            return None;
                        }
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
                        Field::Column {
                            key: FieldKey::Projection { class: obj.class.as_str().into(), name: name.as_str().into() },
                            source: Some(index), ty, encoding: arena.encoding(value), bound,
                        }
                    }
                };
                fields.push((name.clone(), field));
            }
            nodes.push(Object { class: obj.class.clone(), frozen: state.frozen.contains(&id), fields });
        }
        Some((Self { objects: nodes, producers: Default::default(), column: None, variants: Default::default(), array_fields: Default::default(), hash_fields: Default::default(), string_maps: Default::default(), collectors: Default::default(), symbol_fields: Default::default(), record_fields: Default::default() }, cells))
    }

    fn element(&self, arena: &mut expr::Expressions, rows: &Value, index: &Value) -> Value {
        let (ty, encoding) = self.column.unwrap_or((Types::ARRAY, None));
        let item = arena.apply(PureOp::ArrayAt, vec![rows.clone(), index.clone()], ty);
        if let Some(enc) = encoding { arena.encoded(item, enc, ty) } else { item }
    }

    fn restore(&self, arena: &mut expr::Expressions, heap: &mut State, row: &Value) -> R<Value> {
        let mut nodes = vec![];
        for obj in &self.objects {
            let (value, state) = heap.allocate(&obj.class, "Instance", Default::default(), vec![]);
            *heap = state;
            nodes.push(value);
        }
        for (obj, value) in self.objects.iter().zip(&nodes) {
            let mut fields = indexmap::IndexMap::new();
            for (name, field) in &obj.fields {
                let item = match field {
                    Field::Link(id) => nodes[*id].clone(),
                    Field::Constant(constant) => constant.clone(),
                    Field::Column { source: None, .. } => return Err("live object needs its original identity".into()),
                    Field::Column { source: Some(index), ty, encoding, bound, .. } => {
                        let item = if self.column.is_some() {
                            row.clone()
                        } else {
                            arena.apply(PureOp::ArrayAt, vec![row.clone(), Value::int(*index as i64)], *ty)
                        };
                        if let Some(op) = bound {
                            arena.apply(*op, vec![item], *ty)
                        } else if self.column.is_some() {
                            // The loop parameter already carries the column's encoding.
                            item
                        } else if let Some(enc) = encoding {
                            arena.encoded(item, *enc, *ty)
                        } else { item }
                    }
                };
                fields.insert(name.clone(), item);
            }
            *heap = heap.update(value, |o| o.ivars = fields)?;
            if obj.frozen { heap.frozen.insert(value.local()?); }
        }
        Ok(nodes[0].clone())
    }
}

fn pack_rows(m: &Machine, array: Value, parameter: ExprId, items: Vec<Value>) -> Value {
    // Bind the row to the current iteration, including constant columns.
    let body = m.expressions.borrow_mut().fresh(Expr::ArrayLiteral { items }, Types::ARRAY);
    let Value::Dynamic { id, .. } = body else { unreachable!() };
    m.expressions.borrow_mut().scopes.insert(id, parameter);
    m.expressions.borrow_mut().fresh(Expr::Iterate {
        array, parameter, body, guard: None, mode: Iteration::Map,
    }, Types::ARRAY)
}

pub(crate) fn pack(m: &mut Machine, array: Value, parameter: ExprId, state: State,
    root: Value) -> R<(Value, crate::runtime_hashes::Action)>
{
    let (mut layout, items) = Layout::capture(&m.expressions.borrow(), m.state.next_id, &state, root)
        .ok_or("map needs a closed object graph with represented fields")?;
    // A column holds the values as of the map. Reuse the input version
    // for an identity projection, otherwise compute the column once.
    let input = m.expressions.borrow().element(&array);
    let rows = if items.is_empty() && input.is_some_and(|(ty, _)| !ty.contains(Types::NIL))
        && crate::array_edits::private_scalar(m, &array)
    {
        // With no dynamic fields only the positions matter. A nullable
        // input cannot serve as the presence test for an object row.
        layout.column = input;
        array
    } else if items.len() == 1 && items[0].nil_known() == Some(false) {
        // A nullable field needs a row of its own: a missing element and
        // a present element whose only field is nil are different.
        let item = &items[0];
        layout.column = Some((expr::types(item).ok_or("invalid object column")?,
            m.expressions.borrow().encoding(item)));
        if matches!(item, Value::Dynamic { id, .. } if *id == parameter)
            && crate::array_edits::private_scalar(m, &array)
        {
            array
        } else {
            m.expressions.borrow_mut().fresh(Expr::Iterate {
                array, parameter, body: item.clone(), guard: None, mode: Iteration::Map,
            }, Types::ARRAY)
        }
    } else {
        pack_rows(m, array, parameter, items)
    };
    // Preserve the input version for a total projection so a consuming
    // scan can compute the column in its own loop.
    let (saved, action) = if let Some((array, parameter, body)) = scan::projection(m, &rows) {
        let (array, action) = crate::predicate_values::snapshot(m, array)?;
        let saved = m.expressions.borrow_mut().fresh(Expr::Iterate {
            array, parameter, body, guard: None, mode: Iteration::Map,
        }, Types::ARRAY);
        (saved, action)
    } else {
        crate::predicate_values::snapshot(m, rows)?
    };
    let Value::Dynamic { id, .. } = saved else { unreachable!() };
    m.expressions.borrow_mut().object_rows.insert(id, Rc::new(layout));
    let (cache, state) = m.state.allocate("Array", "RowCache", Default::default(), vec![]);
    m.state = state;
    let value = Value::Record(KIND.into(), Rc::new(vec![saved, cache]));
    Ok((value, action))
}

fn lookup(m: &mut Machine, layout: &Layout, rows: &Value, cache: &Value, index: Value,
    destination: usize) -> R<Option<Step>>
{
    let (ty, _) = layout.column.unwrap_or((Types::ARRAY, None));
    let row = operation(m, PureOp::ArrayAt, vec![rows.clone(), index.clone()], ty.union(Types::NIL));
    let missing = operation(m, PureOp::IsNil, vec![row.clone()], Types::BOOL);
    match crate::branch_facts::known(m, &missing).or_else(|| positions::out_of_bounds(m, rows, &index)) {
        None => return Ok(Some(Step::Refine { value: missing, nil_test: false })),
        Some(true) => return returning(m, Value::Nil, destination),
        Some(false) => (),
    }
    for (key, object) in &m.state.object(cache)?.pairs {
        let test = positions::same(m, rows, key, &index);
        match crate::branch_facts::known(m, &test) {
            None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
            Some(true) => return returning(m, object.clone(), destination),
            Some(false) => (),
        }
    }
    let item = layout.element(&mut m.expressions.borrow_mut(), rows, &index);
    let value = layout.restore(&mut m.expressions.borrow_mut(), &mut m.state, &item)?;
    m.state = m.state.update(cache, |o| o.pairs.push((index, value.clone())))?;
    returning(m, value, destination)
}

// An each_index callback can observe the same row through different
// aliases. Forget only the identities introduced by this iteration, and
// only after checking every field and link against the original graph.
// Earlier aliases stay in the normal caller-state comparison.
pub(super) fn discard_index_reads(arena: &mut expr::Expressions, receiver: &Value,
    entry: &State, exit: &mut State) -> R<()>
{
    let Value::Record(_, parts) = receiver else { unreachable!() };
    let [rows @ Value::Dynamic { id, .. }, cache] = parts.as_slice() else { unreachable!() };
    let layout = arena.object_rows.get(id).cloned().ok_or("missing object row layout")?;
    let original = entry.object(cache)?;
    let current = exit.object(cache)?;
    if !current.pairs.starts_with(&original.pairs) { return Err("index cache changed".into()); }
    for (key, value) in &current.pairs[original.pairs.len()..] {
        let first = value.local()?;
        if first < entry.next_id { return Err("index exposes an existing object".into()); }
        let mut expected = State::default();
        expected.next_id = first;
        let item = layout.element(arena, rows, key);
        layout.restore(arena, &mut expected, &item)?;
        for id in first..expected.next_id {
            if expected.heap.get(&id) != exit.heap.get(&id)
                || expected.frozen.contains(&id) != exit.frozen.contains(&id)
            { return Err(INDEX_WRITE.into()); }
        }
    }
    exit.heap.insert(cache.local()?, entry.object_ref(cache)?.clone());
    Ok(())
}

fn each_index(m: &mut Machine, receiver: &Value, rows: &Value, block: &Value,
    destination: usize) -> R<Option<Step>>
{
    for (owner, name) in [("Array", "block_given?"), ("Array", "length"), ("Integer", "<"), ("Integer", "+")] {
        verify(m, owner, name, true)?;
    }
    let slot = CaptureSlot::single_write(m, block)?.ok_or("each_index requires a scalar capture")?;
    let initial = slot.read(&m.state)?;
    let (ty, encoding) = m.expressions.borrow().element(rows).ok_or("unknown object row type")?;
    let (result, _) = fold_with(m, rows.clone(), &initial, ty, encoding, true, |m, p, carried, _, _| {
        slot.write(&mut m.state, carried)?;
        let index = positions::cursor(m, p, rows);
        let summary = summarize(m, block, vec![index], p, None,
            CallbackMode::Indexed(slot, receiver.clone()));
        slot.write(&mut m.state, initial.clone())?;
        summary
    })?;
    let (saved, action) = crate::predicate_values::snapshot(m, result)?;
    slot.write(&mut m.state, saved)?;
    returning_with_action(m, receiver.clone(), destination, Some(action))
}

// A read need not create an override in every later iteration. Compare
// the two pure updates under the substitution item = array[index]. Identity
// observations and changed fields can still produce different expressions.
fn projected(arena: &expr::Expressions, base: &Value, actual: &Value,
    item: &Value, at: &Value, budget: &mut usize) -> bool
{
    if base == actual || base == item && actual == at { return true; }
    if *budget == 0 { return false; }
    *budget -= 1;
    let (Value::Dynamic { id: a, types: left }, Value::Dynamic { id: b, types: right }) =
        (base, actual) else { return false };
    if left != right { return false; }
    match (&arena.nodes[a.0 as usize], &arena.nodes[b.0 as usize]) {
        (Expr::Apply { op: x, args: xs }, Expr::Apply { op: y, args: ys }) if x == y =>
            xs.len() == ys.len() && xs.iter().zip(ys).all(|(x, y)| projected(arena, x, y, item, at, budget)),
        _ => false,
    }
}

/// A retained element remains owned by the Array. Include it in the
/// protected caller state when analyzing an object accumulator.
pub(crate) fn fold_input(m: &mut Machine, receiver: &Value)
    -> Option<(Value, ExprId, Value, Vec<(Value, Value)>)>
{
    let Value::Record(kind, parts) = receiver else { return None };
    if kind.as_ref() != KIND { return None; }
    let [rows @ Value::Dynamic { id, .. }, cache] = parts.as_slice() else { return None };
    if !m.state.object(cache).ok()?.data.is_empty() { return None; }
    let layout = m.expressions.borrow().object_rows.get(id)?.clone();
    let (ty, encoding) = layout.column.unwrap_or((Types::ARRAY, None));
    let (parameter, row) = formal(m, ty, encoding, false);
    let item = layout.restore(&mut m.expressions.borrow_mut(), &mut m.state, &row).ok()?;
    let observed = m.state.object(cache).ok()?.pairs.iter()
        .map(|(key, value)| (positions::matches(m, rows, parameter, key), value.clone())).collect();
    Some((rows.clone(), parameter, item, observed))
}

pub(crate) fn send(m: &mut Machine, receiver: &Value, name: &str, args: &[Value],
    block: &Value, implicit: bool, destination: usize) -> R<Step>
{
    let Value::Record(_, parts) = receiver else { unreachable!() };
    let [rows @ Value::Dynamic { id, .. }, cache] = parts.as_slice() else { unreachable!() };
    let layout = m.expressions.borrow().object_rows.get(id).cloned().ok_or("missing object row layout")?;
    verify(m, "Array", name, implicit)?;
    let storage = m.state.object(cache)?.data.first().cloned();
    if name == "each" && args.is_empty() && matches!(block, Value::Block { strict: false, .. }) {
        return live::ordered(m, receiver, name, block, destination);
    }
    let live = storage.is_some();
    let rows = storage.as_ref().unwrap_or(rows);
    let (ty, encoding) = if live { (Types::INSTANCE, None) } else { layout.column.unwrap_or((Types::ARRAY, None)) };
    let result = match (name, args, block) {
        ("size" | "length" | "empty?", [], Value::Nil) => {
            let (op, types) = if name == "empty?" { (PureOp::Empty, Types::BOOL) } else { (PureOp::ByteSize, Types::INT) };
            returning(m, operation(m, op, vec![rows.clone()], types), destination)?
        }
        ("first" | "last", [], Value::Nil) => {
            let index = Value::int(if name == "first" { 0 } else { -1 });
            if live { live::lookup(m, rows, index, destination)? }
            else { lookup(m, &layout, rows, cache, index, destination)? }
        }
        ("[]" | "at" | "slice", [index], Value::Nil) if expr::types(index) == Some(Types::INT) =>
            if live { live::lookup(m, rows, index.clone(), destination)? }
            else { lookup(m, &layout, rows, cache, index.clone(), destination)? },
        ("each_index", [], Value::Block { strict: false, .. }) if !live && !m.pure_array_callback => {
            if layout.scan_field().is_none() || !m.state.object(cache)?.pairs.is_empty() {
                each_index(m, receiver, rows, block, destination)?
            } else if CaptureSlot::single_write(m, block)?.is_none() {
                scan::each_index(m, receiver, rows, Some(&layout), block, destination)?
            } else {
                // Preserve the read-only path for arbitrary subscripts.
                let mut probe = m.clone();
                match each_index(&mut probe, receiver, rows, block, destination) {
                    Ok(result) => { *m = probe; result }
                    Err(Failure::Refusal(reason)) if reason == INDEX_WRITE =>
                        scan::each_index(m, receiver, rows, Some(&layout), block, destination)?,
                    Err(error) => return Err(error),
                }
            }
        }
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
                if live {
                    live::root(m, rows, &row);
                    args.push(row.clone());
                } else {
                    args.push(layout.restore(&mut m.expressions.borrow_mut(), &mut m.state, &row).ok()?);
                }
                let protected = m.state.clone();
                let result = total_callback(m, &protected, block, &args, Some(parameter), &mut visits);
                m.state = entry.clone();
                let mut result = result?;
                // A previously exposed object can have new fields or be
                // compared to a captured alias. Analyze it under its actual
                // identity and select its result only for that row.
                let ordinary = result.clone();
                for (key, object) in &observed {
                    *args.last_mut()? = object.clone();
                    let updated = total_callback(m, &entry, block, &args, Some(parameter), &mut visits);
                    m.state = entry.clone();
                    let updated = updated?;
                    let original = layout.element(&mut m.expressions.borrow_mut(), rows, key);
                    if projected(&m.expressions.borrow(), &ordinary, &updated, &row, &original, &mut 64) {
                        continue;
                    }
                    let test = positions::matches(m, rows, parameter, key);
                    result = m.expressions.borrow_mut().select(test, updated, result).ok()?;
                }
                matches!(expr::types(&result)?, Types::INT | Types::BOOL | Types::BYTES).then_some(result)
            };
            let result = if let [initial] = args {
                crate::array_symbol::verify_fold(m, name)?;
                fold_pipeline(m, rows.clone(), initial, ty, encoding,
                    |m, p, acc, row| invoke(m, p, row, vec![acc])).ok_or("unsupported object Array fold")?
            } else {
                let (parameter, row) = formal(m, ty, encoding, false);
                let Some(body) = invoke(m, parameter, row, vec![]) else {
                    m.nested_analysis_visits += visits;
                    if matches!(block, Value::Block { .. }) {
                        return live::ordered(m, receiver, name, block, destination);
                    }
                    return Err("unsupported object Array map".into());
                };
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
        // The input expression is shared, but a subsequent assignment
        // to @a must not change the binding of @b.
        let a = FieldKey::Projection { class: "Pair".into(), name: "@a".into() };
        let b = FieldKey::Projection { class: "Pair".into(), name: "@b".into() };
        assert_eq!(layout.projection(0, &a), Some(0));
        assert_eq!(layout.projection(0, &b), Some(0));
        assert_eq!(layout.projection(1, &a), None);
        assert_ne!(layout.objects[0].fields[0].1, layout.objects[0].fields[1].1);
    }
}
