//! Publish fresh fixed-width arrays under runtime keys. The array stays
//! a Ruby object. Only its column domains are shared between iterations.
use super::*;
use crate::{
    arrays::objects::{live, tree},
    heap_regions::{INDEX_LIMIT, Regions},
    source_while::{Input, Table},
};

pub(super) fn candidate(m: &Machine, id: u64) -> bool {
    m.state.heap.get(&id).is_some_and(|o| o.kind == "Array" && o.class == "Array"
        && o.ivars.is_empty() && o.site.is_empty() && (1..=INDEX_LIMIT).contains(&o.data.len()))
        && !m.state.frozen.contains(&id) && !m.state.escaped_arrays.contains(&id)
        && !m.state.runtime_arrays.contains_key(&id)
}

// Find the existing producer of a node, if the loop has not yet
// promoted that producer. The request replays all earlier reads too.
fn promote_source(m: &Machine, item: &Value, first: u64) -> Result<(), Failure> {
    if matches!(item, Value::Local(_)) && m.state.object(item).is_ok_and(|o| o.kind == "Instance") {
        if let Some((&parent, _)) = m.state.heap.iter().find(|(p, a)| **p < first
            && a.kind == "Array" && a.class == "Array" && a.data.contains(item)
            && !m.state.runtime_arrays.contains_key(*p))
        {
            let schema = tree::Schema::for_store(m, item, first)?;
            return Err(Failure::NeedTreePromotion(Value::Local(parent), Box::new(schema)));
        }
    }
    Ok(())
}

pub(super) fn index_source(m: &Machine, id: u64, value: &Value, first: u64) -> Result<(), Failure> {
    let item = m.resolve(value);
    promote_source(m, &item, first)?;
    if let Some(shape) = live::shape(&m.expressions.borrow(), &item).filter(|s| s.member == 0) {
        return Err(Failure::NeedLoopInputs(vec![Input::ObjectIndex { id, rows: shape.rows }]));
    }
    Ok(())
}

struct Row {
    items: Vec<Value>,
    columns: Vec<u16>,
    owner: Option<crate::ids::ExprId>,
}

pub(super) fn demand(m: &Machine, table: u64, row: u64, first: u64) -> Result<Input, Failure> {
    let Row { columns, owner, .. } = describe(m, row, first)?;
    Ok(Input::RowTable { root: Table::Local(table), columns: columns.into(), rows: owner })
}

fn describe(m: &Machine, id: u64, first: u64) -> Result<Row, Failure> {
    let mut items = Vec::new();
    let mut columns = Vec::new();
    let mut owner = None;
    for field in &m.state.heap[&id].data {
        let item = m.resolve(field);
        // The list which already contains a local instance must publish
        // that instance first. Never allocate a second copy for this row.
        promote_source(m, &item, first)?;
        let ty = type_with_symbol(&item).ok_or("Hash row needs a represented item")?;
        if ty.contains(Types::INSTANCE) {
            let shape = live::shape(&m.expressions.borrow(), &item).ok_or("Hash row lost its layout")?;
            if shape.member != 0 || owner.is_some_and(|o| o != shape.rows)
                || !ty.subset(Types::INSTANCE.union(Types::NIL))
            { return Err("Hash row needs one object layout".into()); }
            owner = Some(shape.rows);
        } else if !ty.subset(Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT).union(Types::SYMBOL)) {
            return Err("Hash row needs scalar or object columns".into());
        }
        columns.push(ty.0);
        items.push(item);
    }
    Ok(Row { items, columns, owner })
}

pub(super) fn publish(
    m: &mut Machine, hash: &Value, raw: &Value, allocations: &mut Vec<Allocation>,
) -> Result<Option<Value>, Failure> {
    let (Value::Local(id), Value::Dynamic { id: table, .. }, Some(stop)) =
        (raw, hash, &m.source_loop) else { return Ok(None) };
    let first = stop.first_local;
    if *id < first || !candidate(m, *id) { return Ok(None); }
    let (region, binding) = {
        let arena = m.expressions.borrow();
        let Some(region) = arena.heap_regions(hash).filter(|r|
            r.columns().is_some() || **r == Regions::dictionary()) else { return Ok(None) };
        (region.clone(), arena.instance_refs.get(table).copied())
    };
    let Row { items, columns, owner } = describe(m, *id, first)?;
    let Some(expected) = region.columns() else {
        return Err(Failure::NeedLoopInputs(vec![Input::RowTable {
            root: Table::Published(binding.map_or(*table, |s| s.rows)), columns: columns.into(), rows: owner,
        }]));
    };
    if columns.len() != expected.len() || columns.iter().zip(expected).any(|(&a, &b)| a & !b != 0) {
        return Err("Hash row changed its column layout".into());
    }
    if let Some(rows) = owner {
        // The same table may be populated by parent and child loops.
        // Preserve the actual object while checking both alias contracts.
        let target = binding.ok_or("Hash row needs a shared object layout")?;
        tree::Schema::connect(m, target, live::Shape { rows, member: 0 })?;
    }
    let child = region.tail();
    let (event, row) = collection_slot(m, Types::ARRAY, child.whole.values(Types::ARRAY));
    m.expressions.borrow_mut().set_heap_regions(&row, child);
    if let Some(shape) = binding { live::bind(&mut m.expressions.borrow_mut(), &row, shape); }
    for item in &items {
        mark_escape(m, item);
        heap_strings::store(m, Slot::Array, item);
    }
    m.state.runtime_arrays.insert(*id, row.clone());
    allocations.push(Allocation::Array { event, items, frozen: false });
    Ok(Some(row))
}
