//! Source field dependencies of an isolated receiver and its Instance arguments.
use crate::{builtins::Failure, recursive_methods::Kind,
    state::{Instance, State}, value::Value};
use indexmap::IndexMap;
use std::{collections::{BTreeMap, BTreeSet, HashMap}, rc::Rc};

pub(crate) mod callees;
pub(crate) mod collectors;
pub(crate) mod dependencies;
pub(crate) mod inputs;
pub(crate) mod symbol_cells;

pub(crate) type Path = Vec<String>;
pub(crate) type ArgumentReads = BTreeMap<usize, BTreeSet<Path>>;
const LIMIT: usize = 128;

#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct Contracts {
    reads: BTreeMap<u64, BTreeSet<Path>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    dictionaries: BTreeMap<u64, BTreeSet<String>>,
    arguments: BTreeMap<u64, ArgumentReads>,
    writes: BTreeMap<u64, BTreeSet<Path>>,
}

impl Contracts {
    pub(crate) fn rekey(&mut self, ids: &BTreeMap<u64, u64>) {
        use crate::load_hints::links::rekey;
        rekey(&mut self.reads, ids);
        rekey(&mut self.dictionaries, ids);
        rekey(&mut self.arguments, ids);
        rekey(&mut self.writes, ids);
    }

    pub(crate) fn same_record(&self, other: &Self, record: u64) -> bool {
        self.reads.get(&record) == other.reads.get(&record)
            && self.dictionaries.get(&record) == other.dictionaries.get(&record)
            && self.arguments.get(&record) == other.arguments.get(&record)
            && self.writes.get(&record) == other.writes.get(&record)
    }

    pub(crate) fn dictionary(&self, record: u64, field: &str) -> bool {
        self.dictionaries.get(&record).is_some_and(|names| names.contains(field))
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
        // A simultaneously discovered tree layout can take priority over
        // the field miss. Preserve the whole group even on that retry.
        if demand.argument.is_none() && !demand.writable {
            paths.extend(demand.following.iter().cloned());
        }
        let learned_write = demand.writable
            && self.writes.entry(demand.record).or_default().insert(demand.path.clone());
        let dictionary = demand.dictionary && demand.argument.is_none() && demand.path.len() == 1
            && self.dictionaries.entry(demand.record).or_default().insert(demand.path[0].clone());
        if !learned_read && !learned_write && !dictionary {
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
    pub(crate) dictionary: bool,
    pub(crate) storage: Option<collectors::Request>,
    pub(crate) domain: Option<crate::request_environment::Domain>,
    pub(crate) token: Rc<()>,
    // A scheduling hint for the owning activation only. It is not
    // part of the field identity or the persistent input contract.
    pub(crate) following: Vec<Path>,
    // Resolve a directly chained reader on the caller's original object.
    // The projected callee does not yet have the missing field's class.
    pub(crate) reader: Option<(u64, usize)>,
    // The innermost queue groups stores once. Some(empty) means it
    // finished with one key. Rebasing must preserve that boundary too.
    pub(crate) siblings: Option<BTreeMap<String, crate::request_environment::Domain>>,
}

/// Collect a read group while the inlined reader still has its register
/// facts. A copied operand keeps its truth value, but no unbound field
/// has one. Never follow a call, a write, an unknown guard or a backedge.
pub(crate) fn following(frame: &crate::machine::Activation, pc: usize) -> Vec<String> {
    use crate::opcode::Opcode::*;
    let mut values: Vec<_> = frame.registers.iter().map(Some).collect();
    let mut fields = Vec::new();
    let mut i = pc;
    while let Some(op) = frame.record.instructions.get(i) {
        let Some(&dest) = op.args.first() else { break };
        let dest = dest as usize;
        match op.op {
            GetIvar => {
                let Some(value) = values.get_mut(dest) else { break };
                *value = None;
                if i != pc { fields.push(frame.record.symbols[op.args[1] as usize].clone()); }
            }
            Move => {
                let value = values.get(op.args[1] as usize).copied().flatten();
                let Some(slot) = values.get_mut(dest) else { break };
                *slot = value;
            }
            JumpIf | JumpNot | JumpNil => {
                let Some(&Some(value)) = values.get(dest) else { break };
                let condition = if op.op == JumpNil { value.nil_known() } else { value.truth_known() };
                let Some(test) = condition else { break };
                if test != (op.op == JumpNot) {
                    let Some(target) = frame.flow.targets[i].filter(|&target| target > i) else { break };
                    i = target;
                    continue;
                }
            }
            _ => break,
        }
        i += 1;
    }
    fields
}

impl PartialEq for Demand {
    fn eq(&self, other: &Self) -> bool {
        self.record == other.record && self.function == other.function
            && self.argument == other.argument && self.path == other.path && self.writable == other.writable && self.dictionary == other.dictionary && self.domain == other.domain
            && self.storage == other.storage && Rc::ptr_eq(&self.token, &other.token)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Field {
    Scalar(Value),
    Instance(usize),
    Parameter(usize),
    HashParameter(usize, String, Option<u64>),
    Cell(usize, crate::request_environment::Domain),
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Storage {
    Cursor { pointer: usize, subject: usize, fixed: bool },
    Exact(Rc<Instance>),
    Complete(Vec<(Value, Field)>),
    Selected,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Object {
    argument: Option<usize>,
    class: String,
    path: Path,
    frozen: bool,
    entries: Option<Storage>,
    fields: BTreeMap<String, Option<Field>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Graph {
    pub(crate) saved: Option<crate::recursive_methods::saved_fields::Frame>,
    // All roots use one index space, including aliases of self and cycles.
    argument_roots: Vec<(usize, usize)>,
    frozen_inputs: BTreeMap<u64, usize>,
    objects: Vec<Object>,
    pub(crate) parameters: Vec<Kind>,
}

#[derive(Clone, Debug)]
struct FormalObject {
    exact_collection: bool,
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
        Self::capture_impl(state, receiver, paths, &[], None, false, false, false, describe)
    }

    pub(crate) fn recursive<'a>(
        state: &State, receiver: &Value, paths: impl IntoIterator<Item = &'a Path>,
        args: &[Value], reads: &'a ArgumentReads,
        describe: impl Fn(&Value) -> Option<(Kind, Value)>,
    ) -> Option<(Self, Vec<Value>)> {
        Self::capture_impl(state, receiver, paths, args, Some(reads), false, false, true, describe)
    }

    // A scanner is a mutable cursor over a borrowed subject. Its native
    // cursor is already in the heap. Pass that pointer and the original
    // String separately, preserving Ruby subclass state in shared cells.
    pub(crate) fn add_cursor(
        &mut self, machine: &crate::machine::Machine, field: &str, scanner: &Value, inputs: &mut Vec<Value>,
    ) -> Result<(), Failure> {
        use crate::expr::{self, Types};
        let object = machine.state.object(scanner)?;
        let [cursor, source, Value::Bool(fixed)] = object.data.as_slice() else {
            return Err("projected scanner requires a fixed anchor mode".into());
        };
        if !object.site.is_empty() || object.kind != "StringScanner" || machine.state.frozen.contains(&scanner.local()?)
            || self.objects.len() >= LIMIT || self.objects[0].fields.contains_key(field)
            || expr::types(cursor) != Some(Types::INT) || expr::types(source) != Some(Types::BYTES)
        { return Err("invalid projected scanner".into()); }
        let mut add = |kind, value| {
            let index = inputs.len();
            inputs.push(value);
            self.parameters.push(kind);
            index
        };
        let pointer = add(Kind::Int, cursor.clone());
        let kind = match crate::string_scanner::string_result(machine, source, Types::BYTES)? {
            Some(encoding) => Kind::Bytes { types: Types::BYTES, encoding },
            None => Kind::BytesWithRuntimeEncoding { types: Types::BYTES, valid: false, non_binary: false },
        };
        let subject = add(kind, source.clone());
        let mut fields = BTreeMap::new();
        for (name, value) in &object.ivars {
            let (cell, domain) = crate::request_environment::shared(value)
                .ok_or("projected scanner fields require shared storage")?;
            fields.insert(name.clone(), Some(Field::Cell(add(domain.kind(), cell.clone()), domain)));
        }
        let index = self.objects.len();
        self.objects[0].fields.insert(field.into(), Some(Field::Instance(index)));
        self.objects.push(Object {
            argument: None, class: object.class.clone(), path: vec![field.into()], frozen: false, fields,
            entries: Some(Storage::Cursor { pointer, subject, fixed: *fixed }),
        });
        Ok(())
    }

    pub(crate) fn symbol_cell(&self, index: usize) -> bool {
        self.objects.iter().any(|o| matches!(o.entries, Some(Storage::Selected))
            && o.fields.values().any(|v| matches!(v, Some(Field::Cell(i, _)) if *i == index)))
    }

    pub(crate) fn cursor_parameter(&self, index: usize) -> bool {
        self.objects.iter().any(|o| matches!(o.entries, Some(Storage::Cursor { pointer, subject, .. })
            if pointer == index || subject == index || o.fields.values().any(|v| matches!(v,
                Some(Field::Cell(i, _)) if *i == index))))
    }

    pub(crate) fn argument_root(&self, index: usize) -> Option<usize> {
        self.argument_roots.iter().find_map(|&(i, root)| (index == i).then_some(root))
    }

    pub(crate) fn capture_inputs<'a>(
        state: &State, receiver: &Value, paths: impl IntoIterator<Item = &'a Path>,
        args: &[Value], reads: Option<&'a ArgumentReads>,
        lift_scalars: bool, describe: impl Fn(&Value) -> Option<(Kind, Value)>,
    ) -> Option<(Self, Vec<Value>)> {
        Self::capture_impl(state, receiver, paths, args, reads, lift_scalars, true, false, describe)
    }

    fn capture_impl<'a>(
        state: &State, receiver: &Value, paths: impl IntoIterator<Item = &'a Path>,
        args: &[Value], reads: Option<&'a ArgumentReads>, lift_scalars: bool,
        select_keys: bool, exact: bool, describe: impl Fn(&Value) -> Option<(Kind, Value)>,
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
            } else if exact && literal_collection(state, value)
                && state.object(value).ok().is_some_and(|o|
                    o.kind == "Array" && o.data.iter().any(|v| matches!(v, Value::Symbol(_))))
            {
                // A Symbol tuple has no scalar heap ABI. Bind its original
                // storage through the same alias graph as an exact field.
                let index = register_literal(state, value, Some(position), vec![], &mut objects, &mut indices)?;
                argument_roots.push((position, index));
            }
        }
        let selected = argument_roots.iter().flat_map(|&(position, index)| {
            reads.and_then(|r| r.get(&position)).into_iter().flatten()
                .map(move |path| (index, &args[position], path))
        });
        // Keep exact collections when possible. A recursive call may
        // still need only one Symbol key from a larger object graph.
        let partial_hash = |value| if select_keys {
            request_symbol_hash(state, value)
        } else {
            exact && !symbol_hash(state, value) && recursive_symbol_hash(state, value)
        };
        for (mut index, root, path) in paths.into_iter().map(|path| (0, receiver, path)).chain(selected) {
            let mut target = root.clone();
            for field in path {
                let object = state.object(&target).ok()?;
                // A method may receive several shapes. A key path is
                // applicable only to a Hash, and an ivar path to an object.
                let key = matches!(objects[index].entries, Some(Storage::Selected));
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
                    Some(value @ Value::Local(_)) if exact && literal_collection(state, value) => {
                        let mut path = objects[index].path.clone();
                        path.push(field.clone());
                        let next = register_literal(state, value, objects[index].argument, path,
                            &mut objects, &mut indices)?;
                        (Some(Field::Instance(next)), None)
                    }
                    Some(value @ Value::Local(id)) if partial_hash(value) || (!select_keys && symbol_hash(state, value)) => {
                        let selected = partial_hash(value);
                        let next = if let Some(index) = indices.get(id) {
                            *index
                        } else {
                            if objects.len() >= LIMIT { return None; }
                            let mut path = objects[index].path.clone();
                            path.push(field.clone());
                            let entries = if selected {
                                Storage::Selected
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
                                Storage::Complete(entries)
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
                        (Some(Field::Instance(next)), selected.then(|| (next, value.clone())))
                    }
                    Some(value @ Value::Local(_))
                        if state.object(value).is_ok_and(|child| child.kind == "Instance") =>
                    {
                        let mut path = objects[index].path.clone();
                        path.push(field.clone());
                        let next = register(state, value, objects[index].argument, &path, &mut objects, &mut indices)?;
                        (Some(Field::Instance(next)), Some((next, value.clone())))
                    }
                    // Preserve an initialized reference just like the same
                    // object in a projected tuple. Its normal read and write
                    // barriers still decide whether it needs shared storage.
                    Some(value @ Value::Saved(_)) if key || exact && !state.aliases.contains_key(value) =>
                        (Some(Field::Scalar(value.clone())), None),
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
                            let body = value.local().ok().and_then(|id| state.heap.get(&id))
                                .filter(|obj| exact && obj.kind == "Hash" && obj.class == "Hash")
                                .and_then(|obj| crate::hash_defaults::body(&obj.default, receiver));
                            if let Some(record) = body {
                                Field::HashParameter(index, "Hash".into(), Some(record))
                            } else {
                                class.map_or(Field::Parameter(index), |class| Field::HashParameter(index, class, None))
                            }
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
        Some((Self { objects, parameters, argument_roots, frozen_inputs: BTreeMap::new(), saved: None }, arguments))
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

        if self.saved != actual.saved || self.frozen_inputs != actual.frozen_inputs
            || self.argument_roots != actual.argument_roots || self.parameters != actual.parameters || self.objects.len() != actual.objects.len() {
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

    pub(crate) fn shared_default(&self, index: usize) -> bool {
        self.objects.iter().flat_map(|o| o.fields.values()).any(|f| {
            matches!(f, Some(Field::HashParameter(slot, _, Some(_))) if *slot == index)
        })
    }

    pub(crate) fn borrows_collection(&self) -> bool {
        !self.frozen_inputs.is_empty() || self.objects.iter().flat_map(|object| object.fields.values()).any(|field| {
            matches!(field, Some(Field::HashParameter(..)))
                || matches!(field, Some(Field::Parameter(index)) if self.parameters[*index].collection())
        })
    }

    pub(crate) fn bind(
        &self, state: &mut State, record: u64, function: usize, arguments: &[Value],
    ) -> (Value, Formal) {
        for (&saved, &slot) in &self.frozen_inputs {
            let array = arguments[slot].clone();
            state.frozen_arrays.insert(array.clone());
            state.aliases.insert(Value::Saved(saved), array);
        }
        let refs = self.objects.iter().map(|object| {
            let kind: &str = match &object.entries {
                Some(Storage::Exact(data)) => &data.kind,
                Some(Storage::Complete(_)) => "Hash",
                Some(Storage::Selected) => SYMBOL_INPUT,
                Some(Storage::Cursor { .. }) => "StringScanner",
                None => "Instance",
            };
            let (reference, next) = state.allocate(&object.class, kind, IndexMap::new(), vec![]);
            *state = next;
            reference
        }).collect::<Vec<_>>();
        let mut hashes = HashMap::new();
        for field in self.objects.iter().flat_map(|object| object.fields.values()).flatten() {
            if let Field::HashParameter(index, class, body) = field {
                hashes.entry((*index, class)).or_insert_with(|| {
                    let (reference, next) = state.allocate(class, "Hash", IndexMap::new(), vec![]);
                    *state = next;
                    let id = reference.local().expect("formal Hash");
                    if let Some(rid) = body {
                        Rc::make_mut(state.heap.get_mut(&id).unwrap()).default =
                            crate::hash_defaults::bind(*rid, &refs[0]);
                    }
                    state.runtime_hashes.insert(id, arguments[*index].clone());
                    reference
                });
            }
        }
        let objects = self.objects.iter().zip(&refs).map(|(object, reference)| {
            let id = reference.local().expect("formal Instance");
            let entry = Rc::make_mut(state.heap.get_mut(&id).expect("formal allocation"));
            if let Some(Storage::Cursor { pointer, subject, fixed }) = &object.entries {
                entry.data = vec![arguments[*pointer].clone(), arguments[*subject].clone(), Value::Bool(*fixed)];
            }
            if let Some(Storage::Exact(original)) = &object.entries {
                *entry = original.as_ref().clone();
            }
            if let Some(Storage::Complete(entries)) = &object.entries {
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
                    Field::HashParameter(index, class, _) => hashes[&(*index, class)].clone(),
                    Field::Cell(index, encoding) => crate::request_environment::cell(arguments[*index].clone(), *encoding),
                }))
            }));
            if object.frozen {
                state.frozen.insert(id);
            }
            FormalObject {
                exact_collection: matches!(object.entries, Some(Storage::Exact(_))),
                argument: object.argument, id, object: state.heap[&id].clone(), frozen: object.frozen, path: object.path.clone(),
                fields: object.fields.keys().cloned().collect(),
            }
        }).collect();
        (refs[0].clone(), Formal { record, function, token: Rc::new(()), objects })
    }
}

// Exact, bounded inputs carry no caller-local IDs or expression numbers.
// Preserve the original index and order. Formal::verify rejects a change
// to any projected object, even when mutated through a second field.
fn register_literal(
    state: &State, value: &Value, argument: Option<usize>, path: Path,
    objects: &mut Vec<Object>, indices: &mut HashMap<u64, usize>,
) -> Option<usize> {
    let id = value.local().ok()?;
    if let Some(&index) = indices.get(&id) { return Some(index); }
    if objects.len() >= LIMIT { return None; }
    let index = objects.len();
    let original = state.object_ref(value).ok()?.clone();
    indices.insert(id, index);
    objects.push(Object {
        argument, class: original.class.clone(), path, frozen: state.frozen.contains(&id),
        fields: BTreeMap::new(), entries: Some(Storage::Exact(original)),
    });
    Some(index)
}

pub(crate) fn literal_collection(state: &State, value: &Value) -> bool {
    let Value::Local(id) = value else { return false };
    if state.runtime_arrays.contains_key(id) || state.runtime_hashes.contains_key(id)
        || state.escaped_arrays.contains(id) || state.aliases.contains_key(value) { return false; }
    let Ok(o) = state.object(value) else { return false };
    let literal = |v: &Value| matches!(v, Value::Symbol(_) | Value::Bool(_) | Value::Integer(_)
        | Value::Nil | Value::Class(_) | Value::Saved(_));
    o.class == o.kind && o.ivars.is_empty() && o.default == Value::Nil
        && !o.site.contains_key(crate::class_objects::SINGLETON_SLOT) && o.site.values().all(literal)
        && match o.kind.as_str() {
            "Array" => o.pairs.is_empty() && o.data.len() <= LIMIT && o.data.iter().all(literal),
            "Hash" => o.data.is_empty() && o.pairs.len() <= LIMIT
                && o.pairs.iter().all(|(k, v)| matches!(k, Value::Symbol(_)) && literal(v)),
            _ => false,
        }
}

pub(crate) fn indirect_inputs(
    state: &State, receiver: &Value, paths: &mut BTreeSet<Path>, skip: impl Fn(&str) -> bool,
) {
    let Ok(root) = state.object(receiver) else { return };
    if paths.len() + root.ivars.len() >= LIMIT { return; }
    for (name, value) in &root.ivars {
        if skip(name) { continue; }
        let cheap = match value {
            Value::Symbol(_) | Value::Class(_) | Value::Nil => true,
            Value::Local(_) if literal_collection(state, value) =>
                state.object(value).is_ok_and(|o| o.pairs.is_empty() && o.data.is_empty()),
            Value::Local(_) => state.object(value).is_ok_and(|o| o.kind == "Instance"
                && !o.class.starts_with("Host::") && o.default == Value::Nil && o.site.is_empty()
                && o.pairs.is_empty() && o.data.is_empty()
                && !o.ivars.values().any(|v| matches!(v, Value::Local(_) | Value::Block { .. }))),
            _ => false,
        };
        if cheap { paths.insert(vec![name.clone()]); }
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
    object.kind == SYMBOL_INPUT || object.hash_index.is_none() && object.site.is_empty()
        && plain_symbol_keys(object, crate::hash_keys::INLINE_CAPACITY)
}

fn plain_symbol_keys(object: &Instance, capacity: usize) -> bool {
    object.kind == "Hash" && object.class == "Hash"
        && object.ivars.is_empty() && object.data.is_empty()
        && object.default == Value::Nil
        && !object.pairs.is_empty() && object.pairs.len() <= capacity
        && object.pairs.iter().all(|(key, _)| matches!(key, Value::Symbol(_)))
}

// A recursive projection may reach lookups through a send or a callback
// long after the first read of the container. Include immediate entries
// together: they need no runtime parameter, borrow or further projection.
// Never interpret a partial parent as a real Hash or invent missing keys.
pub(crate) fn scalar_keys(state: &State, receiver: &Value, paths: &mut BTreeSet<Path>) {
    let Ok(object) = state.object(receiver) else { return };
    for (field, value) in &object.ivars {
        if !recursive_symbol_hash(state, value) || symbol_hash(state, value) { continue; }
        let Ok(hash) = state.object(value) else { continue };
        let immediate = |value: &Value| matches!(value,
            Value::Bool(_) | Value::Integer(_) | Value::Nil | Value::Symbol(_) | Value::Class(_));
        if matches!(hash.kind.as_str(), SYMBOL_INPUT | symbol_cells::OWNER) {
            // The caller has already projected this Hash. Rebind exactly
            // its known entries (including proven misses) on recursion.
            // An omitted key still needs a read on the original owner.
            for (key, value) in &hash.ivars {
                if key.starts_with(':') && (immediate(value) || crate::request_environment::shared(value).is_some()) {
                    paths.insert(vec![field.clone(), key.clone()]);
                }
            }
            continue;
        }
        if hash.kind != "Hash" { continue; }
        for (key, value) in &hash.pairs {
            if let Value::Symbol(name) = key {
                if immediate(value) {
                    paths.insert(vec![field.clone(), format!(":{name}")]);
                }
            }
        }
    }
}

fn recursive_symbol_hash(state: &State, reference: &Value) -> bool {
    let Ok(object) = state.object(reference) else { return false };
    if reference.local().is_ok_and(|id| state.runtime_hashes.contains_key(&id)) { return false; }
    matches!(object.kind.as_str(), SYMBOL_INPUT | symbol_cells::OWNER) || plain_symbol_keys(object, LIMIT)
        && crate::hash_keys::covers_symbol_entries(object)
}

// Complete projections must be able to represent every value in order.
pub(crate) fn symbol_hash(state: &State, reference: &Value) -> bool {
    use crate::expr::Types;
    request_symbol_hash(state, reference) && state.object(reference).is_ok_and(|object|
        object.kind == "Hash" && object.pairs.iter().all(|(_, value)| match value {
            Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) |
            Value::Class(_) | Value::Saved(_) => true,
            // Each dynamic value still needs a proven parameter kind
            // (including integer bounds) when the graph is captured.
            Value::Dynamic { types, .. } => *types == Types::BOOL || types.subset(Types::OPTIONAL_BYTES)
                || types.subset(Types::INT.union(Types::NIL)),
            _ => false,
        }))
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

    // A read-only empty Hash in the projected graph is a *copy* of an
    // input, not the owner. Request a shared argument before allowing
    // stores or recursive calls to observe a private allocation.
    pub(crate) fn dictionary(&self, id: u64) -> Option<Failure> {
        let object = self.object(&Value::Local(id))?;
        if !object.exact_collection || object.argument.is_some() || object.path.len() != 1 { return None; }
        Some(Failure::NeedProjection(Demand {
            record: self.record, function: self.function, argument: None, path: object.path.clone(),
            dictionary: true, storage: None, writable: false, domain: None, token: self.token.clone(), following: Vec::new(), reader: None, siblings: Default::default(),
        }))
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

    pub(crate) fn root_field(&self, name: &str) -> Option<&Value> {
        self.objects[0].object.ivars.get(name)
    }

    pub(crate) fn is_root(&self, reference: &Value) -> bool {
        *reference == self.receiver()
    }

    pub(crate) fn borrowed_operand(&self, reference: &Value) -> bool {
        // A source helper on self can borrow the same cursor, instance,
        // or complete literal collection. Its effects are checked by
        // verify at the enclosing exit. Never lend a partial collection.
        self.object(reference).is_some_and(|o|
            (o.exact_collection || matches!(o.object.kind.as_str(), "Instance" | "StringScanner"))
                && (o.argument.is_some() || !o.path.is_empty()))
    }

    pub(crate) fn exact_collection(&self, reference: &Value) -> bool {
        self.object(reference).is_some_and(|o| o.exact_collection)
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
            record: self.record, function: self.function, argument: object.argument, path, writable, dictionary: false, storage: None, domain, token: self.token.clone(), following: Vec::new(), reader: None, siblings: Default::default(),
        })
    }

    pub(crate) fn verify(&self, state: &State, write: Option<&str>, assigned: bool) -> Result<(), Failure> {
        for (index, formal) in self.objects.iter().enumerate() {
            let reference = Value::Local(formal.id);
            let actual = state.object(&reference)?;
            if formal.object.kind == "Array" && state.runtime_arrays.contains_key(&formal.id) {
                return Err("native body promotes a read-only projected Array".into());
            }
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
                let changed = actual.ivars.keys().chain(formal.object.ivars.keys())
                    .find(|key| actual.ivars.get(*key) != formal.object.ivars.get(*key));
                return Err(format!("native binding changes a projected receiver input ({} {:?})", actual.class, changed).into());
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
    fn recursive_preflight_keeps_cheap_edges_and_rejects_rebound_saved_inputs() {
        let (empty, state) = State::default().allocate("Hash", "Hash", IndexMap::new(), vec![]);
        let (nested, state) = state.allocate("Child", "Instance",
            IndexMap::from([("@table".into(), empty.clone())]), vec![]);
        let (receiver, mut state) = state.allocate("Reader", "Instance", IndexMap::from([
            ("@tag".into(), Value::Symbol("word".into())), ("@table".into(), empty),
            ("@nested".into(), nested), ("@skip".into(), Value::Nil),
            ("@constant".into(), Value::Saved(42)),
        ]), vec![]);
        let mut paths = BTreeSet::new();
        indirect_inputs(&state, &receiver, &mut paths, |k| k == "@skip");
        assert_eq!(paths, BTreeSet::from([vec!["@tag".to_string()], vec!["@table".to_string()]]));
        paths.insert(vec!["@constant".to_string()]);
        let read = |state: &State| Graph::recursive(state, &receiver, &paths, &[],
            &ArgumentReads::default(), |_| None);
        assert!(read(&state).unwrap().1.is_empty());
        state.aliases.insert(Value::Saved(42), Value::text("updated"));
        assert!(read(&state).is_none());
    }

    #[test]
    fn recursive_symbol_tuple_aliases_the_same_field_and_checks_every_exit() {
        let (tuple, state) = State::default().allocate("Array", "Array", IndexMap::new(),
            vec![Value::Symbol("one".into()), Value::Symbol("two".into())]);
        let (receiver, mut state) = state.allocate("Reader", "Instance",
            IndexMap::from([("@names".into(), tuple.clone())]), vec![]);
        let paths = [vec!["@names".to_string()]];
        let (graph, inputs) = Graph::recursive(&state, &receiver, &paths, &[tuple.clone(), tuple.clone()],
            &ArgumentReads::default(), |_| None).unwrap();
        assert!(inputs.is_empty());
        let root = graph.argument_root(0).unwrap();
        assert_eq!(graph.argument_root(1), Some(root));
        let mut child = State::default();
        let (owner, proof) = graph.bind(&mut child, 1, 0, &[]);
        let field = &child.object(&owner).unwrap().ivars["@names"];
        assert_eq!(*field, proof.reference(root));
        assert_eq!(child.object(field).unwrap().data, state.object(&tuple).unwrap().data);
        assert!(proof.verify(&child, None, false).is_ok());
        let edited = child.update(field, |o| o.data.reverse()).unwrap();
        assert!(proof.verify(&edited, None, false).is_err());
        let mut promoted = child.clone();
        promoted.runtime_arrays.insert(field.local().unwrap(), Value::Nil);
        assert!(proof.verify(&promoted, None, false).is_err());
        state.runtime_arrays.insert(tuple.local().unwrap(), Value::Nil);
        assert!(!literal_collection(&state, &tuple));
    }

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
    fn recursive_hash_read_demands_only_the_named_symbol_even_with_nested_values() {
        let (list, state) = State::default().allocate("Array", "Array", IndexMap::new(), vec![]);
        let (map, state) = state.allocate("Hash", "Hash", IndexMap::new(), vec![]);
        let state = state.update(&map, |object| {
            object.pairs = vec![
                (Value::Symbol("mode".into()), Value::Bool(true)),
                (Value::Symbol("other".into()), list),
            ];
        }).unwrap();
        let (receiver, state) = state.allocate("Reader", "Instance", IndexMap::from([
            ("@config".into(), map.clone()),
        ]), vec![]);
        let paths = [vec!["@config".into(), ":mode".into()], vec!["@config".into(), ":absent".into()]];
        let capture = |state| Graph::recursive(state, &receiver, &paths, &[], &ArgumentReads::default(), |_| None);
        let (graph, inputs) = capture(&state).unwrap();
        assert!(inputs.is_empty());
        let mut child = State::default();
        let (owner, proof) = graph.bind(&mut child, 9, 3, &[]);
        let bound = &child.object(&owner).unwrap().ivars["@config"];
        let selected = child.object(bound).unwrap();
        assert_eq!(selected.ivars[":mode"], Value::Bool(true));
        assert_eq!(selected.ivars[":absent"], Value::Nil);
        assert!(matches!(proof.check(bound, ":other", false), Err(Failure::NeedProjection(_))));
        let mut nested = BTreeSet::new();
        scalar_keys(&child, &owner, &mut nested);
        assert_eq!(nested.len(), 2);
        let (inner, inputs) = Graph::recursive(&child, &owner, &nested, &[], &Default::default(), |_| None).unwrap();
        let mut next = State::default();
        let (owner, formal) = inner.bind(&mut next, 9, 4, &inputs);
        let view = &next.object(&owner).unwrap().ivars["@config"];
        assert_eq!(next.object(view).unwrap().ivars[":mode"], Value::Bool(true));
        assert_eq!(formal.check(view, ":absent", false), Ok(()));
        assert!(matches!(formal.check(view, ":other", false), Err(Failure::NeedProjection(_))));
        let changed = state.update(&map, |o| o.pairs[0].1 = Value::Bool(false)).unwrap();
        assert_ne!(graph, capture(&changed).unwrap().0);
        let indexed = state.update(&map, |object| {
            let mut index = crate::hash_index::Index::new(64).unwrap();
            for i in 0..24 {
                object.pairs.push((Value::Symbol(format!("unused{i}").into()), Value::int(i)));
            }
            for i in 0..object.pairs.len() { index.place(crate::hash_keys::symbol_bucket(), i); }
            object.hash_indexed = true;
            object.hash_index = Some(Rc::new(index));
            object.site.insert("$key_codes".into(), Value::int(64));
            object.site.insert("$used_entries".into(), Value::int(26));
        }).unwrap();
        assert_eq!(graph, capture(&indexed).unwrap().0);
        let broken = indexed.update(&map, |object| {
            object.hash_index = Some(Rc::new(crate::hash_index::Index::new(64).unwrap()));
        }).unwrap();
        assert!(capture(&broken).is_none());
        let defaulted = state.update(&map, |o| o.default = Value::Bool(true)).unwrap();
        assert!(capture(&defaulted).is_none());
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
