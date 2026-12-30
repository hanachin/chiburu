//! Instances retained across an ordered loop. The backing record belongs to
//! one request. Its address and the node number in a closed graph identify
//! a Ruby object, even when two rows have identical (or no) columns.
use super::*;
use crate::runtime_hashes::Action;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Shape {
    pub rows: ExprId,
    pub member: usize,
}

impl Shape {
    // Sequence elements and objects published through a dictionary
    // use the same field constraints. Retain the actual owner so a
    // wider write can interrupt the loop that allocated it.
    pub(crate) fn collector(self, arena: &expr::Expressions) -> Option<Value> {
        let id = self.rows;
        match arena.nodes.get(id.0 as usize)? {
            Expr::CollectionSlot { values: Some(Types::INSTANCE), .. } =>
                Some(Value::Dynamic { id, types: Types::ARRAY }),
            Expr::CollectionSlot { .. } => {
                let hash = Value::Dynamic { id, types: Types::HASH };
                arena.heap_regions(&hash).is_some_and(|r| r.is_dictionary()).then_some(hash)
            }
            _ => None,
        }
    }
}

pub(crate) fn shape(arena: &expr::Expressions, value: &Value) -> Option<Shape> {
    let Value::Dynamic { id, types } = value else { return None };
    if !types.contains(Types::INSTANCE) { return None; }
    arena.instance_refs.get(id).copied()
}

pub(crate) fn bind(arena: &mut expr::Expressions, value: &Value, shape: Shape) {
    let Value::Dynamic { id, .. } = value else { unreachable!() };
    arena.instance_refs.insert(*id, shape);
}

// Regexp rows share a field contract, but a lookup must
// still return the actual stored identity, including a possible miss.
pub(crate) fn pattern_row(m: &Machine, table: &Value, row: &Value) -> Vec<FieldKey> {
    let Value::Dynamic { id: rows, .. } = table else { unreachable!() };
    let mut arena = m.expressions.borrow_mut();
    let layout = arena.object_rows.entry(*rows).or_insert_with(|| {
        let fields = [("@source", Types::BYTES), ("@options", Types::INT)].into_iter()
            .map(|(name, ty)| (name.into(), Field::Column {
                key: FieldKey::ivar("Regexp", name), source: None, ty, encoding: None, bound: None,
            })).collect();
        Rc::new(Layout {
            objects: vec![Object { class: "Regexp".into(), frozen: false, fields }],
            producers: Default::default(), variants: Default::default(), array_fields: Default::default(),
            hash_fields: Default::default(), string_maps: Default::default(), collectors: Default::default(),
            symbol_fields: Default::default(), column: None,
        })
    });
    let keys = layout.objects[0].fields.iter().map(|(name, _)| FieldKey::ivar("Regexp", name)).collect();
    bind(&mut arena, row, Shape { rows: *rows, member: 0 });
    keys
}

pub(crate) fn root(m: &Machine, rows: &Value, value: &Value) {
    let Value::Dynamic { id, .. } = rows else { unreachable!() };
    let mut arena = m.expressions.borrow_mut();
    let reference = arena.instance_refs.get(id).copied().unwrap_or(Shape { rows: *id, member: 0 });
    bind(&mut arena, value, reference);
}

// Mapping a reference into a new Array preserves the original row and
// node, including when several positions refer to the very same object.
pub(crate) fn collection(m: &mut Machine, array: Value, reference: Shape) -> R<Value> {
    let Value::Dynamic { id, .. } = array else { unreachable!() };
    let mut arena = m.expressions.borrow_mut();
    let layout = arena.object_rows.get(&reference.rows).cloned().ok_or("missing collection layout")?;
    arena.object_rows.insert(id, layout);
    bind(&mut arena, &array, reference);
    let (cache, state) = m.state.allocate("Array", "RowCache", Default::default(), vec![array.clone()]);
    m.state = state;
    Ok(Value::Record(KIND.into(), Rc::new(vec![array, cache])))
}

enum Source {
    Column(usize, Types),
    Literal(Value),
}

// Projection-only maps may share columns. Once an element can be retained
// by a loop, give each independently writable field its own slot, preserving
// the initial aliases between the values in those slots.
fn promote(m: &mut Machine, rows: &Value, layout: &Layout, copy: bool) -> R<(Value, Option<Action>)> {
    let mut live = layout.clone();
    let mut columns = Vec::new();
    for object in &mut live.objects {
        for (name, field) in &mut object.fields {
            match field {
                Field::Column { source: Some(index), ty, .. } => {
                    columns.push(Source::Column(*index, *ty));
                    *index = columns.len() - 1;
                }
                Field::Constant(value @ (Value::Bool(_) | Value::Integer(_))) => {
                    let ty = expr::types(value).unwrap();
                    columns.push(Source::Literal(value.clone()));
                    *field = Field::Column {
                        key: FieldKey::Projection { class: object.class.as_str().into(), name: name.as_str().into() },
                        source: Some(columns.len() - 1), ty, encoding: None, bound: None,
                    };
                }
                _ => (),
            }
        }
    }
    if !copy && layout.column.is_none()
        && columns.iter().enumerate().all(|(i, cell)| matches!(cell, Source::Column(j, _) if *j == i))
    {
        return Ok((rows.clone(), None));
    }
    let (ty, encoding) = live.column.take().unwrap_or((Types::ARRAY, None));
    let (parameter, row) = formal(m, ty, encoding, false);
    let items = columns.into_iter().map(|cell| match cell {
        Source::Literal(value) => value,
        Source::Column(..) if layout.column.is_some() => row.clone(),
        Source::Column(index, ty) => operation(m, PureOp::ArrayAt, vec![row.clone(), Value::int(index as i64)], ty),
    }).collect();
    let packed = pack_rows(m, rows.clone(), parameter, items);
    let (saved, action) = crate::predicate_values::snapshot(m, packed)?;
    let Value::Dynamic { id, .. } = saved else { unreachable!() };
    m.expressions.borrow_mut().object_rows.insert(id, Rc::new(live));
    Ok((saved, Some(action)))
}

// An earlier indexed read may have exposed any node in the graph. Rebind
// every one of those identities, including children with a back edge.
// Keep the old storage intact for scalar reads made before the promotion.
fn rebind(m: &mut Machine, rows: &Value, layout: &Layout, backing: &Value,
    key: Value, previous: Value, actions: &mut Vec<Action>) -> R<()>
{
    let first = previous.local()?;
    let mut expected = State::default();
    expected.next_id = first;
    let item = layout.element(&mut m.expressions.borrow_mut(), rows, &key);
    layout.restore(&mut m.expressions.borrow_mut(), &mut expected, &item)?;
    let row = operation(m, PureOp::ArrayAt, vec![backing.clone(), key], Types::INSTANCE);
    root(m, backing, &row);
    for id in first..expected.next_id {
        let old = Value::Local(id);
        if m.stack.iter().any(|frame| frame.receiver == old) || m.state.aliases.contains_key(&old) {
            return Err("cannot change the representation of an active receiver".into());
        }
        let reference = member(m, &row, (id - first) as usize)?;
        let actual = m.state.object(&old)?.clone();
        let mut initial = expected.object(&old)?.clone();
        for (name, value) in &actual.ivars {
            if initial.ivars.get(name) != Some(value) {
                let (_, write) = field(m, reference.clone(), name, Some(m.resolve(value)))?;
                actions.extend(write);
                initial.ivars.insert(name.clone(), value.clone());
            }
        }
        if actual != initial || expected.frozen.contains(&id) != m.state.frozen.contains(&id) {
            return Err("indexed object changed layout before iteration".into());
        }
        m.state.aliases.insert(old, reference);
    }
    Ok(())
}

pub(super) fn ordered(m: &mut Machine, receiver: &Value, name: &str, block: &Value, destination: usize) -> R<Step> {
    let Value::Record(_, parts) = receiver else { unreachable!() };
    let [rows @ Value::Dynamic { id, .. }, cache] = parts.as_slice() else { unreachable!() };
    if !m.building_graph() || m.pure_array_callback {
        return Err("object iteration needs an ordered loop".into());
    }
    let mut init = vec![];
    let backing = if let Some(value) = m.state.object(cache)?.data.first() {
        value.clone()
    } else {
        let layout = m.expressions.borrow().object_rows.get(id).cloned().ok_or("missing object row layout")?;
        let observed = m.state.object(cache)?.pairs.clone();
        let (value, action) = promote(m, rows, &layout, !observed.is_empty())?;
        init.extend(action);
        for (key, previous) in observed {
            rebind(m, rows, &layout, &value, key, previous, &mut init)?;
        }
        m.state = m.state.update(cache, |o| { o.data.push(value.clone()); o.pairs.clear(); })?;
        value
    };
    let mut step = crate::host_each::ordered(m, backing, block, name, Types::INSTANCE,
        None, false, destination, Default::default())?;
    let Step::ArrayEach(plan) = &mut step else { return Err("missing ordered object loop".into()) };
    if name == "each" { plan.receiver = receiver.clone(); }
    plan.before.splice(..0, init);
    Ok(step)
}

pub(super) fn lookup(m: &mut Machine, rows: &Value, index: Value, destination: usize) -> R<Option<Step>> {
    let item = operation(m, PureOp::ArrayAt, vec![rows.clone(), index], Types::INSTANCE.union(Types::NIL));
    root(m, rows, &item);
    returning_with_action(m, item, destination, None)
}

fn resolve(m: &Machine, value: &Value) -> R<(Shape, Rc<Layout>)> {
    let arena = m.expressions.borrow();
    let shape = shape(&arena, value).ok_or("missing instance reference layout")?;
    Ok((shape, arena.object_rows.get(&shape.rows).cloned().ok_or("missing instance graph")?))
}

fn member(m: &Machine, row: &Value, member: usize) -> R<Value> {
    let mut arena = m.expressions.borrow_mut();
    let reference = shape(&arena, row).ok_or("missing member layout")?;
    if member == reference.member { return Ok(row.clone()); }
    let item = arena.fresh(Expr::InstanceView { row: row.clone(), member }, Types::INSTANCE);
    bind(&mut arena, &item, Shape { member, ..reference });
    Ok(item)
}

pub(crate) fn class(m: &Machine, value: &Value) -> R<String> {
    let (reference, layout) = resolve(m, value)?;
    Ok(layout.objects[reference.member].class.clone())
}

pub(crate) fn call(m: &mut Machine, receiver: Value, name: &str, args: Vec<Value>,
    block: Value, implicit: bool, keywords: Vec<(Value, Value)>, destination: usize) -> R<Step>
{
    let (reference, layout) = resolve(m, &receiver)?;
    let object = &layout.objects[reference.member];
    let owner = &object.class;
    if let Some((rid, saved, entry)) = m.world.lookup(owner, name, implicit, true, false, None)? {
        if m.world.snapshot["core_methods"][&entry].as_u64() != Some(rid) {
            let closure = m.saved_closure(&saved, rid, &receiver, true)?;
            return Ok(Step::Call(Call {
                rid, receiver, args, closure, block, entry: Some(entry), keywords, destination,
            }));
        }
    }
    if block != Value::Nil || !keywords.is_empty() {
        return Err("instance operation requires plain arguments".into());
    }
    verify(m, owner, name, implicit)?;
    let result = match (name, args.as_slice()) {
        ("source" | "options", []) if owner == "Regexp" => {
            let (mut value, action) = field(m, receiver, &format!("@{name}"), None)?;
            if name == "source" {
                verify(m, "String", "dup", false)?;
                if expr::types(&value) != Some(Types::BYTES) { return Err("missing Regexp source".into()); }
                value = m.expressions.borrow_mut().fresh_copy(value);
            }
            return crate::arrays::returning_with_action(m, value, destination, action)?
                .ok_or("missing Regexp reader continuation".into());
        }
        ("class", []) => Value::Class(owner.as_str().into()),
        ("frozen?", []) => Value::Bool(object.frozen),
        ("nil?" | "!", []) => Value::Bool(false),
        ("instance_of?" | "is_a?" | "kind_of?", [Value::Class(class)]) => {
            Value::Bool(if name == "instance_of?" {
                owner == class.as_ref()
            } else {
                m.world.ancestors(owner)?.iter().any(|x| x == class.as_ref())
            })
        }
        ("equal?" | "==" | "eql?", [other]) => {
            let rhs = shape(&m.expressions.borrow(), other);
            if rhs.is_none() && expr::types(other).is_some_and(|t| t.contains(Types::INSTANCE)) {
                return Err("unresolved instance identity".into());
            }
            // A child can be observed both through its producer and after
            // publication through its parent. Producer ids are not identities.
            let possible = rhs.is_some_and(|other| other == reference ||
                reference.member == 0 && other.member == 0 &&
                m.expressions.borrow().object_rows.get(&other.rows)
                    .is_some_and(|other| other.objects[0].class == *owner));
            if possible {
                m.expressions.borrow_mut().fresh(Expr::SamePointer {
                    left: receiver, right: other.clone(),
                }, Types::BOOL)
            } else { Value::Bool(false) }
        }
        _ => return Err(format!("unsupported runtime instance operation {owner}#{name}").into()),
    };
    returning(m, result, destination)?.ok_or("missing instance continuation".into())
}

// A primitive consuming its arguments immediately may load a field at
// the operation itself. A Ruby reader still needs the ordered snapshot.
pub(crate) fn borrowed_field(m: &mut Machine, receiver: &Value, name: &str) -> R<Value> {
    let (reference, layout) = resolve(m, receiver)?;
    let object = &layout.objects[reference.member];
    match object.fields.iter().find(|(key, _)| key == name).map(|(_, field)| field) {
        Some(Field::Constant(value)) => Ok(value.clone()),
        Some(Field::Column { ty, key, .. }) => Ok(m.array_facts.fields.borrow(
            &mut m.expressions.borrow_mut(), receiver, key, *ty)),
        _ => Err("primitive needs a represented instance field".into()),
    }
}

pub(crate) fn field(m: &mut Machine, receiver: Value, name: &str, write: Option<Value>)
    -> R<(Value, Option<Action>)>
{
    let (reference, layout) = resolve(m, &receiver)?;
    let object = &layout.objects[reference.member];
    let field = object.fields.iter().find(|(key, _)| key == name).map(|(_, value)| value);
    if let Some(value) = write {
        if object.frozen { return Err(Failure::Ruby(Value::error("FrozenError"))); }
        if let Some(Some(symbols)) = layout.symbol_fields.get(name) {
            if !matches!(&value, Value::Symbol(key) if symbols.contains(key)) && value != Value::Nil {
                return Err("instance write changes its Symbol domain".into());
            }
        }
        let Some(Field::Column { key, ty, .. }) = field else {
            if field.is_none() && !m.pure_array_callback {
                if let Some(domain) = expr::types(&value).filter(|ty| ty.subset(tree::hash_domain())) {
                    tree::Schema::include_write(m, &receiver, reference, &layout, name, domain, &value, None)?;
                }
            }
            return Err("instance write changes the object layout".into());
        };
        if m.pure_array_callback { return Err("instance write needs an ordered callback".into()); }
        let mut allocations = Vec::new();
        let mut value = value;
        let first = m.source_loop.as_ref().map(|s| s.first_local).or(m.iterator_local_start)
            .or_else(|| m.native_frame.as_ref().map(|f| f.first_local))
            .or_else(|| m.stack.last()?.frame.local().ok()).unwrap_or(m.state.next_id);
        if let Value::Local(id) = value {
            if crate::runtime_hashes::empty_collector(&m.state, id) && !m.state.frozen.contains(&id)
                && id >= first && (ty.contains(Types::HASH) || *ty == Types::NIL)
            {
                if *ty == Types::NIL {
                    tree::Schema::include_write(m, &receiver, reference, &layout, name, Types::HASH, &value, None)?;
                }
                let (event, hash) = crate::runtime_hashes::collection_slot(m, Types::HASH, Some(tree::field_hash_domain(&layout, name)));
                tree::annotate(m, &hash, reference, Types::HASH, name);
                m.state.runtime_hashes.insert(id, hash.clone());
                value = hash;
                allocations.push(crate::runtime_hashes::Allocation::Hash {
                    event, pairs: Vec::new(), types: Types::HASH, frozen: false,
                });
            } else if let Some(o) = m.state.heap.get(&id).filter(|o| o.kind == "Array" && o.class == "Array"
                // A materialized list can have an empty compile-time prefix
                // even though its runtime header already contains children.
                && !m.state.runtime_arrays.contains_key(&id)
                && (!o.data.is_empty() || layout.array_fields.get(name) == Some(&Types::OPTIONAL_BYTES))
                && o.ivars.is_empty() && o.site.is_empty() && o.default == Value::Nil
                && !m.state.frozen.contains(&id) && !m.state.escaped_arrays.contains(&id)
                && id >= first)
            {
                if o.data.iter().all(|v| expr::types(&m.resolve(v)).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES))) {
                    tree::Schema::include_write(m, &receiver, reference, &layout, name, Types::ARRAY, &value, Some(Types::OPTIONAL_BYTES))?;
                    if ty.contains(Types::ARRAY) && layout.array_fields.get(name) == Some(&Types::OPTIONAL_BYTES) {
                        value = tree::pack_strings(m, id, reference, name, &mut allocations)?;
                    }
                }
            }
        }
        // Replacing a child list can keep the existing header. An equal
        // class name alone does not guarantee a compatible child layout.
        let mut child_list = false;
        if ty.contains(Types::ARRAY) && layout.array_fields.get(name).is_none_or(|kind| *kind == Types::INSTANCE) {
            if let Some(array @ Value::Dynamic { id, .. }) = crate::runtime_hashes::shared_array(m, &value) {
                let arena = m.expressions.borrow();
                if let Some(source) = arena.instance_refs.get(&id).copied().filter(|_|
                    arena.heap_regions(&array).is_some_and(|r| r.whole.writes(Types::ARRAY) == Types::INSTANCE))
                {
                    tree::Schema::connect(m, reference, source)?;
                    child_list = true;
                    value = array;
                }
            }
        }
        if !child_list && allocations.is_empty() && expr::types(&value).is_some_and(|t| t.contains(Types::ARRAY.union(Types::HASH)))
            && reference.collector(&m.expressions.borrow()).is_some()
        {
            return Err("instance write changes the collector field layout".into());
        }
        let incoming = expr::types(&value);
        let changes_tag = incoming.is_some_and(|t| t.contains(Types::BYTES)) && {
            let arena = m.expressions.borrow();
            tree::encoding(&arena, &receiver, key).is_some_and(|mode| arena.encoding(&value) != Some(mode))
        };
        if let Some(domain) = incoming.filter(|t| (changes_tag || !t.subset(*ty)) && t.subset(tree::hash_domain())) {
            tree::Schema::include_write(m, &receiver, reference, &layout, name, domain, &value, None)?;
        }
        if !expr::types(&value).is_some_and(|t| t.subset(*ty) && tree::write_permitted(m, &receiver, &layout, name, t)) {
            return Err("instance write escapes the represented field domain".into());
        }
        if changes_tag { return Err("instance write changes the represented field encoding".into()); }
        tree::check_integer(m, reference, *ty, &value)?;
        crate::runtime_hashes::mark_escape(m, &value);
        m.array_facts.fields.store(&m.expressions.borrow(), &receiver, key, &value);
        return Ok((value.clone(), Some(Action::StoreField { row: receiver, field: key.clone(), value, allocations })));
    }
    let item = match field {
        None => Value::Nil,
        Some(Field::Constant(value)) => value.clone(),
        Some(Field::Link(index)) => member(m, &receiver, *index)?,
        Some(Field::Column { key, ty, .. }) => {
            let checked = *ty == Types::INT && m.expressions.borrow().tuple_layouts.contains_key(&reference.rows);
            let ty = tree::refine_field(m, &layout, &receiver, name, *ty);
            let ty = m.array_facts.fields.read(reference.rows, &receiver, key, ty);
            let source = m.array_facts.fields.array_source(&receiver, key);
            let modes = m.array_facts.fields.modes(&m.expressions.borrow(), &receiver, key);
            let item = m.expressions.borrow_mut().fresh(Expr::LoadField {
                row: receiver, field: key.clone(), modes,
            }, ty);
            // Reassignment can change the encoding or the integer range.
            // Do not reuse the initial column's more precise facts here.
            if !m.pure_array_callback {
                let (value, action) = crate::predicate_values::snapshot(m, item)?;
                tree::annotate(m, &value, reference, ty, name);
                if let Some(shape) = source.and_then(|id| m.expressions.borrow().instance_refs.get(&id).copied()) {
                    bind(&mut m.expressions.borrow_mut(), &value, shape);
                }
                let value = if checked {
                    m.expressions.borrow_mut().apply(PureOp::BoundedInteger {
                        low: crate::integer_limits::MINIMUM as i64, high: crate::integer_limits::MAXIMUM as i64,
                    }, vec![value], Types::INT)
                } else { value };
                return Ok((value, Some(action)));
            }
            item
        }
    };
    Ok((item, None))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reference_joins_keep_exactly_one_layout() {
        let mut arena = expr::Expressions::default();
        let test = arena.fresh(Expr::Field(b"test".to_vec()), Types::BOOL);
        let row = arena.fresh(Expr::Field(b"row".to_vec()), Types::INSTANCE);
        let parent = Shape { rows: ExprId(0), member: 0 };
        bind(&mut arena, &row, parent);
        let optional = arena.select(test.clone(), row.clone(), Value::Nil).unwrap();
        assert_eq!(shape(&arena, &optional), Some(parent));
        let child = arena.fresh(Expr::InstanceView { row: row.clone(), member: 1 }, Types::INSTANCE);
        bind(&mut arena, &child, Shape { member: 1, ..parent });
        assert!(arena.select(test.clone(), row.clone(), child).is_err());
        assert!(arena.select(test, row, Value::int(1)).is_err());
        arena.truncate(1);
        assert!(arena.instance_refs.is_empty());
    }
}
