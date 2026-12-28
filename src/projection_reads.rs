//! Source field dependencies of an isolated receiver and its Instance arguments.
use crate::{builtins::Failure, recursive_methods::Kind,
    state::{Instance, State}, value::Value};
use indexmap::IndexMap;
use std::{collections::{BTreeMap, BTreeSet, HashMap}, rc::Rc};

pub(crate) mod callees;
pub(crate) mod dependencies;
pub(crate) mod inputs;

pub(crate) type Path = Vec<String>;
pub(crate) type ArgumentReads = BTreeMap<usize, BTreeSet<Path>>;
const LIMIT: usize = 128;

#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct Contracts {
    reads: BTreeMap<u64, BTreeSet<Path>>,
    arguments: BTreeMap<u64, ArgumentReads>,
    writes: BTreeMap<u64, BTreeSet<Path>>,
}

impl Contracts {
    pub(crate) fn rekey(&mut self, ids: &BTreeMap<u64, u64>) {
        use crate::load_hints::links::rekey;
        rekey(&mut self.reads, ids);
        rekey(&mut self.arguments, ids);
        rekey(&mut self.writes, ids);
    }

    pub(crate) fn same_record(&self, other: &Self, record: u64) -> bool {
        self.reads.get(&record) == other.reads.get(&record)
            && self.arguments.get(&record) == other.arguments.get(&record)
            && self.writes.get(&record) == other.writes.get(&record)
    }

    pub(crate) fn paths(&self, record: u64) -> impl Iterator<Item = &Path> {
        self.reads.get(&record).into_iter().flatten()
    }

    pub(crate) fn arguments(&self, record: u64) -> Option<&ArgumentReads> {
        self.arguments.get(&record)
    }

    pub(crate) fn report(&self) -> serde_json::Value {
        let mut report = serde_json::json!({"reads": self.reads, "writes": self.writes});
        if !self.arguments.is_empty() {
            report["argument_reads"] = serde_json::json!(&self.arguments);
        }
        report
    }

    pub(crate) fn writable(&self, record: u64) -> impl Iterator<Item = &Path> {
        self.writes.get(&record).into_iter().flatten()
    }

    // Writes are also registered as accesses in Capture. The assignment
    // target travels back as a result. Its old value is needed only if the
    // isolated body actually reads it before assignment.
    pub(crate) fn observe_binding(&mut self, record: u64, capture: &Capture) -> bool {
        let mut changed = self.observe_writes(record, &capture.writes);
        for path in capture.reads.difference(&capture.writes) {
            changed |= self.reads.entry(record).or_default().insert(path.clone());
        }
        changed
    }

    pub(crate) fn observe_writes(&mut self, record: u64, writes: &BTreeSet<Path>) -> bool {
        let previous = self.writes.entry(record).or_default();
        let size = previous.len();
        previous.extend(writes.iter().cloned());
        previous.len() != size
    }

    pub(crate) fn learn(&mut self, demand: &Demand) -> Result<(), Failure> {
        if demand.path.is_empty() || demand.path.len() > LIMIT {
            return Err("source field path exceeds projection limit".into());
        }
        let paths = if let Some(index) = demand.argument {
            if demand.writable { return Err("cannot borrow a writable object argument".into()); }
            self.arguments.entry(demand.record).or_default().entry(index).or_default()
        } else {
            self.reads.entry(demand.record).or_default()
        };
        let learned_read = paths.insert(demand.path.clone());
        let learned_write = demand.writable
            && self.writes.entry(demand.record).or_default().insert(demand.path.clone());
        if !learned_read && !learned_write {
            return Err("missing formal field did not advance its source contract".into());
        }
        Ok(())
    }
}

/// An activation token distinguishes a formal object from a caller's local
/// object even when they share the same allocation ID.
#[derive(Clone, Debug)]
pub struct Demand {
    pub(crate) record: u64,
    pub(crate) function: usize,
    pub(crate) argument: Option<usize>,
    pub(crate) path: Path,
    pub(crate) writable: bool,
    pub(crate) domain: Option<crate::request_environment::Domain>,
    pub(crate) token: Rc<()>,
}

impl PartialEq for Demand {
    fn eq(&self, other: &Self) -> bool {
        self.record == other.record && self.function == other.function
            && self.argument == other.argument && self.path == other.path && self.writable == other.writable && self.domain == other.domain
            && Rc::ptr_eq(&self.token, &other.token)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Field {
    Scalar(Value),
    Instance(usize),
    Parameter(usize),
    HashParameter(usize, String),
    Cell(usize, crate::request_environment::Domain),
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum HashFields {
    Complete(Vec<(Value, Field)>),
    Selected,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Object {
    argument: Option<usize>,
    class: String,
    path: Path,
    frozen: bool,
    entries: Option<HashFields>,
    fields: BTreeMap<String, Option<Field>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Graph {
    // All roots use one index space, including aliases of self and cycles.
    argument_roots: Vec<(usize, usize)>,
    objects: Vec<Object>,
    pub(crate) parameters: Vec<Kind>,
}

#[derive(Clone, Debug)]
struct FormalObject {
    argument: Option<usize>,
    id: u64,
    object: Rc<Instance>,
    frozen: bool,
    path: Path,
    fields: BTreeSet<String>,
}

#[derive(Clone, Debug)]
pub(crate) struct Formal {
    record: u64,
    function: usize,
    token: Rc<()>,
    objects: Vec<FormalObject>,
}

impl PartialEq for Formal {
    fn eq(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.token, &other.token)
    }
}
impl Eq for Formal {}

impl Graph {
    /// Follow only selected paths. An observed missing field and an omitted
    /// field are distinct. Canonical graph indices retain cycles and aliases.
    pub(crate) fn capture<'a>(
        state: &State, receiver: &Value, paths: impl IntoIterator<Item = &'a Path>,
        describe: impl Fn(&Value) -> Option<(Kind, Value)>,
    ) -> Option<(Self, Vec<Value>)> {
        Self::capture_impl(state, receiver, paths, &[], None, false, false, describe)
    }

    pub(crate) fn argument_root(&self, index: usize) -> Option<usize> {
        self.argument_roots.iter().find_map(|&(i, root)| (index == i).then_some(root))
    }

    pub(crate) fn capture_inputs<'a>(
        state: &State, receiver: &Value, paths: impl IntoIterator<Item = &'a Path>,
        args: &[Value], reads: Option<&'a ArgumentReads>,
        lift_scalars: bool, describe: impl Fn(&Value) -> Option<(Kind, Value)>,
    ) -> Option<(Self, Vec<Value>)> {
        Self::capture_impl(state, receiver, paths, args, reads, lift_scalars, true, describe)
    }

    fn capture_impl<'a>(
        state: &State, receiver: &Value, paths: impl IntoIterator<Item = &'a Path>,
        args: &[Value], reads: Option<&'a ArgumentReads>, lift_scalars: bool,
        select_keys: bool, describe: impl Fn(&Value) -> Option<(Kind, Value)>,
    ) -> Option<(Self, Vec<Value>)> {
        let mut objects = Vec::new();
        let mut parameters = Vec::new();
        let mut arguments = Vec::new();
        let mut parameter = |kind: Kind, value: Value| {
            arguments.iter().zip(&parameters)
                .position(|(old, previous)| old == &value && previous == &kind)
                .unwrap_or_else(|| {
                    let index = arguments.len();
                    arguments.push(value);
                    parameters.push(kind);
                    index
                })
        };
        let mut indices = HashMap::new();
        register(state, receiver, None, &[], &mut objects, &mut indices)?;
        let mut argument_roots = Vec::new();
        for (position, value) in args.iter().enumerate() {
            if instance(state, value) {
                let index = register(state, value, Some(position), &[], &mut objects, &mut indices)?;
                argument_roots.push((position, index));
            }
        }
        let selected = argument_roots.iter().flat_map(|&(position, index)| {
            reads.and_then(|r| r.get(&position)).into_iter().flatten()
                .map(move |path| (index, &args[position], path))
        });
        let hash_input = |value| if select_keys {
            request_symbol_hash(state, value)
        } else { symbol_hash(state, value) };
        for (mut index, root, path) in paths.into_iter().map(|path| (0, receiver, path)).chain(selected) {
            let mut target = root.clone();
            for field in path {
                let object = state.object(&target).ok()?;
                // A method may receive several shapes. A key path is
                // applicable only to a Hash, and an ivar path to an object.
                let key = matches!(objects[index].entries, Some(HashFields::Selected));
                if key != field.starts_with(':') { break; }
                let input = if key {
                    // Do not mistake a key omitted by an outer projection for
                    // a miss. Inline so the outer reader learns it first.
                    if object.kind == SYMBOL_INPUT { Some(object.ivars.get(field)?) }
                    else { Some(field_value(object, field).unwrap_or(&Value::Nil)) }
                } else {
                    object.ivars.get(field)
                };
                let (represented, child) = match input {
                    Some(value @ Value::Local(id)) if hash_input(value) => {
                        let next = if let Some(index) = indices.get(id) {
                            *index
                        } else {
                            if objects.len() >= LIMIT { return None; }
                            let mut path = objects[index].path.clone();
                            path.push(field.clone());
                            let entries = if select_keys {
                                HashFields::Selected
                            } else {
                                let mut entries = Vec::new();
                                for (key, item) in &state.object(value).ok()?.pairs {
                                    let input = match item {
                                        Value::Dynamic { .. } => {
                                            let (kind, actual) = describe(item)?;
                                            Field::Parameter(parameter(kind, actual))
                                        }
                                        _ => Field::Scalar(item.clone()),
                                    };
                                    entries.push((key.clone(), input));
                                }
                                HashFields::Complete(entries)
                            };
                            let next = objects.len();
                            indices.insert(*id, next);
                            objects.push(Object {
                                argument: objects[index].argument, class: "Hash".into(), path,
                                frozen: state.frozen.contains(id), fields: BTreeMap::new(),
                                entries: Some(entries),
                            });
                            next
                        };
                        (Some(Field::Instance(next)), select_keys.then(|| (next, value.clone())))
                    }
                    Some(value @ Value::Local(_))
                        if state.object(value).is_ok_and(|child| child.kind == "Instance") =>
                    {
                        let mut path = objects[index].path.clone();
                        path.push(field.clone());
                        let next = register(state, value, objects[index].argument, &path, &mut objects, &mut indices)?;
                        (Some(Field::Instance(next)), Some((next, value.clone())))
                    }
                    Some(value @ Value::Saved(_)) if key => (Some(Field::Scalar(value.clone())), None),
                    Some(value @ (Value::Environment | Value::Nil | Value::Symbol(_) | Value::Class(_))) =>
                        (Some(Field::Scalar(value.clone())), None),
                    Some(value @ (Value::Bool(_) | Value::Integer(_))) if !lift_scalars =>
                        (Some(Field::Scalar(value.clone())), None),
                    None => (None, None),
                    Some(value) => {
                        let field = if let Some((pointer, domain)) = crate::request_environment::shared(value) {
                            Field::Cell(parameter(domain.kind(), pointer.clone()), domain)
                        } else {
                            let (kind, actual) = describe(value)?;
                            let class = value.local().ok().and_then(|id| state.heap.get(&id))
                                .filter(|obj| obj.kind == "Hash" && obj.class != "Hash")
                                .map(|obj| obj.class.clone())
                                .filter(|_| crate::expr::types(&actual) == Some(crate::expr::Types::HASH));
                            let index = parameter(kind, actual);
                            class.map_or(Field::Parameter(index), |class| Field::HashParameter(index, class))
                        };
                        (Some(field), None)
                    }
                };
                objects[index].fields.insert(field.clone(), represented);
                let Some((next, value)) = child else { break };
                index = next;
                target = value;
            }
        }
        Some((Self { objects, parameters, argument_roots }, arguments))
    }

    pub(crate) fn integer_cells(&self) -> impl Iterator<Item = usize> + '_ {
        self.objects.iter().flat_map(|object| object.fields.values()).filter_map(|field| match field {
            Some(Field::Cell(index, domain)) if domain.types == crate::expr::Types::INT
                && domain.exception_shapes() == 0 => Some(*index),
            _ => None,
        })
    }

    // A shared field is an input and an output. Its current value must fit
    // the callee's proof, and every permitted store must fit the caller's
    // cell, even if the callee raises. Keep the alias graph identical.
    pub(crate) fn accepts_cells(
        &self, actual: &Self, machine: &crate::machine::Machine, args: &[Value],
        permits: impl Fn(usize, crate::request_environment::Domain) -> bool,
    ) -> bool {
        use crate::{expr::Types, hash_read_facts::Key, request_environment::Domain};

        if self.argument_roots != actual.argument_roots || self.parameters != actual.parameters || self.objects.len() != actual.objects.len() {
            return false;
        }
        for (formal, object) in self.objects.iter().zip(&actual.objects) {
            if formal.entries != object.entries || formal.argument != object.argument || formal.class != object.class || formal.path != object.path || formal.frozen != object.frozen
                || formal.fields.len() != object.fields.len()
            {
                return false;
            }
            for ((name, field), (key, provided)) in formal.fields.iter().zip(&object.fields) {
                if name != key { return false; }
                if field == provided { continue; }
                let (Some(Field::Cell(i, expected)), Some(Field::Cell(j, domain))) = (field, provided)
                    else { return false };
                if i != j || domain.types != Types::INT || domain.exception_shapes() != 0
                    || expected.types != Types::INT || expected.exception_shapes() != 0
                {
                    return false;
                }
                if permits(*i, *domain) { continue; }
                if domain.union(*expected) != *domain { return false; }
                let Some(value) = machine.iterator_hash_reads.get(&args[*i], &Key::Binding, false)
                    else { return false };
                let Some(current) = Domain::for_field(machine, value, &Value::Bool(true)) else { return false };
                if expected.union(current) != *expected { return false; }
            }
        }
        true
    }

    pub(crate) fn fields(&self) -> impl Iterator<Item = &String> {
        self.objects[0].fields.keys()
    }

    pub(crate) fn borrows_collection(&self) -> bool {
        self.objects.iter().flat_map(|object| object.fields.values()).any(|field| {
            matches!(field, Some(Field::HashParameter(..)))
                || matches!(field, Some(Field::Parameter(index)) if self.parameters[*index].collection())
        })
    }

    pub(crate) fn bind(
        &self, state: &mut State, record: u64, function: usize, arguments: &[Value],
    ) -> (Value, Formal) {
        let refs = self.objects.iter().map(|object| {
            let kind = match object.entries {
                Some(HashFields::Complete(_)) => "Hash",
                Some(HashFields::Selected) => SYMBOL_INPUT,
                None => "Instance",
            };
            let (reference, next) = state.allocate(&object.class, kind, IndexMap::new(), vec![]);
            *state = next;
            reference
        }).collect::<Vec<_>>();
        let mut hashes = HashMap::new();
        for field in self.objects.iter().flat_map(|object| object.fields.values()).flatten() {
            if let Field::HashParameter(index, class) = field {
                hashes.entry((*index, class)).or_insert_with(|| {
                    let (reference, next) = state.allocate(class, "Hash", IndexMap::new(), vec![]);
                    *state = next;
                    state.runtime_hashes.insert(reference.local().expect("formal Hash"), arguments[*index].clone());
                    reference
                });
            }
        }
        let objects = self.objects.iter().zip(&refs).map(|(object, reference)| {
            let id = reference.local().expect("formal Instance");
            let entry = Rc::make_mut(state.heap.get_mut(&id).expect("formal allocation"));
            if let Some(HashFields::Complete(entries)) = &object.entries {
                // Canonicalize the read-only view. Symbol keys have the same
                // lookup semantics in indexed and small inline tables.
                entry.hash_indexed = true;
                entry.pairs.extend(entries.iter().map(|(key, input)| (key.clone(), match input {
                    Field::Scalar(value) => value.clone(),
                    Field::Parameter(slot) => arguments[*slot].clone(),
                    _ => unreachable!("symbol Hash field"),
                })));
            }
            entry.ivars.extend(object.fields.iter().filter_map(|(field, value)| {
                Some((field.clone(), match value.as_ref()? {
                    Field::Scalar(value) => value.clone(),
                    Field::Instance(index) => refs[*index].clone(),
                    Field::Parameter(index) => arguments[*index].clone(),
                    Field::HashParameter(index, class) => hashes[&(*index, class)].clone(),
                    Field::Cell(index, encoding) => crate::request_environment::cell(arguments[*index].clone(), *encoding),
                }))
            }));
            if object.frozen {
                state.frozen.insert(id);
            }
            FormalObject {
                argument: object.argument, id, object: state.heap[&id].clone(), frozen: object.frozen, path: object.path.clone(),
                fields: object.fields.keys().cloned().collect(),
            }
        }).collect();
        (refs[0].clone(), Formal { record, function, token: Rc::new(()), objects })
    }
}

pub(crate) fn instance(state: &State, value: &Value) -> bool {
    matches!(value, Value::Local(_)) && state.object(value).is_ok_and(|object| object.kind == "Instance")
}

// A partial view cannot be enumerated or sent to regular Hash intrinsics.
// Its synthetic :key slots are disjoint from @ivar paths and are guarded by
// Formal::check, including known misses (represented by an explicit nil).
pub(crate) const SYMBOL_INPUT: &str = "ProjectedSymbolHash";

// A colon names a Symbol lookup, distinct from any Ruby instance
// variable. Follow the same edge when restoring an aliased native result.
pub(crate) fn field_value<'a>(object: &'a Instance, field: &str) -> Option<&'a Value> {
    if object.kind == "Hash" {
        let name = field.strip_prefix(':')?;
        object.pairs.iter().find_map(|(key, v)|
            matches!(key, Value::Symbol(s) if s.as_ref() == name).then_some(v))
    } else {
        object.ivars.get(field)
    }
}

pub(crate) fn request_symbol_hash(state: &State, reference: &Value) -> bool {
    let Ok(object) = state.object(reference) else { return false };
    object.kind == SYMBOL_INPUT || object.kind == "Hash" && object.class == "Hash"
        && object.ivars.is_empty() && object.site.is_empty() && object.data.is_empty()
        && object.default == Value::Nil && object.hash_index.is_none()
        && !object.pairs.is_empty() && object.pairs.len() <= crate::hash_keys::INLINE_CAPACITY
        && object.pairs.iter().all(|(key, _)| matches!(key, Value::Symbol(_)))
}

// Complete projections must be able to represent every value in order.
pub(crate) fn symbol_hash(state: &State, reference: &Value) -> bool {
    request_symbol_hash(state, reference) && state.object(reference).is_ok_and(|object|
        object.kind == "Hash" && object.pairs.iter().all(|(_, value)|
            matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) |
                Value::Class(_) | Value::Saved(_) | Value::Dynamic { types: crate::expr::Types::BYTES, .. })))
}

fn register(
    state: &State, reference: &Value, argument: Option<usize>, path: &[String], objects: &mut Vec<Object>,
    indices: &mut HashMap<u64, usize>,
) -> Option<usize> {
    let id = reference.local().ok()?;
    if let Some(&index) = indices.get(&id) {
        return Some(index);
    }
    let object = state.object(reference).ok()?;
    if objects.len() == LIMIT || path.len() > LIMIT || object.kind != "Instance"
        || !object.data.is_empty() || !object.pairs.is_empty()
        || !object.site.is_empty() || object.default != Value::Nil
        || object.class.starts_with("Host::")
    {
        return None;
    }
    let index = objects.len();
    objects.push(Object {
        argument, class: object.class.clone(), path: path.to_vec(), frozen: state.frozen.contains(&id),
        fields: BTreeMap::new(), entries: None,
    });
    indices.insert(id, index);
    Some(index)
}

impl Formal {
    fn object(&self, reference: &Value) -> Option<&FormalObject> {
        let id = reference.local().ok()?;
        self.objects.iter().find(|object| object.id == id)
    }

    pub(crate) fn owns(&self, demand: &Demand) -> bool {
        Rc::ptr_eq(&self.token, &demand.token)
    }

    pub(crate) fn receiver(&self) -> Value {
        Value::Local(self.objects[0].id)
    }

    pub(crate) fn reference(&self, index: usize) -> Value {
        Value::Local(self.objects[index].id)
    }

    pub(crate) fn result(&self, value: &Value) -> Option<Value> {
        let object = self.object(value)?;
        Some(crate::native_results::projected_object(object.argument, &object.path))
    }

    pub(crate) fn is_root(&self, reference: &Value) -> bool {
        *reference == self.receiver()
    }

    pub(crate) fn contains(&self, reference: &Value) -> bool {
        self.object(reference).is_some()
    }

    pub(crate) fn check(&self, reference: &Value, field: &str, writable: bool) -> Result<(), Failure> {
        let Some(object) = self.object(reference) else { return Ok(()) };
        if object.fields.contains(field) && (!writable || object.object.ivars.get(field)
            .and_then(crate::request_environment::shared).is_some())
        {
            return Ok(());
        }
        Err(self.demand(object, field, writable, None))
    }

    pub(crate) fn widen(
        &self, reference: &Value, field: &str, domain: crate::request_environment::Domain,
    ) -> Failure {
        self.object(reference).map_or_else(|| "shared field value domain changed".into(),
            |object| self.demand(object, field, true, Some(domain)))
    }

    fn demand(
        &self, object: &FormalObject, field: &str, writable: bool,
        domain: Option<crate::request_environment::Domain>,
    ) -> Failure {
        if writable && object.argument.is_some() {
            return "native projection needs a writable object argument".into();
        }
        let mut path = object.path.clone();
        path.push(field.into());
        Failure::NeedProjection(Demand {
            record: self.record, function: self.function, argument: object.argument, path, writable, domain, token: self.token.clone(),
        })
    }

    pub(crate) fn verify(&self, state: &State, write: Option<&str>, assigned: bool) -> Result<(), Failure> {
        for (index, formal) in self.objects.iter().enumerate() {
            let reference = Value::Local(formal.id);
            let actual = state.object(&reference)?;
            if formal.object.kind == "Hash" && state.runtime_hashes.contains_key(&formal.id) {
                return Err("native body promotes a read-only projected Hash".into());
            }
            if state.frozen.contains(&formal.id) != formal.frozen {
                return Err("native binding changes a projected receiver input".into());
            }
            if let Some(write) = write.filter(|_| index == 0 && assigned) {
                let mut expected = (*formal.object).clone();
                expected.ivars.insert(write.into(), actual.ivars.get(write).ok_or("native binding did not write its result")?.clone());
                if actual != &expected {
                    return Err("native binding changes a projected receiver input".into());
                }
            } else if actual != formal.object.as_ref() {
                return Err("native binding changes a projected receiver input".into());
            }
        }
        Ok(())
    }
}

/// Capture field paths from actual source operations during inline analysis.
#[derive(Debug)]
pub(crate) struct Capture {
    pub(crate) saved: Option<dependencies::Dependencies>,
    input_slots: HashMap<u64, usize>,
    start: State,
    roots: HashMap<u64, Path>,
    pub(crate) reads: BTreeSet<Path>,
    pub(crate) writes: BTreeSet<Path>,
}

impl Capture {
    pub(crate) fn summary() -> Self {
        Self {
            saved: Some(Default::default()), input_slots: HashMap::new(), start: State::default(), roots: HashMap::new(),
            reads: BTreeSet::new(), writes: BTreeSet::new(),
        }
    }

    pub(crate) fn new(state: &State, receiver: &Value) -> Option<Self> {
        (state.object(receiver).ok()?.kind == "Instance").then(|| Self {
            saved: None, input_slots: HashMap::new(), start: state.clone(), roots: HashMap::from([(receiver.local().unwrap(), vec![])]),
            reads: BTreeSet::new(), writes: BTreeSet::new(),
        })
    }

    pub(crate) fn bind_inputs(&mut self, inputs: &[Value]) {
        for (index, value) in inputs.iter().enumerate() {
            if let Value::Local(id) = value { self.input_slots.insert(*id, index); }
        }
    }

    pub(crate) fn observe(&mut self, receiver: &Value, field: &str, value: &Value, write: bool) {
        if let Some(saved) = &mut self.saved {
            if matches!(receiver, Value::Saved(_) | Value::Class(_)) {
                saved.observe(receiver, field, write);
            } else if let Value::Local(id) = receiver {
                if let Some(&index) = self.input_slots.get(id) {
                    let child = value.local().ok().and_then(|id| self.input_slots.get(&id).copied());
                    saved.observe_input(index, field, child, write);
                }
            }
            return;
        }
        let Ok(id) = receiver.local() else { return };
        let Some(root) = self.roots.get(&id) else { return };
        let mut path = root.clone();
        path.push(field.into());
        if path.len() > LIMIT {
            return;
        }
        self.reads.insert(path.clone());
        if write {
            self.writes.insert(path);
        } else if let Value::Local(id) = value {
            if self.start.object(value).is_ok_and(|object| object.kind == "Instance") {
                self.roots.entry(*id).or_insert(path);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn projected_symbol_hash_preserves_order_and_aliases_and_rejects_mutation() {
        use crate::{expr::Types, ids::ExprId};
        let (map, state) = State::default().allocate("Hash", "Hash", IndexMap::new(), vec![]);
        let arg = Value::Dynamic { id: ExprId(5), types: Types::BYTES };
        let state = state.update(&map, |object| {
            object.hash_indexed = true;
            object.pairs = vec![
                (Value::Symbol("enabled".into()), Value::Bool(true)),
                (Value::Symbol("label".into()), arg.clone()),
            ];
        }).unwrap();
        let (receiver, state) = state.allocate("Reader", "Instance", IndexMap::from([
            ("@a".into(), map.clone()), ("@b".into(), map.clone()),
        ]), vec![]);
        let paths = [vec!["@a".to_string()], vec!["@b".to_string()]];
        let capture = |state| Graph::capture(state, &receiver, &paths, |v| Some((
            Kind::Bytes { types: Types::BYTES, encoding: crate::expr::Encoding::Utf8 }, v.clone(),
        ))).unwrap();
        let (graph, inputs) = capture(&state);
        assert_eq!(inputs, vec![arg]);
        let mut child = State::default();
        let (owner, proof) = graph.bind(&mut child, 1, 1, &[Value::text("inside")]);
        let fields = &child.object(&owner).unwrap().ivars;
        assert_eq!(fields["@a"], fields["@b"]);
        let bound = &fields["@a"];
        assert_eq!(child.object(bound).unwrap().pairs[1].1, Value::text("inside"));
        assert!(proof.verify(&child, None, false).is_ok());
        let edited = child.update(bound, |object| object.pairs[0].1 = Value::Bool(false)).unwrap();
        assert!(proof.verify(&edited, None, false).is_err());
        let reversed = state.update(&map, |object| object.pairs.reverse()).unwrap();
        assert_ne!(capture(&reversed).0, graph);
        let nested = state.update(&map, |object| object.pairs[0].1 = receiver.clone()).unwrap();
        assert!(!symbol_hash(&nested, &map));
    }

    #[test]
    fn selected_hash_inputs_share_aliases_and_require_lookups_even_on_misses() {
        let (map, state) = State::default().allocate("Hash", "Hash", IndexMap::new(), vec![]);
        let extra = Value::Dynamic { id: crate::ids::ExprId(11), types: crate::expr::Types::BYTES };
        let state = state.update(&map, |object| {
            object.pairs = vec![
                (Value::Symbol("visible".into()), Value::Bool(true)),
                (Value::Symbol("extra".into()), extra),
            ];
        }).unwrap();
        let (receiver, state) = state.allocate("Reader", "Instance", IndexMap::from([
            ("@a".into(), map.clone()), ("@b".into(), map.clone()),
        ]), vec![]);
        let paths = [
            vec!["@a".to_string()], vec!["@b".to_string()],
            vec!["@a".to_string(), ":visible".to_string()],
            vec!["@b".to_string(), ":missing".to_string()],
        ];
        // No description exists for the unrelated dynamic String.
        let capture = |state| Graph::capture_inputs(state, &receiver, &paths, &[], None, false, |_| None).unwrap();
        let (graph, inputs) = capture(&state);
        assert!(inputs.is_empty());
        let mut child = State::default();
        let (owner, proof) = graph.bind(&mut child, 5, 0, &[]);
        let fields = &child.object(&owner).unwrap().ivars;
        assert_eq!(fields["@a"], fields["@b"]);
        let view = &fields["@a"];
        proof.check(view, ":missing", false).unwrap();
        assert_eq!(child.object(view).unwrap().ivars[":missing"], Value::Nil);
        let Err(Failure::NeedProjection(demand)) = proof.check(view, ":extra", false) else { panic!() };
        assert_eq!(demand.path, ["@a", ":extra"]);
        let changed = state.update(&map, |object| object.pairs[1].1 = Value::Bool(false)).unwrap();
        assert_eq!(graph, capture(&changed).0);
        let changed = state.update(&map, |object| object.pairs[0].1 = Value::Bool(false)).unwrap();
        assert_ne!(graph, capture(&changed).0);
        let changed = state.update(&map, |object| {
            object.pairs.push((Value::Symbol("missing".into()), Value::int(10)));
        }).unwrap();
        assert_ne!(graph, capture(&changed).0);
    }

    #[test]
    fn borrowed_cells_check_both_the_incoming_value_and_the_allowed_writes() {
        use crate::{expr::{Expr, Types}, machine::Machine, request_environment::{self, Domain}, world::World};
        let world = World::new(serde_json::json!({"objects":[],"ireps":[],"classes":{},"methods":{}})).unwrap();
        let mut m = Machine::new(world).unwrap();
        let integer = |n| Domain::for_field(&m, &Value::int(n), &Value::Bool(true)).unwrap();
        let common = integer(1).union(integer(2));
        let caller = common.union(integer(3));
        let other = common.union(integer(4));
        let (root, state) = m.state.allocate("Counter", "Instance", IndexMap::new(), vec![]);
        let parameter = || m.expressions.borrow_mut().fresh(Expr::HeapParameter { values: Types::INT }, Types::HASH);
        let (pointer, possible_alias) = (parameter(), parameter());
        let capture = |domain| {
            let state = state.write(&root, "@n", request_environment::cell(pointer.clone(), domain)).unwrap();
            Graph::capture(&state, &root, &[vec!["@n".to_owned()]], |_| None).unwrap()
        };
        let (actual, args) = capture(caller);
        let (formal, _) = capture(common);
        let (writes_four, _) = capture(other);
        assert!(!formal.accepts_cells(&actual, &m, &args, |_, _| false));
        m.iterator_hash_reads.edit_cell(&m.expressions.borrow(), pointer.clone(), Value::int(1), true);
        assert!(formal.accepts_cells(&actual, &m, &args, |_, _| false));
        assert!(!writes_four.accepts_cells(&actual, &m, &args, |_, _| false));

        let after_one = m.iterator_hash_reads.clone();
        m.iterator_hash_reads.edit_cell(&m.expressions.borrow(), pointer.clone(), Value::int(3), true);
        assert!(!formal.accepts_cells(&actual, &m, &args, |_, _| false));

        // One branch still has 1, but the other stored 3. Neither the join
        // nor a write through another parameter can rely on the first store.
        m.iterator_hash_reads.intersect(&after_one);
        assert!(!formal.accepts_cells(&actual, &m, &args, |_, _| false));
        m.iterator_hash_reads = after_one;
        m.iterator_hash_reads.edit_cell(&m.expressions.borrow(), possible_alias, Value::int(3), true);
        assert!(!formal.accepts_cells(&actual, &m, &args, |_, _| false));
    }

    #[test]
    fn omitted_fields_are_not_missing_fields_and_activations_own_demands() {
        let (root, state) = State::default().allocate("Parent", "Instance", IndexMap::new(), vec![]);
        let (child, mut state) = state.allocate("Child", "Instance", IndexMap::new(), vec![]);
        for key in ["@child", "@alias"] {
            state = state.write(&root, key, child.clone()).unwrap();
        }
        state = state.write(&child, "@parent", root.clone()).unwrap();
        state = state.write(&child, "@present", Value::Nil).unwrap();
        let paths = [
            vec!["@alias".into(), "@missing".into()],
            vec!["@alias".into(), "@parent".into()],
            vec!["@child".into(), "@present".into()],
        ];
        let (graph, arguments) = Graph::capture(&state, &root, &paths, |_| None).unwrap();
        let mut formal_state = State::default();
        let (parent, formal) = graph.bind(&mut formal_state, 7, 2, &arguments);
        let fields = &formal_state.object(&parent).unwrap().ivars;
        assert_eq!(fields["@child"], fields["@alias"]);
        let child = &fields["@child"];
        let object = formal_state.object(child).unwrap();
        assert_eq!(object.ivars["@parent"], parent);
        assert_eq!(object.ivars["@present"], Value::Nil);
        assert!(!object.ivars.contains_key("@missing"));
        assert!(formal.check(child, "@missing", false).is_ok());
        let Err(Failure::NeedProjection(demand)) = formal.check(child, "@unseen", false) else {
            panic!("omitted field did not produce a demand");
        };
        assert_eq!(demand.path, ["@alias", "@unseen"]);
        let (_, other) = graph.bind(&mut State::default(), 7, 2, &arguments);
        assert!(formal.owns(&demand) && !other.owns(&demand));
        let mut contracts = Contracts::default();
        assert!(contracts.learn(&demand).is_ok());
        assert!(contracts.learn(&demand).is_err());
        let Err(Failure::NeedProjection(write)) = formal.check(child, "@unseen", true) else {
            panic!("unproved write did not produce a demand");
        };
        assert!(contracts.learn(&write).is_ok());
        assert_eq!(contracts.writable(7).next(), Some(&write.path));
    }

    #[test]
    fn argument_aliases_use_one_graph_and_keep_their_own_demand_roots() {
        let (root, state) = State::default().allocate("Owner", "Instance", IndexMap::new(), vec![]);
        let (child, state) = state.allocate("Item", "Instance", IndexMap::new(), vec![]);
        let state = state.write(&root, "@child", child.clone()).unwrap()
            .write(&child, "@owner", root.clone()).unwrap();
        let args = [child.clone(), root.clone(), child.clone()];
        let reads = BTreeMap::from([(2, BTreeSet::from([vec!["@owner".into()]]))]);
        let (graph, inputs) = Graph::capture_inputs(
            &state, &root, &[vec!["@child".into()]], &args, Some(&reads), false, |_| None,
        ).unwrap();
        assert_eq!(graph.argument_roots, [(0, 1), (1, 0), (2, 1)]);
        let mut isolated = State::default();
        let (parent, formal) = graph.bind(&mut isolated, 10, 1, &inputs);
        let item = formal.reference(1);
        assert_eq!(isolated.object(&parent).unwrap().ivars["@child"], item);
        assert_eq!(isolated.object(&item).unwrap().ivars["@owner"], parent);
        let Err(Failure::NeedProjection(demand)) = formal.check(&item, "@value", false) else {
            panic!("read did not reach the actual argument");
        };
        assert_eq!(demand.argument, Some(0));
        assert_eq!(demand.path, ["@value"]);
        assert!(matches!(formal.check(&item, "@value", true), Err(Failure::Refusal(_))));
        assert_eq!(formal.result(&item), Some(crate::native_results::projected_object(Some(0), &[])));
    }
}
