//! A private initialized Hash can have several keys for the same Struct.
//! Its two immutable indices select a saved identity. A RubyState-local
//! index materializes one mutable row on first use of that identity.
use super::{HashIndex, Key, Machine, Types, Value};
use crate::{
    arrays::objects::live, builtins::Failure,
    expr::{Expr, FieldKey, HashPartition, PureOp},
    runtime_hashes::{Allocation, collection_slot, type_with_symbol},
};
use serde_json::Value as Json;
use std::{collections::{BTreeMap, BTreeSet}, rc::Rc};

type Index = Rc<Vec<(Vec<u8>, Value)>>;

#[derive(Debug)]
struct Column {
    name: String,
    slot: usize,
    ty: Types,
    values: Index,
}

#[derive(Debug)]
pub(crate) struct Seed {
    keys: HashIndex,
    class: String,
    strings: Index,
    integers: Index,
    columns: Vec<Column>,
    width: usize,
}

// A recursive argument may have lost its numeric interval even though
// the caller supplied an Integer. Check before publishing the row, and
// only attach the int61 range to the successful continuation.
fn checked_integer(m: &Machine, mut value: Value) -> Result<Value, Failure> {
    if let Some((exact, _)) = crate::instance_projection::integer_value(m, &value) {
        return Ok(exact);
    }
    if !matches!(value, Value::Dynamic { types: Types::INT, .. }) {
        return Err("saved Struct slot needs a bounded Integer".into());
    }
    if let std::ops::ControlFlow::Break(step) =
        crate::decimal_integer::exact_values(m, std::slice::from_mut(&mut value))?
    {
        let crate::machine::Step::Refine { value, nil_test: false } = step else {
            return Err("saved Struct needs an ordered decimal conversion".into());
        };
        return Err(Failure::Refine(value));
    }
    let test = m.expressions.borrow_mut().apply(PureOp::Int61Fits, vec![value.clone()], Types::BOOL);
    match crate::branch_facts::known(m, &test) {
        Some(false) => return Err(Failure::Ruby(crate::integer_limits::range_error())),
        None => return Err(Failure::Refine(test)),
        Some(true) => {}
    }
    Ok(m.expressions.borrow_mut().apply(PureOp::BoundedInteger {
        low: crate::integer_limits::MINIMUM as i64, high: crate::integer_limits::MAXIMUM as i64,
    }, vec![value], Types::INT))
}

pub(super) fn reaches(value: &Json, ids: &BTreeSet<u64>) -> bool {
    match value {
        Json::Array(values) => values.iter().any(|v| reaches(v, ids)),
        Json::Object(fields) => fields.get("ref").and_then(Json::as_u64).is_some_and(|id| ids.contains(&id))
            || fields.values().any(|v| reaches(v, ids)),
        _ => false,
    }
}

fn lookup(m: &Machine, key: &Value, entries: &Index, ty: Types) -> Value {
    if entries.is_empty() { return Value::Nil; }
    m.expressions.borrow_mut().intern(Expr::FiniteStringLookup {
        key: key.clone(), entries: entries.clone(), encoding: None,
    }, ty)
}

impl Seed {
    pub(crate) fn find(m: &Machine, id: u64) -> Result<Option<Rc<Self>>, Failure> {
        let table = &m.world.objects[&id];
        if table["entries"][0][1]["ref"].is_null() { return Ok(None); }
        // The proof depends on absence of other incoming edges. Do not
        // carry it across a change to the initialization graph.
        crate::load_hints::inputs::opaque();
        if !m.world.dispatch_unchanged() { return Err("saved records need a stable initialization image".into()); }
        let mut cache = m.pure_summaries.borrow_mut();
        let Some(seed) = cache.saved_records.entry(id)
            .or_insert_with(|| Self::capture(m, id).map(Rc::new)) else { return Ok(None) };
        if !seed.keys.valid_keys(m) { return Err("saved record keys changed".into()); }
        Ok(Some(seed.clone()))
    }

    fn capture(m: &Machine, id: u64) -> Option<Self> {
        let world = &m.world;
        let table = &world.objects[&id];
        let keys = HashIndex::from_snapshot(world, table)?;
        let first = table["entries"][0][1]["ref"].as_u64()?;
        let class = world.objects.get(&first)?["class"].as_str()?.to_owned();
        let width = world.classes.get(&class)?["struct_members"].as_array()?.len();
        if !world.ancestor_chain(&class).ok()?.iter().any(|s| s == "Struct") { return None; }
        let mut strings = vec![];
        let mut integers = vec![];
        let mut owned = BTreeSet::new();
        let mut rows = BTreeMap::new();
        for (key, value) in &keys.entries {
            let Value::Saved(object) = value else { return None };
            let token = object.to_string();
            match key {
                Key::Ascii(bytes) => strings.push((bytes.clone(), Value::text(&token))),
                Key::Integer(n) => integers.push((n.to_string().into_bytes(), Value::text(&token))),
                _ => return None,
            }
            if !owned.insert(*object) { continue; }
            let record = world.objects.get(object)?;
            if record["kind"] != "Instance" || record["class"] != class || record["frozen"] != false
                || !record["singleton_class"].is_null() || !record["ivars"].as_object()?.is_empty()
            { return None; }
            let storage = record["struct_values"]["ref"].as_u64()?;
            if !owned.insert(storage) { return None; }
            let slots = world.objects.get(&storage)?;
            let fields = slots["elements"].as_array()?;
            if slots["kind"] != "Array" || fields.len() != width { return None; }
            rows.insert(token.into_bytes(), fields);
        }
        // Only entries of this Hash may name these records. In particular
        // another constant pointing to a row must not get its own copy.
        if reaches(&world.snapshot, &owned) || world.classes.values().any(|v| reaches(v, &owned))
            || world.records.values().any(|v| reaches(v, &owned))
            || world.objects.iter().any(|(&other, value)| {
                if other == id { return value.as_object().unwrap().iter().any(|(k,v)| k != "entries" && reaches(v,&owned)); }
                if owned.contains(&other) && value["kind"] == "Instance" { return false; }
                reaches(value, &owned)
            })
        { return None; }
        strings.sort_unstable_by(|a,b| a.0.cmp(&b.0));
        integers.sort_unstable_by(|a,b| a.0.cmp(&b.0));
        let mut columns = vec![];
        'slot: for slot in 0..width {
            let mut ty = Types(0);
            let mut values = vec![];
            for (token, fields) in &rows {
                let value = world.decode(&fields[slot]).ok()?;
                // A reference is not a constant. Keep the slot out of
                // the projection and refuse an actual access to it.
                let Some(t) = type_with_symbol(&value) else { continue 'slot };
                if t == Types::INT && crate::instance_projection::integer_value(m, &value).is_none() {
                    continue 'slot;
                }
                ty = ty.union(t);
                values.push((token.clone(), value));
            }
            columns.push(Column { name: format!("$struct:{slot}"), slot, ty, values: Rc::new(values) });
        }
        if columns.is_empty() { return None; }
        Some(Self { keys, class, width, columns, strings: Rc::new(strings), integers: Rc::new(integers) })
    }

    pub(crate) fn select(&self, m: &Machine, partition: HashPartition, key: &Value) -> Value {
        let entries = match partition {
            HashPartition::Strings(_) => &self.strings,
            HashPartition::Integers(_) => &self.integers,
            HashPartition::Whole(_) | HashPartition::Records(_) => unreachable!(),
        };
        lookup(m, key, entries, Types::OPTIONAL_BYTES)
    }

    pub(crate) fn bind(&self, m: &Machine, table: &Value, row: &Value) -> Vec<FieldKey> {
        live::indexed_row(m, table, row, &self.class, self.columns.iter().map(|c| (c.name.as_str(), c.ty)))
    }

    fn allocate(&self, m: &mut Machine, table: &Value, items: Vec<Value>, out: &mut Vec<Allocation>) -> Value {
        let (event, row) = collection_slot(m, Types::INSTANCE, None);
        let fields = self.bind(m, table, &row);
        out.push(Allocation::Instance { event, fields, items });
        row
    }

    pub(crate) fn initial(&self, m: &mut Machine, table: &Value, token: &Value, out: &mut Vec<Allocation>) -> Value {
        let items = self.columns.iter().map(|c| lookup(m, token, &c.values, c.ty)).collect();
        self.allocate(m, table, items, out)
    }

    pub(crate) fn store(&self, m: &mut Machine, table: &Value, value: &Value, out: &mut Vec<Allocation>)
        -> Result<Value, Failure>
    {
        if let Some(shape) = live::shape(&m.expressions.borrow(), value) {
            if matches!(table, Value::Dynamic { id, .. } if *id == shape.rows) && shape.member == 0
                && crate::expr::types(value) == Some(Types::INSTANCE) { return Ok(value.clone()); }
            return Err("incompatible saved record identity".into());
        }
        let id = value.local()?;
        let o = m.state.object(value)?;
        if o.kind != "Struct" || o.class != self.class || !o.ivars.is_empty() || !o.site.is_empty()
            || m.state.frozen.contains(&id)
        { return Err("saved Hash requires a plain Struct of the captured class".into()); }
        let values = crate::struct_values::elements(m, value)?;
        if values.len() != self.width { return Err("saved Struct changed width".into()); }
        let mut items = vec![];
        for c in &self.columns {
            let item = m.resolve(&values[c.slot]);
            let ty = type_with_symbol(&item).ok_or("saved Struct needs a scalar slot")?;
            if !ty.subset(c.ty) {
                return Err(format!("saved Struct slot {} changed its member domain from {:?} to {ty:?}", c.slot, c.ty).into());
            }
            let item = if ty.contains(Types::INT) {
                checked_integer(m, item)?
            } else { item };
            items.push(item);
        }
        let row = self.allocate(m, table, items, out);
        m.state = m.state.put_alias(value.clone(), row.clone())?;
        Ok(row)
    }
}
