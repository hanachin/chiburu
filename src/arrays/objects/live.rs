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

pub(crate) fn shape(arena: &expr::Expressions, value: &Value) -> Option<Shape> {
    let Value::Dynamic { id, types } = value else { return None };
    if !types.contains(Types::INSTANCE) { return None; }
    arena.instance_refs.get(id).copied()
}

pub(crate) fn bind(arena: &mut expr::Expressions, value: &Value, shape: Shape) {
    let Value::Dynamic { id, .. } = value else { unreachable!() };
    arena.instance_refs.insert(*id, shape);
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
        for (_, field) in &mut object.fields {
            match field {
                Field::Column { index, ty, .. } => {
                    columns.push(Source::Column(*index, *ty));
                    *index = columns.len() - 1;
                }
                Field::Constant(value @ (Value::Bool(_) | Value::Integer(_))) => {
                    let ty = expr::types(value).unwrap();
                    columns.push(Source::Literal(value.clone()));
                    *field = Field::Column { index: columns.len() - 1, ty, encoding: None, bound: None };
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
            if rhs == Some(reference) {
                m.expressions.borrow_mut().fresh(Expr::SamePointer {
                    left: receiver, right: other.clone(),
                }, Types::BOOL)
            } else { Value::Bool(false) }
        }
        _ => return Err(format!("unsupported runtime instance operation {owner}#{name}").into()),
    };
    returning(m, result, destination)?.ok_or("missing instance continuation".into())
}

pub(crate) fn field(m: &mut Machine, receiver: Value, name: &str, write: Option<Value>)
    -> R<(Value, Option<Action>)>
{
    let (reference, layout) = resolve(m, &receiver)?;
    let object = &layout.objects[reference.member];
    let field = object.fields.iter().find(|(key, _)| key == name).map(|(_, value)| value);
    if let Some(value) = write {
        if object.frozen { return Err(Failure::Ruby(Value::error("FrozenError"))); }
        let Some(Field::Column { index, ty, .. }) = field else {
            return Err("instance write changes the object layout".into());
        };
        if m.pure_array_callback { return Err("instance write needs an ordered callback".into()); }
        if !expr::types(&value).is_some_and(|t| t.subset(*ty)) {
            return Err("instance write escapes the represented field domain".into());
        }
        crate::runtime_hashes::mark_escape(m, &value);
        return Ok((value.clone(), Some(Action::StoreField { row: receiver, index: *index, value })));
    }
    let item = match field {
        None => Value::Nil,
        Some(Field::Constant(value)) => value.clone(),
        Some(Field::Link(index)) => member(m, &receiver, *index)?,
        Some(Field::Column { index, ty, .. }) => {
            let item = m.expressions.borrow_mut().fresh(Expr::LoadField {
                row: receiver, index: *index,
            }, *ty);
            // Reassignment can change the encoding or the integer range.
            // Do not reuse the initial column's more precise facts here.
            if !m.pure_array_callback {
                let (value, action) = crate::predicate_values::snapshot(m, item)?;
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
