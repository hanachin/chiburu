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
    indexed_row(m, table, row, "Regexp", [("@source", Types::BYTES), ("@options", Types::INT)])
}

// The owning table identifies a layout, not an individual instance.
pub(crate) fn indexed_row<'a>(m: &Machine, table: &Value, row: &Value, class: &str,
    columns: impl IntoIterator<Item = (&'a str, Types)>) -> Vec<FieldKey>
{
    let Value::Dynamic { id: rows, .. } = table else { unreachable!() };
    let mut arena = m.expressions.borrow_mut();
    let layout = arena.object_rows.entry(*rows).or_insert_with(|| {
        let fields = columns.into_iter().map(|(name, ty)| (name.into(), Field::Column {
            key: FieldKey::ivar(class, name), source: None, ty, encoding: None, bound: None,
        })).collect();
        Rc::new(Layout {
            objects: vec![Object { class: class.into(), frozen: false, fields }],
            producers: Default::default(), variants: Default::default(), array_fields: Default::default(),
            hash_fields: Default::default(), string_maps: Default::default(), collectors: Default::default(),
            symbol_fields: Default::default(), record_fields: Default::default(), column: None,
        })
    });
    let keys = layout.objects[0].fields.iter().map(|(name, _)| FieldKey::ivar(class, name)).collect();
    bind(&mut arena, row, Shape { rows: *rows, member: 0 });
    keys
}

pub(crate) fn root_shape(arena: &expr::Expressions, rows: &Value) -> Shape {
    let Value::Dynamic { id, .. } = rows else { unreachable!() };
    arena.instance_refs.get(id).copied().unwrap_or(Shape { rows: *id, member: 0 })
}

pub(crate) fn element_class(m: &Machine, rows: &Value) -> R<String> {
    let arena = m.expressions.borrow();
    let shape = root_shape(&arena, rows);
    let layout = arena.object_rows.get(&shape.rows).ok_or("missing array element layout")?;
    Ok(layout.objects[shape.member].class.clone())
}

pub(crate) fn root(m: &Machine, rows: &Value, value: &Value) {
    let mut arena = m.expressions.borrow_mut();
    let reference = root_shape(&arena, rows);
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
        ("==" | "eql?", [other]) if m.world.classes.get(owner).is_some_and(|c| c["struct_members"].is_array()) => {
            // The core Struct methods compare classes before reading
            // members. A primitive operand cannot be an instance of this
            // Struct. Verify the class sends even on the short path.
            let domain = match other {
                Value::Symbol(_) => Some(Types::SYMBOL),
                _ => expr::types(other),
            };
            let scalar = Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL).union(Types::SYMBOL);
            if let Some(types) = domain.filter(|t| t.0 != 0 && t.subset(scalar)) {
                verify(m, owner, "class", false)?;
                for (kind, _, class) in expr::CLASS_DOMAINS {
                    if types.contains(kind) { verify(m, class, "class", false)?; }
                }
                verify(m, "Class", "==", false)?;
                return crate::arrays::returning(m, Value::Bool(false), destination)?
                    .ok_or("missing Struct comparison continuation".into());
            }
            // Struct equality observes the members. Identity remains a
            // pointer comparison, including for two rows with equal data.
            if m.pure_array_callback { return Err("Struct comparison needs an ordered read".into()); }
            if expr::types(other) != Some(Types::INSTANCE) {
                return Err("Struct comparison needs a represented instance".into());
            }
            if class(m, other)? != *owner { Value::Bool(false) } else {
                let width = m.world.classes[owner]["struct_members"].as_array().unwrap().len();
                let mut equal = Value::Bool(true);
                for index in 0..width {
                    let slot = format!("$struct:{index}");
                    let left = borrowed_field(m, &receiver, &slot)?;
                    let right = borrowed_field(m, other, &slot)?;
                    let same = crate::collection_equality::known(m, &left, &right, name)?;
                    equal = m.expressions.borrow_mut().select(same, equal, Value::Bool(false))?;
                }
                let (result, action) = crate::predicate_values::snapshot(m, equal)?;
                return crate::arrays::returning_with_action(m, result, destination, Some(action))?
                    .ok_or("missing Struct comparison continuation".into());
            }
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
        _ => return crate::reflection::missing(m, receiver, owner, name, args, block, keywords, destination),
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
    // A projected Struct slot may hold a reference whose identity
    // cannot be represented. It is never an absent Ruby ivar.
    if name.starts_with("$struct:") && field.is_none() {
        return Err("Struct member needs shared reference storage".into());
    }
    if let Some(value) = write {
        if object.frozen { return Err(Failure::Ruby(Value::error("FrozenError"))); }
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
                m.iterator_hash_reads.set_bound(hash.clone(), Default::default());
                value = hash;
                allocations.push(crate::runtime_hashes::Allocation::Hash {
                    event, pairs: Vec::new(), types: Types::HASH, frozen: false,
                });
            } else if let Some(o) = m.state.heap.get(&id).filter(|o| o.kind == "Array" && o.class == "Array"
                // A materialized list can have an empty compile-time prefix
                // even though its runtime header already contains children.
                && !m.state.runtime_arrays.contains_key(&id)
                && o.ivars.is_empty() && o.site.is_empty() && o.default == Value::Nil
                && !m.state.frozen.contains(&id) && !m.state.escaped_arrays.contains(&id)
                && id >= first)
            {
                if ty.contains(Types::ARRAY)
                    && layout.array_fields.get(name).is_none_or(|kind| *kind == Types::INSTANCE)
                    && (o.data.is_empty() || reference.collector(&m.expressions.borrow()).is_some()
                        && o.data.iter().all(|item| {
                            let item = m.resolve(item);
                            matches!(item, Value::Local(_)) || expr::types(&item) == Some(Types::INSTANCE)
                        }))
                {
                    value = tree::pack_children(m, id, reference, name, &mut allocations, first)?;
                } else if (!o.data.is_empty() || layout.array_fields.get(name) == Some(&Types::OPTIONAL_BYTES))
                    && o.data.iter().all(|v| expr::types(&m.resolve(v)).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES)))
                {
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
            if let Some(array) = tree::shared_children(m, reference, &value)? {
                child_list = true;
                value = array;
            }
        }
        if !child_list && allocations.is_empty() && expr::types(&value).is_some_and(|t| t.contains(Types::ARRAY.union(Types::HASH)))
            && reference.collector(&m.expressions.borrow()).is_some()
        {
            return Err("instance write changes the collector field layout".into());
        }
        let incoming = tree::scalar(&value);
        let changes_tag = incoming.is_some_and(|t| t.contains(Types::BYTES)) && {
            let arena = m.expressions.borrow();
            tree::encoding(&arena, &receiver, key).is_some_and(|mode| arena.encoding(&value) != Some(mode))
        };
        let changes_symbols = tree::changes_symbols(m, &layout, name, &value);
        let permitted = incoming.is_some_and(|t| tree::write_permitted(m, &receiver, &layout, name, t, &value));
        if let Some(domain) = incoming.filter(|t| (changes_tag || changes_symbols || !permitted || !t.subset(*ty))
            && t.subset(tree::hash_domain()))
        {
            tree::Schema::include_write(m, &receiver, reference, &layout, name, domain, &value, None)?;
        }
        if changes_symbols || !permitted || !incoming.is_some_and(|t| t.subset(*ty)) {
            return Err(format!("instance write escapes the represented field domain for {}{name}: {incoming:?} into {ty:?}", object.class).into());
        }
        if changes_tag { return Err("instance write changes the represented field encoding".into()); }
        if name.starts_with("$struct:") && incoming == Some(Types::INT)
            && crate::instance_projection::integer_value(m, &value).is_none()
        {
            return Err("Struct slot needs a bounded Integer".into());
        }
        tree::check_record(m, &layout, name, &value)?;
        tree::check_integer(m, reference, *ty, &value)?;
        crate::runtime_hashes::mark_escape(m, &value);
        crate::array_contents::publish(&mut m.expressions.borrow_mut(), &value);
        m.array_facts.fields.store(&m.expressions.borrow(), &receiver, key, &value);
        return Ok((value.clone(), Some(Action::StoreField { row: receiver, field: key.clone(), value, allocations })));
    }
    let item = match field {
        None => Value::Nil,
        Some(Field::Constant(value)) => value.clone(),
        Some(Field::Link(index)) => member(m, &receiver, *index)?,
        Some(Field::Column { key, ty, .. }) => {
            let checked = *ty == Types::INT && (name.starts_with("$struct:")
                || m.expressions.borrow().tuple_layouts.contains_key(&reference.rows));
            let ty = tree::refine_field(m, &layout, &receiver, name, *ty);
            let ty = m.array_facts.fields.read(reference.rows, &receiver, key, ty);
            // This row can have a known tag even when other rows have
            // changed theirs. The reaching definition is killed by a
            // potentially aliased store and intersected at joins.
            if ty == Types::SYMBOL {
                if let Some(tag) = m.array_facts.fields.tag(&receiver, &object.class, name) {
                    return Ok((Value::Symbol(tag.into()), None));
                }
            }
            let source = m.array_facts.fields.array_source(&receiver, key);
            let modes = m.array_facts.fields.modes(&m.expressions.borrow(), &receiver, key);
            let item = m.expressions.borrow_mut().fresh(Expr::LoadField {
                row: receiver.clone(), field: key.clone(), modes,
            }, ty);
            // Reassignment can change the encoding or the integer range.
            // Do not reuse the initial column's more precise facts here.
            if ty.contains(Types::INSTANCE) && !ty.contains(Types::ARRAY) {
                if let Some(&owner) = layout.record_fields.get(name) {
                    let seed = crate::saved::records::Seed::find(m, owner)?.ok_or("lost Struct table")?;
                    let pool = m.expressions.borrow_mut().intern(
                        Expr::SavedHash(expr::HashPartition::Records(owner)), Types::HASH);
                    seed.bind(m, &pool, &item);
                }
            }
            if !m.pure_array_callback {
                let (value, action) = crate::predicate_values::snapshot(m, item)?;
                tree::annotate(m, &value, reference, ty, name);
                if let Some(id) = source {
                    crate::array_contents::record(&mut m.expressions.borrow_mut(), &value, id);
                    let shape = m.expressions.borrow().instance_refs.get(&id).copied();
                    if let Some(shape) = shape { bind(&mut m.expressions.borrow_mut(), &value, shape); }
                    // Keep the ordered read. Only transfer the empty
                    // length while both the header and the field survive.
                    if m.array_facts.length(&Value::Dynamic { id, types: Types::ARRAY }) == Some(0) {
                        m.array_facts.set_shape(&value, crate::array_facts::Shape::default());
                    }
                }
                if (source.is_none() && ty == Types::ARRAY)
                    || ty.contains(Types::SYMBOL) && ty.subset(Types::SYMBOL.union(Types::NIL))
                {
                    if let Value::Dynamic { id, .. } = &value {
                        m.array_facts.fields.remember_load(&receiver, key, *id, ty);
                    }
                }
                let value = if checked {
                    m.expressions.borrow_mut().apply(PureOp::BoundedInteger {
                        low: crate::integer_limits::MINIMUM as i64, high: crate::integer_limits::MAXIMUM as i64,
                    }, vec![value], Types::INT)
                } else { value };
                return Ok((value, Some(action)));
            }
            // A total callback reads the field directly. Its expression
            // has exactly the collection contract of an ordered snapshot.
            if ty.contains(Types::ARRAY) {
                tree::annotate(m, &item, reference, ty, name);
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
