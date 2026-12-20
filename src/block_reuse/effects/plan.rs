//! An invocation binds the cached operand positions to current objects. A
//! fresh reference is an allocation number in this plan, never a heap ID.
//! The write log is also the source of reads through any alias of a target.
use super::{recipes, Access, Action, Call, Failure, Machine, Node, Rc, Recipe, Stats, Types, Value};
use crate::{dynamic::verify, projection_reads::dependencies::stable_dispatch};

#[derive(Clone, PartialEq)]
enum Reference {
    Current(Value),
    Fresh(usize),
}

impl Reference {
    fn current(&self) -> Option<&Value> {
        match self { Self::Current(v) => Some(v), Self::Fresh(_) => None }
    }

    fn resolve(&self, values: &[Value]) -> Value {
        match self { Self::Current(v) => v.clone(), Self::Fresh(i) => values[*i].clone() }
    }

    fn checked(m: &Machine, v: Value) -> Option<Self> {
        if crate::request_environment::shared(&v).is_some()
            || !crate::decimal_integer::already_exact(&m.expressions.borrow(), &v)
        { return None; }
        Some(Self::Current(v))
    }
}

enum Allocation {
    Instance(String),
    Array(Vec<Reference>),
    Hash(Vec<(Reference, Reference)>),
    String(Rc<Vec<u8>>),
    FrozenCopy(Value),
    SavedString(Value),
    DecimalText(Value),
}

struct Store {
    target: Reference,
    token: crate::hash_constructor::Key,
    key: Reference,
    value: Reference,
}

// ASCII is independent of the String encoding. Other encodings, dynamic
// keys and user comparison hooks retain ordinary Hash dispatch.
fn token(m: &Machine, key: &Value) -> Option<crate::hash_constructor::Key> {
    use crate::hash_constructor::Key;
    if matches!(key, Value::Symbol(_)) { return Some(Key::Scalar(key.clone())); }
    let bytes = crate::hash_keys::literal_key(m, key)?;
    bytes.is_ascii().then_some(Key::String(bytes, None))
}

#[derive(Default)]
struct Effects {
    allocations: Vec<Allocation>,
    writes: Vec<(Reference, String, Reference)>,
    stats: Stats,
    array_edit: Option<(Value, Vec<Value>)>,
    pending: Option<Ordered>,
    actions: Vec<Action>,
    // Save a continuation only when a runtime observation is needed.
    backup: Option<Box<Machine>>,
    completed: usize,
    wrong_arm: bool,
    open: bool,
    stores: Vec<Store>,
    outputs: Vec<(usize, Reference)>,
    spill: Option<usize>,
}

// Resolve these at the current node, before binding the next operand.
// Fresh references are still allocation numbers until the prefix commits.
enum Ordered {
    Hash { table: Value, key: Reference, write: Option<Reference> },
    Cell { pointer: Value, domain: crate::request_environment::Domain, write: Option<Reference> },
}

pub(super) struct Plan {
    effects: Effects,
    result: Reference,
}

impl Effects {
    fn allocate(&mut self, allocation: Allocation) -> Reference {
        let reference = Reference::Fresh(self.allocations.len());
        self.allocations.push(allocation);
        reference
    }

    fn instance(&self, m: &Machine, receiver: &Reference) -> Option<String> {
        match receiver {
            Reference::Current(v) if m.state.object(v).ok()?.kind == "Instance" && m.resolve(v) == *v =>
                m.world.owner(v, &m.state).ok(),
            Reference::Fresh(i) => match &self.allocations[*i] {
                Allocation::Instance(class) => Some(class.clone()),
                _ => None,
            },
            _ => None,
        }
    }

    fn field(&mut self, m: &Machine, target: &Reference, name: &str, write: Option<&Reference>)
        -> Option<Reference>
    {
        if name == "@__set_hash" { return None; }
        if let Some(receiver) = target.current() {
            let id = receiver.local().ok()?;
            if m.resolve(receiver) != *receiver || m.state.object(receiver).ok()?.kind != "Instance" { return None; }
            crate::struct_values::check_capture_field(&m.world, receiver, name).ok()?;
            m.check_projected_field(receiver, name, write.is_some()).ok()?;
            if write.is_some() && m.state.frozen.contains(&id) { return None; }
            if let Some((pointer, domain)) = m.state.object(receiver).ok()?.ivars.get(name)
                .and_then(crate::request_environment::shared)
            {
                if write.is_none() {
                    m.ivar_binding(receiver, name).ok()?;
                    if let Some(value) = m.iterator_hash_reads.get(pointer, &crate::hash_read_facts::Key::Binding, false) {
                        self.stats.shared_reads += 1;
                        return Reference::checked(m, m.resolve(value));
                    }
                }
                self.pending = Some(Ordered::Cell {
                    pointer: pointer.clone(), domain, write: write.cloned(),
                });
                return Some(Reference::Current(Value::Nil));
            }
        }
        if let Some(value) = write {
            self.writes.push((target.clone(), name.to_owned(), value.clone()));
            return Some(value.clone());
        }
        if let Some((_, _, value)) = self.writes.iter().rev().find(|(r, f, _)| r == target && f == name) {
            return Some(value.clone());
        }
        match target {
            Reference::Current(v) => Reference::checked(m, super::super::plain_field(m, v, name)?),
            Reference::Fresh(_) => Some(Reference::Current(Value::Nil)),
        }
    }

    fn attribute(&mut self, m: &mut Machine, target: &Reference, name: &str, implicit: bool,
        write: Option<&Reference>) -> Option<Reference>
    {
        if m.contracts.is_none() || !stable_dispatch(m) { return None; }
        if name.starts_with("__") || target.current().is_some_and(|v|
            m.state.object(v).is_ok_and(|o| o.class.starts_with("Host::"))) { return None; }
        if m.native_frame.is_some() {
            if write.is_some() { return None; }
            let rid = crate::ivar_getter::instance_reader(m, target.current()?, name, implicit)?;
            let crate::ivar_getter::Reader::Instance(i) = m.ivar_readers.get(&rid)? else { return None; };
            self.stats.accessors += 1;
            return self.field(m, target, &m.records[&rid].symbols[*i], None);
        }
        if name == "to_str" && write.is_none() {
            if let Some(v @ Value::Dynamic { types: Types::BYTES, .. }) = target.current() {
                if m.state.world_ivars.contains_key(v)
                    || m.world.lookup("String", name, implicit, true, false, None).ok()?.is_some()
                { return None; }
                verify(m, "String", name, implicit).ok()?;
                self.stats.string_identities += 1;
                return Some(target.clone());
            }
        }
        if name == "to_s" && !implicit && write.is_none() {
            let n = target.current()?;
            if crate::expr::types(n) == Some(Types::INT) {
                verify(m, "Integer", name, false).ok()?;
                self.stats.accessors += 1;
                return Some(self.allocate(Allocation::DecimalText(n.clone())));
            }
        }
        let owner = self.instance(m, target)?;
        let rid = source_method(m, &owner, name, implicit)?;
        let record = m.records.get(&rid)?;
        let field = if write.is_some() {
            use crate::source_leaf::Leaf;
            let flow = m.flow_for(record);
            if !flow.valid { return None; }
            let Leaf::Writer(field) = flow.source_leaf.get_or_init(|| Leaf::decode(record)).as_ref()? else {
                return None;
            };
            field.clone()
        } else {
            if let Some(crate::ivar_getter::Reader::Instance(i)) = m.ivar_readers.get(&rid) {
                record.symbols.get(*i)?.clone()
            } else {
                // The predicate can inspect a table through any alias. Never
                // consult the entry heap past a staged update it could observe.
                if !self.stores.is_empty() || self.writes.iter().any(|(r, _, _)| r == target) {
                    return None;
                }
                let result = crate::read_predicates::evaluate(m, rid, target.current()?)?;
                self.stats.predicates += 1;
                return Reference::checked(m, result);
            }
        };
        self.stats.accessors += 1;
        self.field(m, target, &field, write)
    }

    fn indexed(&mut self, m: &mut Machine, target: &Reference, key: &Reference, write: Option<&Reference>, delete: bool)
        -> Option<Reference>
    {
        if m.contracts.is_none() || !stable_dispatch(m) || m.iterator_append_target.is_some()
            || m.hash_callback || m.region_materializations.is_some()
        { return None; }
        let mut storage = None;
        let object = match target {
            Reference::Current(v) => {
                let id = v.local().ok()?;
                let o = m.state.heap.get(&id)?.clone();
                if o.kind != "Hash" || o.default != Value::Nil || o.hash_indexed || o.hash_index.is_some()
                    || !crate::hash_keys::stable_table_metadata(&o) || crate::hash_keys::custom(&o)
                    || (delete || write.is_some()) && m.state.frozen.contains(&id)
                { return None; }
                storage = m.state.runtime_hashes.get(&id).cloned();
                if let Some(pointer) = &storage {
                    if delete && crate::runtime_hashes::check_frozen(m, pointer, "Hash").is_err() {
                        return None;
                    }
                }
                Some(o)
            }
            Reference::Fresh(i) if matches!(&self.allocations[*i], Allocation::Hash(items) if items.is_empty()) => None,
            _ => return None,
        };
        let key_value = match key {
            Reference::Current(v) => v.clone(),
            Reference::Fresh(i) => match &self.allocations[*i] {
                Allocation::String(bytes) => Value::Bytes(bytes.clone()),
                _ => return None,
            },
        };
        let class = object.as_ref().map_or("Hash", |o| o.class.as_str());
        let selector = if delete { "delete" } else if write.is_some() { "[]=" } else { "[]" };
        let normalized = crate::hash_keys::access_key(m, class, key_value.clone(), selector)?;
        if delete { verify(m, "Hash", "__core_hash_delete", false).ok()?; }
        let kind = if matches!(normalized, Value::Symbol(_)) { "Symbol" } else { "String" };
        let wanted = token(m, &normalized)?;
        verify(m, kind, "hash", false).ok()?;
        verify(m, kind, "eql?", false).ok()?;
        if let Some(pointer) = storage {
            let crate::hash_constructor::Key::String(bytes, _) = wanted else { return None };
            let fact_key = crate::hash_read_facts::Key::Literal(crate::native_postconditions::Key::Bytes(bytes));
            if !delete { verify(m, class, "default", false).ok()?; }
            let fact = m.iterator_hash_reads.get(&pointer, &fact_key, delete);
            if delete {
                // A cached nil value does not imply a missing key.
                if fact != Some(&Value::Bool(false)) { return None; }
                self.stats.absent_deletes += 1;
                self.saved_key(m, &normalized);
                return Some(Reference::Current(Value::Nil));
            }
            if write.is_none() {
                self.stats.hash_reads += 1;
                if let Some(value) = fact {
                    self.stats.shared_reads += 1;
                    self.saved_key(m, &normalized);
                    return Reference::checked(m, m.resolve(value));
                }
            }
            let key = if key_value == normalized { key.clone() } else { Reference::Current(normalized) };
            self.pending = Some(Ordered::Hash {
                table: target.current()?.clone(), key, write: write.cloned(),
            });
            return Some(Reference::Current(Value::Nil));
        }
        self.saved_key(m, &normalized);
        let mut previous = Reference::Current(Value::Nil);
        let mut capacity = 0;
        if let Some(o) = &object {
            for (stored, value) in &o.pairs {
                let other = token(m, stored)?;
                if other == wanted {
                    if delete { return None; }
                    previous = Reference::checked(m, m.resolve(value))?;
                }
            }
            capacity = o.pairs.len();
        }
        for store in self.stores.iter().filter(|s| s.target == *target) {
            if store.token == wanted {
                if delete { return None; }
                previous = store.value.clone();
            }
            capacity += 1;
        }
        if delete {
            self.stats.absent_deletes += 1;
            Some(Reference::Current(Value::Nil))
        } else if let Some(value) = write {
            if capacity >= crate::hash_keys::INLINE_CAPACITY { return None; }
            let key = if key_value == normalized { key.clone() } else { Reference::Current(normalized) };
            self.stores.push(Store { target: target.clone(), token: wanted, key, value: value.clone() });
            Some(value.clone())
        } else {
            verify(m, class, "default", false).ok()?;
            self.stats.hash_reads += 1;
            Some(previous)
        }
    }

    fn saved_key(&mut self, m: &Machine, key: &Value) {
        if matches!(key, Value::Saved(_)) && m.resolve(key) == *key {
            self.allocations.push(Allocation::SavedString(key.clone()));
        }
    }

    // Copy only ordinary arrays without user state or copy hooks. A
    // mutation of a fresh copy edits its allocation, preserving all aliases
    // of that copy. An edit of an entry object commits at the interval end.
    fn array_op(&mut self, m: &mut Machine, target: &Reference, name: &str) -> Option<Reference> {
        if m.iterator_append_target.is_some() || m.array_callback_depth != 0 || self.array_edit.is_some()
        { return None; }
        verify(m, "Array", name, false).ok()?;
        if let Reference::Fresh(i) = target {
            let Allocation::Array(items) = &mut self.allocations[*i] else { return None };
            if name == "dup" { return None; }
            self.stats.array_edits += 1;
            return Some(if items.is_empty() { Reference::Current(Value::Nil) }
                else { items.remove(if name == "shift" { 0 } else { items.len() - 1 }) });
        }
        let original = target.current()?;
        let id = original.local().ok()?;
        let array = m.state.heap.get(&id)?;
        if m.state.runtime_arrays.contains_key(&id) || array.kind != "Array" || array.class != "Array"
            || !array.site.is_empty() || !array.ivars.is_empty() || array.data.len() > 64
        { return None; }
        let mut items = array.data.clone();
        if name == "dup" {
            for hook in ["initialize_dup", "initialize_copy"] {
                if m.world.lookup("Array", hook, true, true, true, None).ok()?.is_some() { return None; }
                verify(m, "Array", hook, true).ok()?;
            }
            self.stats.array_copies += 1;
            return Some(self.allocate(Allocation::Array(items.into_iter().map(Reference::Current).collect())));
        }
        crate::array_edits::mutable(m, original).ok()?;
        self.stats.array_edits += 1;
        if items.is_empty() { return Some(Reference::Current(Value::Nil)); }
        let result = items.remove(if name == "shift" { 0 } else { items.len() - 1 });
        self.array_edit = Some((original.clone(), items));
        Reference::checked(m, m.resolve(&result))
    }

    fn construct(&mut self, m: &mut Machine, class: &Reference, args: &[Reference],
        depth: usize, budget: &mut usize) -> Option<Reference>
    {
        if depth >= 8 || m.contracts.is_none() || !stable_dispatch(m) { return None; }
        let value = class.current()?;
        let Value::Class(name) = value else { return None };
        let owner = m.world.owner(value, &m.state).ok()?;
        let meta = m.world.classes.get(name.as_ref())?;
        if meta["builtin"] == true || meta["module"] == true || !meta["singleton_of"].is_null()
            || m.world.lookup(&owner, "new", false, true, false, None).ok()?.is_some()
        { return None; }
        verify(m, &owner, "new", false).ok()?;
        crate::saved_instance::plain_layout(&m.world, name, "Instance").ok()?;
        let rid = source_method(m, name, "initialize", true)?;
        let record = m.records.get(&rid)?;
        let flow = m.flow_for(record);
        if !flow.valid { return None; }
        let paths = recipes(record, &flow, args.len(), None);
        let child = self.allocate(Allocation::Instance(name.to_string()));
        // Different paths may have already staged writes to their arguments.
        // Roll back only that suffix. Failed paths still consume the budget.
        let start = (self.allocations.len(), self.writes.len(), self.stores.len());
        let counts = self.stats;
        for path in paths.iter() {
            let start_expr = m.expressions.borrow().nodes.len();
            if self.bind(m, path, rid, &child, args, false, depth + 1, budget).is_some() {
                self.stats.initializers += 1;
                self.stats.conditional += usize::from(path.conditional);
                return Some(child);
            }
            m.expressions.borrow_mut().truncate(start_expr);
            self.pending = None;
            self.allocations.truncate(start.0);
            self.writes.truncate(start.1);
            self.stores.truncate(start.2);
            self.stats = counts;
        }
        None
    }

    fn bind(&mut self, m: &mut Machine, recipe: &Recipe, rid: u64, receiver: &Reference,
        args: &[Reference], allow_freeze: bool, depth: usize, budget: &mut usize) -> Option<Reference>
    {
        *budget = budget.checked_sub(recipe.nodes.len())?;
        let mut slots = Vec::<Reference>::with_capacity(recipe.nodes.len());
        for node in &recipe.nodes {
            let slot = match node {
                Node::Receiver => receiver.clone(),
                Node::Argument(i) => args[*i].clone(),
                Node::Register(i) => {
                    let value = m.stack.last()?.registers.get(*i)?;
                    Reference::checked(m, m.resolve(value))?
                }
                Node::Publish { dst, slot, send } => {
                    if *send { self.spill = Some(self.outputs.len()); }
                    self.outputs.push((*dst, slots[*slot].clone()));
                    Reference::Current(Value::Nil)
                }
                Node::Literal(v) => Reference::checked(m, v.clone())?,
                Node::Integer { left, selector, right } => {
                    let value @ Value::Integer(_) = slots[*left].current()? else { return None };
                    let operand @ Value::Integer(_) = slots[*right].current()? else { return None };
                    if m.world.lookup("Integer", selector, false, true, false, None).ok()?.is_some() { return None; }
                    verify(m, "Integer", selector, false).ok()?;
                    self.stats.integer_ops += 1;
                    let (result, _) = crate::builtins::send(value, selector, std::slice::from_ref(operand), &m.state).ok()?;
                    Reference::checked(m, result)?
                }
                Node::Equal { left, right } => {
                    let value @ Value::Dynamic { types: Types::BYTES, .. } = slots[*left].current()? else { return None };
                    let literal = slots[*right].current()?;
                    if !matches!(recipe.nodes[*right], Node::String(_))
                        || m.world.lookup("String", "==", false, true, false, None).ok()?.is_some()
                    { return None; }
                    verify(m, "String", "==", false).ok()?;
                    self.stats.accessors += 1;
                    let result = crate::dynamic::send(m, value, "==", std::slice::from_ref(literal), false).ok()??;
                    Reference::checked(m, result)?
                }
                Node::Field(name) => self.field(m, receiver, name, None)?,
                Node::Store { field, value } => self.field(m, receiver, field, Some(&slots[*value]))?,
                Node::Check { slot, nil, expected } => {
                    let branch = match slots[*slot].current() {
                        None => !nil,
                        Some(v) if *nil => v.nil_known()?,
                        Some(v) => v.truth_known()?,
                    };
                    if branch != *expected {
                        self.wrong_arm = depth == 0;
                        return None;
                    }
                    Reference::Current(Value::Nil)
                }
                Node::Constant { name, namespace } => {
                    let owner = match namespace {
                        None => None,
                        Some(i) => Some(crate::namespaces::as_namespace(slots[*i].current()?).ok()?),
                    };
                    let value = m.world.cached_initialized_constant(rid, name, owner)?;
                    if !matches!(value, Value::Class(_)) { return None; }
                    Reference::Current(value)
                }
                Node::New { class, args } => {
                    let inputs: Vec<_> = args.iter().map(|i| slots[*i].clone()).collect();
                    self.construct(m, &slots[*class], &inputs, depth, budget)?
                }
                Node::ArrayOp { receiver, selector } => self.array_op(m, &slots[*receiver], selector)?,
                Node::Pipeline { receiver, pipeline } => {
                    // A callback must observe all earlier writes. Leave the
                    // method in its own frame if this plan has pending edits.
                    if self.array_edit.is_some() || !self.writes.is_empty() || !self.stores.is_empty()
                    { return None; }
                    let result = pipeline.bind(m, rid, slots[*receiver].current()?)?;
                    pipeline.record(&mut self.stats);
                    Reference::checked(m, result)?
                }
                Node::Attribute { receiver, name, implicit, value } =>
                    self.attribute(m, &slots[*receiver], name, *implicit, value.map(|i| &slots[i]))?,
                Node::Indexed { receiver, key, access } => {
                    let write = match access { Access::Store(i) => Some(&slots[*i]), _ => None };
                    self.indexed(m, &slots[*receiver], &slots[*key], write, matches!(access, Access::Delete))?
                }
                Node::String(bytes) if m.native_frame.is_some() => {
                    if !m.fresh_strings && m.state.aliases.contains_key(&Value::Bytes(bytes.clone())) { return None; }
                    Reference::Current(super::super::string_literal(m, bytes))
                }
                Node::String(bytes) => self.allocate(Allocation::String(bytes.clone())),
                Node::Array(items) => self.allocate(Allocation::Array(
                    items.iter().map(|i| slots[*i].clone()).collect())),
                Node::Hash(pairs) => self.allocate(Allocation::Hash(
                    pairs.iter().map(|(k, v)| (slots[*k].clone(), slots[*v].clone())).collect())),
                Node::FrozenCopy(arg) => {
                    let value = slots[*arg].current()?;
                    if !allow_freeze || !can_freeze_copy(m, value) { return None; }
                    self.allocate(Allocation::FrozenCopy(value.clone()))
                }
            };
            if let Some(access) = self.pending.take() {
                // A nested path has a different rollback point. Until a
                // path is selected, leave those accesses to its own frame.
                if depth != 0 { return None; }
                let result = self.perform(m, access, &mut slots).ok()?;
                slots.push(Reference::checked(m, result)?);
            } else {
                slots.push(slot);
            }
            if depth == 0 && matches!(node, Node::Publish { .. } | Node::Store { .. }) {
                self.completed += 1;
            }
        }
        Some(slots[recipe.result].clone())
    }
}

fn source_method(m: &mut Machine, owner: &str, name: &str, implicit: bool) -> Option<u64> {
    let (rid, closure, entry) = m.world.lookup(owner, name, implicit, true, false, None).ok()??;
    (closure.is_null() && m.world.snapshot["core_methods"][entry].as_u64() != Some(rid)).then_some(rid)
}

fn can_freeze_copy(m: &mut Machine, value: &Value) -> bool {
    if m.contracts.is_none() || !matches!(value, Value::Dynamic { types: Types::BYTES, .. })
        || m.state.world_ivars.contains_key(value) || !stable_dispatch(m)
    { return false; }
    [("dup", false), ("initialize_dup", true), ("initialize_copy", true), ("freeze", false)]
        .into_iter().all(|(name, implicit)| {
            matches!(m.world.lookup("String", name, implicit, true, false, None), Ok(None))
                && verify(m, "String", name, implicit).is_ok()
        })
}

impl Plan {
    pub(super) fn absent_delete(m: &mut Machine, call: &Call) -> Option<Self> {
        let [key] = call.args.as_slice() else { return None };
        let table = m.state.object(&call.receiver).ok()?;
        if table.kind != "Hash" || !stable_dispatch(m) { return None; }
        let owner = m.world.owner(&call.receiver, &m.state).ok()?;
        let (rid, closure, _) = m.world.lookup(&owner, "delete", false, true, false, None).ok()??;
        if rid != call.rid || !closure.is_null() { return None; }
        let mut effects = Effects::default();
        let result = effects.indexed(m, &Reference::Current(call.receiver.clone()),
            &Reference::checked(m, m.resolve(key))?, None, true)?;
        Some(Self { effects, result })
    }

    pub(super) fn interval(m: &mut Machine, recipe: &Recipe) -> Result<Self, usize> {
        let frame = m.stack.last().ok_or(0usize)?;
        let receiver = Reference::Current(frame.receiver.clone());
        let mut effects = Effects::default();
        let rid = frame.record.id;
        Self::attempt(m, &mut effects, recipe, rid, &receiver, &[], false, true).ok_or(effects.completed)
    }

    pub(super) fn prepare(m: &mut Machine, call: &Call, constructor: bool, paths: &[Recipe])
        -> Option<(Self, bool)>
    {
        if paths.is_empty() { return None; }
        let receiver = Reference::Current(call.receiver.clone());
        Effects::default().instance(m, &receiver)?;
        let args = call.args.iter().map(|v| Reference::checked(m, m.resolve(v))).collect::<Option<Vec<_>>>()?;
        for recipe in paths {
            let mut effects = Effects::default();
            if let Some(plan) = Self::attempt(m, &mut effects, recipe, call.rid, &receiver, &args, constructor, false) {
                return Some((plan, recipe.conditional));
            }
            // The path up to an unknown operation (including an unknown
            // test) is determined by the guards already proved. All other
            // feasible paths share that prefix. Only a known opposite arm
            // can lead to a different outcome for the same inputs.
            if !effects.wrong_arm { break; }
        }
        None
    }

    fn attempt(m: &mut Machine, effects: &mut Effects, recipe: &Recipe, rid: u64, receiver: &Reference,
        args: &[Reference], constructor: bool, open: bool) -> Option<Self>
    {
        effects.open = open;
        let start_expr = m.expressions.borrow().nodes.len();
        let result = effects.bind(m, recipe, rid, receiver, args, constructor, 0, &mut 256);
        // Restore the caller even on a failed late guard. Only apply()
        // publishes the candidate continuation and its ordered operations.
        if let Some(candidate) = &mut effects.backup { std::mem::swap(m, candidate); }
        if let Some(result) = result {
            if !open || !effects.allocations.iter().any(|a| matches!(a, Allocation::SavedString(_) | Allocation::FrozenCopy(_))) {
                return Some(Self { effects: std::mem::take(effects), result });
            }
        }
        // Machine clones share their expression arena. No user call or
        // continuation can publish an ID from an uncommitted path.
        if m.expressions.borrow().nodes.len() != start_expr {
            m.expressions.borrow_mut().truncate(start_expr);
        }
        None
    }

    pub(super) fn apply(mut self, m: &mut Machine) -> Result<((Value, Vec<Action>), Stats), Failure> {
        if let Some(mut candidate) = self.effects.backup.take() {
            if !Rc::ptr_eq(&candidate.heap_strings, &m.heap_strings) {
                // Publish to all continuations sharing this analysis pass.
                std::mem::swap(&mut *candidate.heap_strings.borrow_mut(), &mut *m.heap_strings.borrow_mut());
                candidate.heap_strings = m.heap_strings.clone();
            }
            *m = *candidate;
        }
        if self.effects.open { m.begin_instruction()?; }
        let values = self.effects.commit_heap(m)?;
        self.effects.stats.ordered_sequences = usize::from(self.effects.actions.len() > 1);
        let Effects { outputs, spill, stats, actions, .. } = self.effects;
        m.counts.calls += (stats.absent_deletes + stats.predicates + stats.fused_stages + stats.accessors
            + stats.integer_ops + stats.string_identities + stats.hash_reads + stats.hash_writes
            + stats.array_copies + stats.array_edits) as u64;
        // A send spills before publishing its return value. No operation
        // accepted here can re-enter Ruby and observe an earlier spill.
        for (i, (dst, reference)) in outputs.into_iter().enumerate() {
            if spill == Some(i) { m.flush()?; }
            m.stack.last_mut().unwrap().registers[dst] = reference.resolve(&values);
        }
        Ok(((self.result.resolve(&values), actions), stats))
    }
}

impl Effects {
    fn perform(&mut self, m: &mut Machine, access: Ordered, slots: &mut [Reference]) -> Result<Value, Failure> {
        if self.open && self.allocations.iter().any(|a| matches!(a, Allocation::SavedString(_))) {
            return Err("saved key needs source materialization".into());
        }
        if let Ordered::Hash { key: Reference::Current(key @ Value::Saved(_)), .. } = &access {
            // Materializing this key replaces its saved identity. A live
            // register containing that identity needs the source spill.
            if self.open && m.resolve(key) == *key && (m.stack.last().is_some_and(|a| a.registers.contains(key))
                || slots.iter().any(|r| r.current() == Some(key))) {
                return Err("live saved key needs source materialization".into());
            }
        }
        let backup = self.backup.get_or_insert_with(|| Box::new(m.clone()));
        // A machine clone shares the string-domain accumulator. Keep stores
        // private until the remaining dispatch and value guards have passed.
        if matches!(access, Ordered::Hash { write: Some(_), .. } | Ordered::Cell { write: Some(_), .. })
            && Rc::ptr_eq(&m.heap_strings, &backup.heap_strings) {
            m.heap_strings = Rc::new(std::cell::RefCell::new(backup.heap_strings.borrow().clone()));
        }
        // A shared write can promote any reachable collection. Install the
        // prefix first and rebind all aliases to the very same allocations.
        let values = self.commit_heap(m)?;
        if !values.is_empty() {
            for reference in slots.iter_mut().chain(self.outputs.iter_mut().map(|(_, r)| r)) {
                if let Reference::Fresh(i) = reference { *reference = Reference::Current(values[*i].clone()); }
            }
        }
        let (result, action) = match access {
            Ordered::Cell { pointer, domain, write } => {
                self.stats.ordered_cells += 1;
                if let Some(write) = write {
                    let value = write.resolve(&values);
                    let action = crate::request_environment::write_cell(m, pointer, &value, domain,
                        |_| "shared instance field domain changed".into())?;
                    self.stats.field_writes += 1;
                    m.counts.heap_writes += 1;
                    (value, Some(action))
                } else {
                    crate::request_environment::read_field(m, pointer, domain)
                }
            }
            Ordered::Hash { table, key, write } => {
                let mut key = key.resolve(&values);
                let write = write.map(|v| v.resolve(&values));
                let name = if write.is_some() { "[]=" } else { "[]" };
                m.materialize_hash_key(name, std::slice::from_mut(&mut key))?;
                self.stats.ordered_hashes += 1;
                self.stats.hash_writes += usize::from(write.is_some());
                let site = if self.open && write.is_none() {
                    m.stack.last().and_then(|frame| {
                        let pc = frame.pc + self.completed;
                        let destination = usize::try_from(*frame.record.instructions.get(pc)?.args.first()?).ok()?;
                        Some((pc, destination))
                    })
                } else { None };
                crate::runtime_hashes::planned_access(m, &table, &key, write, site)?
            }
        };
        self.actions.extend(action);
        Ok(result)
    }

    fn commit_heap(&mut self, m: &mut Machine) -> Result<Vec<Value>, Failure> {
        let allocations = std::mem::take(&mut self.allocations);
        let writes = std::mem::take(&mut self.writes);
        let stores = std::mem::take(&mut self.stores);
        let stats = &mut self.stats;
        stats.hash_writes += stores.len();
        stats.field_writes += writes.len();
        stats.fresh_values += allocations.len();
        let mut values = Vec::with_capacity(allocations.len());
        for allocation in allocations {
            let value = match allocation {
                Allocation::Instance(name) => {
                    let (value, state) = m.state.allocate(&name, "Instance", Default::default(), vec![]);
                    m.state = state;
                    stats.nested_instances += 1;
                    m.counts.calls += 1;
                    value
                }
                Allocation::String(bytes) => super::super::string_literal(m, &bytes),
                Allocation::DecimalText(value) => crate::dynamic::send(m, &value, "to_s", &[], false)?
                    .ok_or("verified Integer#to_s missing")?,
                Allocation::SavedString(value) => {
                    stats.fresh_values -= 1;
                    m.materialize(&value)?
                }
                Allocation::Array(items) => m.allocate_literal_array(items.iter().map(|s| s.resolve(&values)).collect()),
                Allocation::Hash(pairs) => crate::hash_keys::build_scalar_literal(m, pairs.iter()
                    .map(|(k,v)| (k.resolve(&values), v.resolve(&values))).collect())?,
                Allocation::FrozenCopy(source) => {
                    let copy = m.expressions.borrow_mut().fresh_copy(source);
                    let (value, freeze) = crate::string_mutability::freeze(m, &copy);
                    debug_assert!(matches!(freeze, Some(Action::FreezeString { event: Some(_), .. })));
                    self.actions.extend(freeze);
                    m.counts.calls += 2;
                    value
                }
            };
            values.push(value);
        }
        // Preserve insertion order for instance_variables. Consecutive writes
        // to one receiver cost one persistent-state update.
        for group in writes.chunk_by(|a, b| a.0 == b.0) {
            let target = group[0].0.resolve(&values);
            m.state = m.state.update_ivars(&target, group.iter().map(|(_, k, v)| (k, v.resolve(&values))))?;
        }
        m.counts.heap_writes += writes.len() as u64;
        for store in stores {
            m.store_local_key(&store.target.resolve(&values), store.key.resolve(&values), store.value.resolve(&values))?;
        }
        if let Some((target, data)) = self.array_edit.take() {
            m.state = m.state.replace_data(&target, data)?;
        }
        Ok(values)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_saved_lookup_key_gets_one_request_identity_only_when_the_plan_commits() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"String": {"id": 1}, "Hash": {"id": 2}}, "methods": {}, "ireps": [],
            "objects": [{"id": 11, "kind": "String", "frozen": true, "bytes": "6162"}]
        })).unwrap();
        let mut m = Machine::new(world.clone()).unwrap();
        m.world.cache_analysis();
        m.contracts = Some(crate::admission::Contracts::new(world));
        m.fresh_strings = true;
        let (table, state) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
        m.state = state;
        let key = Value::Saved(11);
        let prepare = |m: &mut Machine| {
            let mut effects = Effects::default();
            let result = effects.indexed(m, &Reference::Current(table.clone()),
                &Reference::Current(key.clone()), None, false).unwrap();
            Plan { effects, result }
        };
        drop(prepare(&mut m));
        assert_eq!(m.resolve(&key), key);
        let ((value, _), stats) = prepare(&mut m).apply(&mut m).unwrap();
        assert_eq!(value, Value::Nil);
        assert_eq!(stats.fresh_values, 0);
        let first = m.resolve(&key);
        assert_ne!(first, key);
        prepare(&mut m).apply(&mut m).unwrap();
        assert_eq!(m.materialize(&key).unwrap(), first);
    }

    #[test]
    fn an_ordered_chain_observes_the_write_once_and_rolls_back_on_a_late_guard() {
        use crate::{expr::Expr, hash_read_facts::Key, request_environment::{cell, Domain}};
        let world = crate::world::World::new(serde_json::json!({
            "classes": {"Hash": {"id": 1}, "String": {"id": 2}, "Counter": {"id": 3}},
            "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut m = Machine::new(world.clone()).unwrap();
        m.world.cache_analysis();
        m.contracts = Some(crate::admission::Contracts::new(world));
        let parameter = || m.expressions.borrow_mut().fresh(Expr::HeapParameter { values: Types::INT }, Types::HASH);
        let (pointer, other, storage) = (parameter(), parameter(), parameter());
        let (receiver, state) = m.state.allocate("Counter", "Instance", Default::default(), vec![]);
        let (table, state) = state.allocate("Hash", "Hash", Default::default(), vec![]);
        m.state = state.write(&receiver, "@x", cell(pointer.clone(), Domain::cursor())).unwrap();
        m.state.runtime_hashes.insert(table.local().unwrap(), storage.clone());
        let key = Value::text("x");
        let fact = Key::new(&m.expressions.borrow(), &key);
        // A prior read through a different parameter may alias the written cell.
        m.iterator_hash_reads.edit_cell(&m.expressions.borrow(), other.clone(), Value::int(99), true);
        let path = |expected| Recipe {
            nodes: vec![
                Node::Receiver,
                Node::Field("@x".into()),
                Node::Store { field: "@saved".into(), value: 1 },
                Node::Literal(Value::int(7)),
                Node::Store { field: "@x".into(), value: 3 },
                Node::Field("@x".into()),
                Node::Literal(table.clone()),
                Node::Literal(key.clone()),
                Node::Indexed { receiver: 6, key: 7, access: Access::Store(5) },
                Node::Indexed { receiver: 6, key: 7, access: Access::Read },
                Node::Check { slot: 9, nil: false, expected },
            ],
            result: 9,
            conditional: true,
        };
        let input = Reference::Current(receiver.clone());
        let attempt = |m: &mut Machine, flag| Plan::attempt(m, &mut Effects::default(),
            &path(flag), 1, &input, &[], false, false);
        let start = m.expressions.borrow().nodes.len();
        assert!(attempt(&mut m, false).is_none());
        assert_eq!(m.expressions.borrow().nodes.len(), start);
        let plan = attempt(&mut m, true).expect("ordered chain");
        assert!(m.iterator_hash_reads.get(&storage, &fact, false).is_none());
        assert!(!m.state.object(&receiver).unwrap().ivars.contains_key("@saved"));
        assert_eq!(m.iterator_hash_reads.get(&other, &Key::Binding, false), Some(&Value::int(99)));
        let ((result, actions), stats) = plan.apply(&mut m).unwrap();
        assert_eq!(result, Value::int(7));
        assert_eq!(stats.ordered_sequences, 1);
        assert_eq!(stats.shared_reads, 2);
        assert!(matches!(actions.as_slice(), [
            Action::ReadBinding { binding: a, .. }, Action::WriteBinding { binding: b, value, .. },
            Action::Write { hash, .. }
        ] if *a == pointer && *b == pointer && *value == result && *hash == storage));
        assert_ne!(m.state.object(&receiver).unwrap().ivars["@saved"], result);
        assert_eq!(m.iterator_hash_reads.get(&storage, &fact, false), Some(&result));
        assert!(m.iterator_hash_reads.get(&other, &Key::Binding, false).is_none());
    }
}
