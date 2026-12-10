//! Observational fingerprints for a source method's field dependencies.
use crate::{machine::{Activation, Machine}, value::Value};
use serde_json::{json, Value as Json};
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet, HashMap},
    hash::{Hash, Hasher},
    rc::Rc,
};

pub(crate) fn digest(value: impl Hash) -> u64 {
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    value.hash(&mut hash);
    hash.finish()
}

fn local<'a>(m: &'a Machine, value: &Value) -> Option<&'a crate::state::Instance> {
    m.state.object(value).ok()
}

fn layout(m: &Machine, value: &Value) -> u64 {
    if let Some(object) = local(m, value) {
        let mut keys = object.ivars.keys().collect::<Vec<_>>();
        keys.sort_unstable();
        return digest((&object.class, &object.kind, keys));
    }
    if let Value::Saved(id) = value {
        if let Some(object) = m.world.objects.get(id) {
            return digest(object["shape_id"].as_u64());
        }
    }
    digest(value.class())
}

fn present(m: &Machine, receiver: &Value, field: &str) -> Option<bool> {
    let slot = m.state.world_ivars.get(receiver)
        .and_then(|fields| fields.get(field))
        .or_else(|| local(m, receiver).and_then(|object| object.ivars.get(field)));
    if let Some(slot) = slot {
        return crate::instance_projection::slot_presence(slot).truth_known();
    }
    match receiver {
        Value::Local(_) => local(m, receiver).map(|_| false),
        Value::Saved(id) => m.world.objects.get(id).map(|object| object["ivars"].get(field).is_some()),
        Value::Class(name) => m.world.classes.get(name.as_ref()).map(|class| class["ivars"].get(field).is_some()),
        _ => None,
    }
}

pub(crate) fn value_type(m: &Machine, value: &Value) -> u64 {
    if let Ok(id) = value.local() {
        if let Some(object) = m.state.heap.get(&id) {
            return digest((
                &object.class, &object.kind,
                m.state.runtime_arrays.contains_key(&id), m.state.runtime_hashes.contains_key(&id),
            ));
        }
    }
    match value {
        Value::Dynamic { types, .. } => digest(types),
        Value::Saved(id) => digest(m.world.objects.get(id).and_then(|o| o["class"].as_str())),
        Value::Pointer { domain, .. } => digest((domain, m.types.get(value))),
        _ => digest(value.class()),
    }
}

pub(crate) struct Fingerprints {
    pub(crate) layouts: u64,
    pub(crate) presence: u64,
    pub(crate) types: u64,
    pub(crate) types_and_aliases: u64,
    pub(crate) exact: u64,
}

// Canonical IDs represent equality among the observed references. Dynamic
// expression equality is an analysis fact and can miss runtime aliasing.
#[derive(Default)]
pub(crate) struct Fields {
    layouts: BTreeSet<u64>,
    presence: BTreeSet<u64>,
    typed: BTreeSet<u64>,
    typed_aliases: BTreeSet<u64>,
    exact: BTreeSet<u64>,
    names: BTreeSet<String>,
    identities: HashMap<Value, usize>,
    count: usize,
}

impl Fields {
    fn alias(&mut self, value: &Value) -> Option<usize> {
        match value {
            Value::Local(_) | Value::Saved(_) | Value::Dynamic { .. } | Value::Pointer { .. } => {
                let next = self.identities.len();
                Some(*self.identities.entry(value.clone()).or_insert(next))
            }
            _ => None,
        }
    }

    pub(crate) fn read(&mut self, m: &Machine, receiver: &Value, field: &str, binding: &Value) {
        let value = m.resolve(crate::instance_projection::slot_value(binding));
        let site = m.stack.last().map(|frame| (frame.record.id, frame.pc));
        let outer = self.alias(receiver);
        let inner = self.alias(&value);
        let presence = digest((site, field, present(m, receiver, field)));
        let typed = digest((presence, value_type(m, receiver), value_type(m, &value)));
        let typed_aliases = digest((typed, outer, inner));
        let object = value.local().ok().and_then(|id| {
            let object = m.state.heap.get(&id)?;
            Some(digest((
                object.ivars.iter().collect::<Vec<_>>(), &object.data, &object.pairs, &object.default,
                m.state.runtime_arrays.get(&id), m.state.runtime_hashes.get(&id),
            )))
        });
        self.layouts.insert(digest((site, field, layout(m, receiver), layout(m, &value))));
        self.presence.insert(presence);
        self.typed.insert(typed);
        self.typed_aliases.insert(typed_aliases);
        self.exact.insert(digest((typed_aliases, receiver, &value, object)));
        self.names.insert(field.to_owned());
        self.count += 1;
    }

    pub(crate) fn keys(&self) -> Fingerprints {
        Fingerprints {
            layouts: digest(&self.layouts),
            presence: digest(&self.presence),
            types: digest(&self.typed),
            types_and_aliases: digest(&self.typed_aliases),
            exact: digest(&self.exact),
        }
    }
}

#[derive(Default)]
struct MethodRow {
    fields: Fields,
    guards: BTreeSet<((u64, usize), Option<bool>)>,
}

pub(crate) struct Method {
    rid: u64,
    rows: HashMap<*const (), (Rc<()>, MethodRow)>,
}

type ActiveMethod = Option<Rc<RefCell<Method>>>;

thread_local! {
    static METHOD: RefCell<ActiveMethod> = const { RefCell::new(None) };
}

pub(crate) struct Scope(ActiveMethod);

impl Drop for Scope {
    fn drop(&mut self) {
        METHOD.with_borrow_mut(|active| *active = self.0.take());
    }
}

impl Method {
    pub(crate) fn configured() -> ActiveMethod {
        let rid = std::env::var("CHIBURU_SHAPE_METHOD").ok()?.parse().ok()?;
        Some(Rc::new(RefCell::new(Self { rid, rows: HashMap::new() })))
    }

    pub(crate) fn scope(probe: &Rc<RefCell<Self>>) -> Scope {
        Scope(METHOD.with_borrow_mut(|active| active.replace(Rc::clone(probe))))
    }

    fn row(&mut self, stack: &[Activation]) -> Option<&mut MethodRow> {
        let frame = stack.iter().rev().find(|f| f.record.id == self.rid)?;
        self.rows.get_mut(&Rc::as_ptr(&frame.identity)).map(|(_, row)| row)
    }

    pub(crate) fn report(&self) -> Json {
        let observed: Vec<_> = self.rows.values().map(|(_, row)| row)
            .filter(|row| row.fields.count != 0).collect();
        let groups = |key: &dyn Fn(&MethodRow) -> u64| {
            observed.iter().map(|r| key(r)).collect::<BTreeSet<_>>().len()
        };
        let mut fields = BTreeMap::<&str, usize>::new();
        let mut guards = BTreeMap::<_, [usize; 3]>::new();
        let mut guards_by_shape = HashMap::<u64, BTreeSet<u64>>::new();
        for row in &observed {
            guards_by_shape.entry(row.fields.keys().types_and_aliases).or_default().insert(digest(&row.guards));
            for field in &row.fields.names {
                *fields.entry(field).or_default() += 1;
            }
            for (site, outcome) in &row.guards {
                guards.entry(site).or_default()[match outcome {
                    Some(false) => 0,
                    Some(true) => 1,
                    None => 2,
                }] += 1;
            }
        }
        json!({
            "irep": self.rid, "activations": self.rows.len(), "with_field_reads": observed.len(),
            "object_layouts": groups(&|r| r.fields.keys().layouts),
            "field_presence": groups(&|r| r.fields.keys().presence),
            "field_types": groups(&|r| r.fields.keys().types),
            "field_types_and_aliases": groups(&|r| r.fields.keys().types_and_aliases),
            "with_guards": groups(&|r| digest((r.fields.keys().types_and_aliases, &r.guards))),
            "exact_field_observations": groups(&|r| r.fields.keys().exact),
            "shapes_with_different_guards": guards_by_shape.values().filter(|modes| modes.len() > 1).count(),
            "fields": fields,
            "guards": guards.into_iter().map(|((irep, index), [no, yes, unknown])|
                json!({"irep":irep, "index":index, "false":no, "true":yes, "unknown":unknown})
            ).collect::<Vec<_>>(),
        })
    }
}

pub(crate) fn enter(frame: &Activation) {
    METHOD.with_borrow(|active| {
        if let Some(probe) = active {
            let mut probe = probe.borrow_mut();
            if frame.record.id == probe.rid {
                probe.rows.insert(
                    Rc::as_ptr(&frame.identity), (Rc::clone(&frame.identity), MethodRow::default()),
                );
            }
        }
    });
}

pub(crate) fn read(m: &Machine, receiver: &Value, field: &str, binding: &Value) {
    METHOD.with_borrow(|active| {
        if let Some(probe) = active {
            if let Some(row) = probe.borrow_mut().row(&m.stack) {
                row.fields.read(m, receiver, field, binding);
            }
        }
    });
}

pub(crate) fn guard(m: &Machine, site: (u64, usize), outcome: Option<bool>) {
    METHOD.with_borrow(|active| {
        if let Some(probe) = active {
            if let Some(row) = probe.borrow_mut().row(&m.stack) {
                row.guards.insert((site, outcome));
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_different_guards_for_the_same_field_types_and_aliases() {
        use crate::machine::Call;

        let world = crate::world::World::new(json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 2, "ilen": 1,
                "instructions": [{"pc": 0, "op": "RETURN", "args": [1]}]}]
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (receiver, state) = m.state.allocate("Response", "Instance",
            [("@status".into(), Value::int(200))].into_iter().collect(), vec![]);
        m.state = state;
        let method = Rc::new(RefCell::new(Method { rid: 1, rows: HashMap::new() }));
        let _scope = Method::scope(&method);
        for truth in [true, false] {
            m.enter(Call {
                rid: 1, receiver: receiver.clone(), args: vec![], closure: Value::Nil,
                block: Value::Nil, entry: None, keywords: vec![], destination: 0,
            }).unwrap();
            m.ivar_binding(&receiver, "@status").unwrap();
            guard(&m, (1, 0), Some(truth));
            m.stack.pop();
        }
        let report = method.borrow().report();
        assert_eq!(report["activations"], 2);
        assert_eq!(report["with_field_reads"], 2);
        assert_eq!(report["field_types_and_aliases"], 1);
        assert_eq!(report["with_guards"], 2);
        assert_eq!(report["shapes_with_different_guards"], 1);
    }

    #[test]
    fn layout_ignores_values_and_alias_shape_preserves_shared_references() {
        let world = crate::world::World::new(json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (a, state) = m.state.allocate("Ref", "Instance", Default::default(), vec![]);
        let (b, state) = state.allocate("Ref", "Instance", Default::default(), vec![]);
        let (first, state) = state.allocate("Pair", "Instance",
            [("@a".into(), a.clone()), ("@b".into(), a.clone()), ("@n".into(), Value::int(1))]
                .into_iter().collect(), vec![]);
        let (second, state) = state.allocate("Pair", "Instance",
            [("@a".into(), b.clone()), ("@b".into(), b.clone()), ("@n".into(), Value::int(2))]
                .into_iter().collect(), vec![]);
        let (third, state) = state.allocate("Pair", "Instance",
            [("@a".into(), a.clone()), ("@b".into(), b.clone()), ("@n".into(), Value::int(3))]
                .into_iter().collect(), vec![]);
        m.state = state;
        let read = |receiver: &Value| {
            let mut fields = Fields::default();
            for name in ["@a", "@b", "@n"] {
                fields.read(&m, receiver, name, &m.ivar_binding(receiver, name).unwrap());
            }
            fields.keys()
        };
        let first = read(&first);
        let second = read(&second);
        let third = read(&third);
        assert_eq!(first.layouts, third.layouts);
        assert_eq!(first.types, third.types);
        assert_eq!(first.types_and_aliases, second.types_and_aliases);
        assert_ne!(first.exact, second.exact);
        assert_ne!(first.types_and_aliases, third.types_and_aliases);
    }
}
