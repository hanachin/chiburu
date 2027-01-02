//! Facts on a single ordered path. Reads do not grant permission to reorder effects.
use crate::{expr::{Expressions, Types}, native_postconditions, value::Value};

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
pub(crate) enum Key {
    Literal(native_postconditions::Key),
    Expression(Value),
    Binding,
    // A bound on the Symbol part only, even with arbitrary String keys.
    // Like a lookup it expires on any possibly aliasing table write.
    OnlySymbol,
}

impl Key {
    pub(crate) fn new(arena: &Expressions, value: &Value) -> Self {
        native_postconditions::Key::from_value(arena, value)
            .map_or_else(|| Self::Expression(value.clone()), Self::Literal)
    }

    fn distinct(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Binding, Self::Binding) => false,
            (Self::Binding, _) | (_, Self::Binding) => true,
            (Self::Literal(left), Self::Literal(right)) => left != right,
            _ => false,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Read {
    binding_error_tag: Option<u32>,
    removed: Option<crate::ids::ExprId>,
    value: Option<Value>,
    present: Option<Value>,
    postcondition: Option<Types>,
}

pub(crate) type Keys = im_rc::HashSet<native_postconditions::Key>;

/// A separately lowered return can keep the key bound of a fresh Hash.
/// Its allocation is emitted just before control returns to the caller.
pub(crate) fn returned_keys(
    completion: &crate::machine::Completion, arena: &Expressions,
    allocations: &[crate::runtime_hashes::Allocation],
) -> Option<Keys> {
    use crate::{expr::Expr, machine::Completion, runtime_hashes::Allocation};
    let Completion::Return(Value::Dynamic { id, .. }) = completion else { return None };
    let Expr::CollectionSlot { event, .. } = arena.nodes.get(id.0 as usize)? else { return None };
    let pairs = allocations.iter().find_map(|allocation| match allocation {
        Allocation::Hash { event: allocated, pairs, .. } if allocated == event => Some(pairs),
        _ => None,
    })?;
    let entries = pairs.chunks_exact(2);
    if !entries.remainder().is_empty() || entries.len() > Facts::KEY_LIMIT { return None; }
    entries.map(|entry| native_postconditions::Key::from_value(arena, &entry[0])).collect()
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Facts {
    reads: im_rc::HashMap<(Value, Key), Read>,
    // Every key in the runtime table is in this set. A listed key can
    // still be absent. Tables with a custom default use the presence test.
    possible_keys: im_rc::HashMap<Value, Keys>,
}

impl Facts {
    // Keep the domain bounded even for large application-provided tables.
    pub(crate) const KEY_LIMIT: usize = 32;

    pub(crate) fn bound(&self, hash: &Value) -> Option<&Keys> { self.possible_keys.get(hash) }

    pub(crate) fn set_bound(&mut self, hash: Value, keys: Keys) {
        if keys.len() <= Self::KEY_LIMIT { self.possible_keys.insert(hash, keys); }
    }

    pub(crate) fn keys<'a>(&mut self, hash: &Value, arena: &Expressions, keys: impl Iterator<Item = &'a Value>) {
        self.possible_keys.remove(hash);
        let mut known = im_rc::HashSet::new();
        for value in keys {
            let Some(key) = native_postconditions::Key::from_value(arena, value) else { return };
            known.insert(key);
            if known.len() > Self::KEY_LIMIT { return; }
        }
        self.possible_keys.insert(hash.clone(), known);
    }

    pub(crate) fn after_native_write(&mut self, functions: &[crate::recursive_methods::Function], id: usize, args: &[Value], arena: &Expressions) {
        let insertions = || Insertions::default().with_call(id).reachable(functions);
        let written = self.reads.keys().any(|(_, k)| *k == Key::Binding).then(||
            crate::argument_writes::Writes::collect(functions, id, args.len(), crate::argument_writes::Family::Cell)).flatten();
        let tables = (!self.possible_keys.is_empty() ||
            self.reads.keys().any(|(_, key)| matches!(key, Key::Literal(_) | Key::OnlySymbol))).then(||
            crate::argument_writes::Writes::collect(functions, id, args.len(), crate::argument_writes::Family::Hash)).flatten();
        let separate = |pointer: &Value, slots: &Option<std::collections::BTreeSet<usize>>|
            slots.as_ref().is_some_and(|slots| slots.iter().all(|i|
                crate::binding_postconditions::separate(arena, pointer, &args[*i])));
        self.after_write(|cell| separate(cell, &written), |table| separate(table, &tables), insertions);
    }

    pub(crate) fn after_callback_write(&mut self, plan: &crate::plan::Plan, first_expression: usize,
        functions: &[crate::recursive_methods::Function]) {
        let untouched = self.reads.keys().any(|(_, k)| *k == Key::Binding) &&
            !crate::binding_postconditions::callback_may_write(plan, functions);
        self.after_write(|_| untouched, |_| false,
            || Insertions::from_body(plan, first_expression)?.reachable(functions));
    }

    fn after_write(&mut self, keeps_cell: impl Fn(&Value) -> bool,
        keeps_table: impl Fn(&Value) -> bool, insertions: impl FnOnce() ->
        Option<std::collections::BTreeSet<native_postconditions::Key>>) {
        if !self.reads.is_empty() {
            self.reads.retain(|(pointer, key), read| {
                let immutable = matches!(read.value, Some(Value::Nil | Value::Bool(_) | Value::Integer(_)));
                match key {
                    Key::Binding => (read.binding_error_tag.is_some() || immutable) && keeps_cell(pointer),
                    // A callback can mutate a stored String even when it
                    // cannot change this table. Retain only scalar results.
                    Key::Literal(_) => immutable && keeps_table(pointer),
                    Key::OnlySymbol => keeps_table(pointer),
                    _ => false,
                }
            });
        }
        if self.possible_keys.is_empty() { return; }
        let Some(added) = insertions() else {
            self.possible_keys.retain(|table, _| keeps_table(table));
            return;
        };
        if !added.is_empty() { self.extend_bounds(added.iter(), keeps_table); }
    }

    fn include_keys<'a>(&mut self, added: impl Iterator<Item = &'a native_postconditions::Key> + Clone) {
        self.extend_bounds(added, |_| false);
    }

    fn extend_bounds<'a>(&mut self, added: impl Iterator<Item = &'a native_postconditions::Key> + Clone,
        keeps_table: impl Fn(&Value) -> bool)
    {
        if self.possible_keys.is_empty() { return; }
        let mut bounds = im_rc::HashMap::new();
        for (hash, before) in &self.possible_keys {
            let mut after = before.clone();
            if !keeps_table(hash) { after.extend(added.clone().cloned()); }
            if after.len() <= Self::KEY_LIMIT { bounds.insert(hash.clone(), after); }
        }
        self.possible_keys = bounds;
    }

    pub(crate) fn forget_bindings(&mut self) {
        self.reads.retain(|(_, key), _| *key != Key::Binding);
    }

    pub(crate) fn forget_string_reads(&mut self) {
        // runtime_hash_put preserves the bytes of each stored String key.
        // A changed lookup String may select a different entry. Symbol
        // spellings do not depend on mutable String content.
        self.reads.retain(|(_, key), _| *key == Key::OnlySymbol);
    }

    pub(crate) fn forget_keys(&mut self) { self.possible_keys.clear(); }

    /// Retain only observations already available on entry that agree on every exit.
    pub(crate) fn intersect(&mut self, other: &Self) {
        if !self.reads.ptr_eq(&other.reads) {
            self.reads.retain(|key, read| other.reads.get(key) == Some(read));
        }
        if !self.possible_keys.ptr_eq(&other.possible_keys) {
            let mut common = im_rc::HashMap::new();
            for (hash, keys) in &self.possible_keys {
                if let Some(right) = other.possible_keys.get(hash) {
                    let bound = keys.clone().union(right.clone());
                    if bound.len() <= Self::KEY_LIMIT { common.insert(hash.clone(), bound); }
                }
            }
            self.possible_keys = common;
        }
    }

    /// At a control-flow join the arms can establish the same key even if
    /// it was absent on entry. Only the table handle must dominate the join.
    /// Preserve scalar constants or a union of Ruby types, never an edge-local slot.
    pub(crate) fn include_common_entries<'a>(
        &mut self, first: &Self, others: impl Iterator<Item = &'a Self> + Clone,
        dominates: impl Fn(&Value) -> bool,
    ) {
        for (key, read) in &first.reads {
            if !matches!(key.1, Key::Literal(_)) || self.reads.contains_key(key)
                || read.present != Some(Value::Bool(true)) || !dominates(&key.0) {
                continue;
            }
            let types = |r: &Read| r.value.as_ref().and_then(crate::expr::types).or(r.postcondition);
            let mut domain = types(read);
            let mut constant = read.value.as_ref().filter(|value|
                matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_))).cloned();
            let shared = others.clone().all(|arm| {
                let Some(other) = arm.reads.get(key) else { return false };
                if other.present != Some(Value::Bool(true)) { return false; }
                domain = domain.zip(types(other)).map(|(a, b)| a.union(b));
                if constant.as_ref() != other.value.as_ref() { constant = None; }
                true
            });
            if shared {
                self.reads.insert(key.clone(), Read {
                    value: constant, present: Some(Value::Bool(true)), postcondition: domain, ..Read::default()
                });
            }
        }
    }

    /// Keep the type of a repeated lookup when all incoming reads prove it.
    /// The value is still reloaded. A non-nil result is not used to assert
    /// membership, because a lookup may have default behavior.
    pub(crate) fn include_joined_read_types<'a>(
        &mut self, first: &Self, others: impl Iterator<Item = &'a Self> + Clone,
        dominates: impl Fn(&Value) -> bool, resolve: impl Fn(usize, &Value) -> Value,
    ) {
        let domain = |read: &Read, arm| {
            read.value.as_ref().and_then(|v| crate::expr::types(&resolve(arm, v)))
                .or(read.postcondition).filter(|types| *types != Types(0))
        };
        for (key, read) in &first.reads {
            if !matches!(key.1, Key::Literal(_)) || !dominates(&key.0) {
                continue;
            }
            let Some(types) = domain(read, 0) else { continue };
            let union = others.clone().enumerate().try_fold(types, |types, (index, arm)| {
                Some(types.union(domain(arm.reads.get(key)?, index + 1)?))
            });
            if let Some(types) = union {
                self.reads.entry(key.clone()).or_default().postcondition = Some(types);
            }
        }
    }

    // An earlier rendezvous can include paths that never reach this
    // continuation. Reconsider a bound for a carried handle only if
    // every incoming path in the final group proved the same spelling.
    pub(crate) fn include_common_symbols<'a>(
        &mut self, first: &Self, others: impl Iterator<Item = &'a Self> + Clone,
        carried: impl Fn(&Value) -> bool,
    ) {
        for (key, read) in &first.reads {
            if key.1 != Key::OnlySymbol || self.reads.contains_key(key) { continue; }
            if carried(&key.0) && others.clone().all(|arm| arm.reads.get(key) == Some(read)) {
                self.reads.insert(key.clone(), read.clone());
            }
        }
    }

    pub(crate) fn roots(&self, out: &mut Vec<Value>) {
        out.extend(self.possible_keys.keys().cloned());
        for ((hash, key), read) in &self.reads {
            out.push(hash.clone());
            if let Key::Expression(key) = key {
                out.push(key.clone());
            }
            out.extend(read.value.iter().chain(&read.present).cloned());
        }
    }

    pub(crate) fn get(&self, hash: &Value, key: &Key, contains: bool) -> Option<&Value> {
        if let Some(read) = self.reads.get(&(hash.clone(), key.clone())) {
            if let Some(value) = if contains { &read.present } else { &read.value } {
                return Some(value);
            }
        }
        let Key::Literal(literal) = key else { return None };
        (!self.possible_keys.get(hash)?.contains(literal))
            .then_some(if contains { &Value::Bool(false) } else { &Value::Nil })
    }

    /// On a refined Array arm, look through the tag test to the original
    /// ordered read. Only a table that validates every child on insertion
    /// can establish a lower bound on its write permissions.
    pub(crate) fn partition_array(&self, arena: &Expressions, id: crate::ids::ExprId) -> bool {
        self.reads.iter().any(|((source, _), read)| {
            matches!(read.value, Some(Value::Dynamic { id: read, .. }) if read == id)
                && arena.heap_regions(source).is_some_and(|parent|
                    parent.partition().is_some() && arena.heap_regions(&crate::array_contents::pointer(id)) == Some(&parent.tail()))
        })
    }

    pub(crate) fn observe(&mut self, hash: Value, key: Key, contains: bool, result: Value) {
        let read = self.reads.entry((hash, key)).or_default();
        if contains {
            read.present = Some(result);
        } else {
            read.value = Some(result);
        }
    }

    pub(crate) fn delete(&mut self, hash: Value, key: Key, result: &Value) {
        self.edit(hash.clone(), key.clone(), Value::Nil, false);
        if let Value::Dynamic { id, types } = result {
            if types.contains(crate::heap_regions::COLLECTIONS) {
                self.reads.get_mut(&(hash, key)).unwrap().removed = Some(*id);
            }
        }
    }

    pub(crate) fn removed_from(&self, hash: &Value, result: &Value) -> bool {
        let Value::Dynamic { id, .. } = result else { return false };
        self.reads.iter().any(|((owner, _), fact)| owner == hash && fact.removed == Some(*id))
    }

    pub(crate) fn edit(&mut self, hash: Value, key: Key, value: Value, present: bool) {
        if present {
            match &key {
                Key::Literal(literal) => {
                    // Every live handle, including a Hash in a shallowly copied
                    // Array, can alias this target. The key may be present now.
                    self.include_keys(std::iter::once(literal));
                }
                Key::Binding => {}
                _ => self.forget_keys(),
            }
        }
        // Two receiver expressions may refer to the same Hash.
        self.reads.retain(|(_, earlier), _| earlier.distinct(&key));
        self.reads.insert((hash, key), Read {
            value: Some(value),
            present: Some(Value::Bool(present)),
            postcondition: None, ..Read::default()
        });
    }

    pub(crate) fn postcondition(&self, hash: &Value, key: &Key) -> Option<Types> {
        self.reads.get(&(hash.clone(), key.clone()))?.postcondition
    }

    pub(crate) fn edit_cell(&mut self, arena: &Expressions, pointer: Value, value: Value, present: bool) {
        self.reads.retain(|(other, key), _| *key != Key::Binding ||
            crate::binding_postconditions::separate(arena, &pointer, other));
        self.reads.insert((pointer, Key::Binding), Read {
            value: Some(value), present: Some(Value::Bool(present)), ..Read::default()
        });
    }

    pub(crate) fn binding_error_tag(&self, pointer: &Value) -> Option<u32> {
        self.reads.get(&(pointer.clone(), Key::Binding))?.binding_error_tag
    }

    pub(crate) fn binding_non_nil(&self, pointer: &Value) -> bool {
        self.reads.get(&(pointer.clone(), Key::Binding)).is_some_and(|read| {
            read.value.as_ref().is_some_and(|value| value.nil_known() == Some(false))
                || read.postcondition.is_some_and(|types| !types.contains(Types::NIL))
        })
    }

    pub(crate) fn bind_non_nil(&mut self, pointer: Value, types: Types) {
        self.reads.insert((pointer, Key::Binding), Read {
            present: Some(Value::Bool(true)), postcondition: Some(types), ..Read::default()
        });
    }

    pub(crate) fn install_bindings(&mut self, facts: &[(Value, crate::binding_postconditions::Stored)]) {
        use crate::binding_postconditions::Stored;
        for (pointer, stored) in facts {
            let mut read = Read { present: Some(Value::Bool(true)), ..Read::default() };
            match stored {
                Stored::Exact(v) => read.value = Some(v.clone()),
                Stored::ErrorTag(t) => read.binding_error_tag = Some(*t),
            }
            self.reads.insert((pointer.clone(), Key::Binding), read);
        }
    }

    pub(crate) fn install(&mut self, facts: Vec<(Value, native_postconditions::Key, Types)>) {
        for (hash, key, types) in facts {
            self.reads.insert((hash, Key::Literal(key)), Read {
                value: None,
                present: Some(Value::Bool(true)),
                postcondition: Some(types), ..Read::default()
            });
        }
    }

    // An incoming lookup can only describe the first trip. An empty
    // key domain, on the other hand, is inductive if no trip can insert
    // a key. Give the body that hypothesis and validate it at the latch.
    pub(crate) fn enter_iteration(&mut self) -> bool {
        self.reads.clear();
        self.possible_keys.retain(|_, keys| keys.is_empty());
        !self.possible_keys.is_empty()
    }

    pub(crate) fn clear(&mut self) {
        self.reads.clear();
        self.forget_keys();
    }
}

/// Keys a native activation may insert into tables that existed on entry.
/// Removing entries and writing a private allocation cannot enlarge that set.
#[derive(Clone, Debug, Default)]
pub(crate) struct Insertions {
    keys: std::collections::BTreeSet<native_postconditions::Key>,
    calls: std::collections::BTreeSet<usize>,
}

impl Insertions {
    pub(crate) fn rebind(&mut self, target: impl Fn(usize) -> Option<usize>) -> Option<()> {
        self.calls = self.calls.iter().copied().map(target).collect::<Option<_>>()?;
        Some(())
    }

    pub(crate) fn from_body(plan: &crate::plan::Plan, first_expression: usize) -> Option<Self> {
        use crate::plan::{EachNode, Node};
        let mut result = Self::default();
        let arena = plan.expressions.borrow();
        for node in &plan.nodes {
            match node {
                Node::IteratorHash { action, .. } => result.action(&arena, first_expression, action)?,
                Node::ArrayEach { iteration, .. } => {
                    let mut complete = Some(());
                    iteration.walk_nodes(&mut |node| {
                        if let EachNode::Hash { action, .. } = node {
                            if complete.is_some() { complete = result.action(&arena, first_expression, action); }
                        }
                    });
                    complete?;
                }
                Node::Exit(exit) if !exit.effects.is_empty() => return None,
                Node::LoopNext { effects, .. } if !effects.is_empty() => return None,
                _ => {}
            }
        }
        Some(result)
    }

    fn action(&mut self, arena: &Expressions, first_expression: usize, action: &crate::runtime_hashes::Action) -> Option<()> {
        use crate::{expr::Expr, runtime_hashes::{Action, MergeInput}};
        // An event created in this body for a fresh header cannot be an input.
        let fresh = |target: &Value| matches!(target, Value::Dynamic { id, .. }
            if id.0 as usize >= first_expression && matches!(arena.nodes.get(id.0 as usize),
                Some(Expr::CollectionSlot { event, .. }) if *event == id.0));
        let items = |pair: &Value| match pair {
            Value::Dynamic { id, .. } => match arena.nodes.get(id.0 as usize)? {
                Expr::ArrayLiteral { items } => Some(items.as_slice()),
                _ => None,
            },
            _ => None,
        };
        let mut record = |key: &Value| {
            self.keys.extend(native_postconditions::Key::candidates(arena, key)?);
            (self.keys.len() <= Facts::KEY_LIMIT).then_some(())
        };
        match action {
            Action::NativeCall { function, .. } => { self.calls.insert(*function); }
            Action::Write { hash, pair, .. } if !fresh(hash) => {
                let [key, _] = items(pair)? else { return None };
                record(key)?;
            }
            Action::Merge { hash, replace: true, .. } if !fresh(hash) => return None,
            Action::Merge { hash, inputs, .. } if !fresh(hash) => {
                for input in inputs {
                    match input {
                        MergeInput::Hash(_) => return None,
                        MergeInput::Pairs(pairs) => for pair in pairs {
                            let [key, _] = items(pair)? else { return None };
                            record(key)?;
                        },
                        MergeInput::StoredEntries(flat) => for pair in items(flat)?.chunks_exact(2) {
                            record(&pair[0])?;
                        },
                    }
                }
            }
            _ => {}
        }
        Some(())
    }

    fn with_call(mut self, id: usize) -> Self {
        self.calls.insert(id);
        self
    }

    pub(crate) fn reachable(self, functions: &[crate::recursive_methods::Function])
        -> Option<std::collections::BTreeSet<native_postconditions::Key>> {
        let mut pending: Vec<_> = self.calls.into_iter().collect();
        let mut seen = std::collections::BTreeSet::new();
        let mut keys = self.keys;
        while let Some(id) = pending.pop() {
            if !seen.insert(id) { continue; }
            let function = functions.get(id)?;
            function.body.as_ref()?;
            let effects = function.hash_insertions.as_ref()?;
            keys.extend(effects.keys.iter().cloned());
            if keys.len() > Facts::KEY_LIMIT { return None; }
            pending.extend(&effects.calls);
        }
        Some(keys)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deleted_value_proof_requires_the_same_owner_and_an_unbroken_path() {
        let mut facts = Facts::default();
        let table = Value::Dynamic { id: crate::ids::ExprId(0), types: Types::HASH };
        let other = Value::Dynamic { id: crate::ids::ExprId(1), types: Types::HASH };
        let child = Value::Dynamic { id: crate::ids::ExprId(2), types: crate::json_host::VALUES };
        let key = Key::new(&Expressions::default(), &Value::text("k"));
        facts.delete(table.clone(), key.clone(), &child);
        assert!(facts.removed_from(&table, &child));
        assert!(!facts.removed_from(&other, &child));
        assert!(!facts.removed_from(&table, &table));
        let mut sibling = facts.clone();
        sibling.edit(other, key, Value::Nil, true);
        facts.intersect(&sibling);
        assert!(!facts.removed_from(&table, &child));
    }

    #[test]
    fn disjoint_hash_preserves_membership_across_a_call_with_unbounded_insertions() {
        let mut arena = Expressions::default();
        let mut allocation = || {
            let event = arena.nodes.len() as u32;
            arena.fresh(crate::expr::Expr::CollectionSlot { event, values: Some(Types::INT) }, Types::HASH)
        };
        let written = allocation();
        let untouched = allocation();
        let key = Key::new(&arena, &Value::text("a"));
        let absent = Key::new(&arena, &Value::text("b"));
        let mut facts = Facts::default();
        for table in [&written, &untouched] {
            facts.keys(table, &arena, [&Value::text("a")].into_iter());
            facts.observe(table.clone(), key.clone(), false, Value::Nil);
            facts.observe(table.clone(), key.clone(), true, Value::Bool(true));
        }
        facts.after_write(|_| false,
            |table| crate::binding_postconditions::separate(&arena, table, &written), || None);
        assert_eq!(facts.get(&untouched, &key, false), Some(&Value::Nil));
        assert_eq!(facts.get(&untouched, &key, true), Some(&Value::Bool(true)));
        assert_eq!(facts.get(&untouched, &absent, true), Some(&Value::Bool(false)));
        assert_eq!(facts.get(&written, &key, false), None);
        assert_eq!(facts.get(&written, &absent, true), None);
    }

    #[test]
    fn joined_writes_keep_presence_and_only_the_types_or_constants_shared_by_all_arms() {
        let mut arena = Expressions::default();
        let hash = Value::text("table");
        let key = Key::new(&arena, &Value::text("message"));
        let mut left = Facts::default();
        let mut right = Facts::default();
        let slot = arena.fresh(crate::expr::Expr::Field(b"VALUE".to_vec()), Types::BYTES);
        left.edit(hash.clone(), key.clone(), slot, true);
        right.edit(hash.clone(), key.clone(), Value::int(2), true);
        fn joined(a: &Facts, b: &Facts, dominates: bool) -> Facts {
            let mut facts = Facts::default();
            facts.include_common_entries(a, std::iter::once(b), |_| dominates);
            facts
        }
        let facts = joined(&left, &right, true);
        assert_eq!(facts.get(&hash, &key, true), Some(&Value::Bool(true)));
        assert_eq!(facts.get(&hash, &key, false), None);
        assert_eq!(facts.postcondition(&hash, &key), Some(Types::BYTES.union(Types::INT)));
        assert_eq!(joined(&right, &right, true).get(&hash, &key, false), Some(&Value::int(2)));
        assert_eq!(joined(&right, &left, false), Facts::default());
        right.edit(Value::text("possible alias"), key.clone(), Value::Nil, false);
        assert_eq!(joined(&left, &right, true), Facts::default());
        assert_eq!(joined(&left, &Facts::default(), true), Facts::default());
    }

    #[test]
    fn joined_lookup_types_use_edge_refinements_without_caching_the_value() {
        let mut arena = Expressions::default();
        let hash = Value::text("table");
        let key = Key::new(&arena, &Value::text("response-header"));
        let observed = arena.fresh(crate::expr::Expr::Field(b"VALUE".to_vec()), Types::OPTIONAL_BYTES);
        let mut left = Facts::default();
        left.observe(hash.clone(), key.clone(), false, observed.clone());
        let mut right = Facts::default();
        right.edit(hash.clone(), key.clone(), Value::text("default"), true);

        let mut facts = Facts::default();
        facts.include_joined_read_types(&left, std::iter::once(&right), |_| true, |arm, value| {
            if arm == 0 && *value == observed {
                Value::text("resolved")
            } else {
                value.clone()
            }
        });
        assert_eq!(facts.postcondition(&hash, &key), Some(Types::BYTES));
        assert_eq!(facts.get(&hash, &key, false), None);
        assert_eq!(facts.get(&hash, &key, true), None);

        facts.clear();
        facts.include_joined_read_types(&left, std::iter::once(&right), |_| true, |arm, value| {
            if arm == 0 {
                Value::Dynamic { id: crate::ids::ExprId(0), types: Types(0) }
            } else {
                value.clone()
            }
        });
        assert_eq!(facts.postcondition(&hash, &key), None);

        right.edit(Value::text("possible alias"), key.clone(), Value::Nil, false);
        facts.clear();
        facts.include_joined_read_types(&left, std::iter::once(&right), |_| true, |_, value| value.clone());
        assert_eq!(facts.postcondition(&hash, &key), None);
    }

    #[test]
    fn singleton_symbol_bound_is_lost_on_possible_alias_writes_and_divergent_paths() {
        let mut facts = Facts::default();
        let table = Value::Local(1);
        let tag = Value::Symbol("items".into());
        facts.observe(table.clone(), Key::OnlySymbol, false, tag.clone());
        facts.forget_string_reads();
        let mut alternative = facts.clone();
        alternative.observe(table.clone(), Key::OnlySymbol, false, Value::Symbol("other".into()));
        alternative.intersect(&facts);
        assert!(alternative.get(&table, &Key::OnlySymbol, false).is_none());
        assert_eq!(facts.get(&table, &Key::OnlySymbol, false), Some(&tag));
        facts.edit(Value::Local(2), Key::Expression(Value::Symbol("other".into())), Value::Nil, true);
        assert!(facts.get(&table, &Key::OnlySymbol, false).is_none());
    }

    #[test]
    fn coalesced_successors_recover_only_common_symbol_bounds_on_live_handles() {
        let table = Value::Local(4);
        let tag = Value::Symbol("items".into());
        let mut left = Facts::default();
        left.observe(table.clone(), Key::OnlySymbol, false, tag.clone());
        let right = left.clone();
        let mut other = left.clone();
        other.observe(table.clone(), Key::OnlySymbol, false, Value::Symbol("other".into()));
        let mut merged = Facts::default();
        merged.include_common_symbols(&left, [&right].into_iter(), |_| false);
        assert!(merged.get(&table, &Key::OnlySymbol, false).is_none());
        merged.include_common_symbols(&left, [&other].into_iter(), |_| true);
        assert!(merged.get(&table, &Key::OnlySymbol, false).is_none());
        merged.include_common_symbols(&left, [&right].into_iter(), |t| t == &table);
        assert_eq!(merged.get(&table, &Key::OnlySymbol, false), Some(&tag));
    }

    #[test]
    fn absent_key_proof_respects_alias_writes_and_branch_joins() {
        let arena = Expressions::default();
        let hash = Value::text("table");
        let alias = Value::text("other handle");
        let a = Value::text("first");
        let b = Key::new(&arena, &Value::text("second"));
        let mut entry = Facts::default();
        entry.keys(&hash, &arena, [&a].into_iter());
        assert_eq!(entry.get(&hash, &b, false), Some(&Value::Nil));
        assert_eq!(entry.get(&hash, &b, true), Some(&Value::Bool(false)));
        let mut changed = entry.clone();
        changed.edit(alias, b.clone(), Value::Nil, true);
        assert!(changed.get(&hash, &b, true).is_none());
        let other = Key::new(&arena, &Value::text("third"));
        assert_eq!(changed.get(&hash, &other, true), Some(&Value::Bool(false)));
        entry.intersect(&changed);
        assert!(entry.get(&hash, &b, false).is_none());
        changed.keys(&hash, &arena, [&a].into_iter());
        changed.edit(hash.clone(), b.clone(), Value::Nil, true);
        assert_eq!(changed.get(&hash, &b, true), Some(&Value::Bool(true)));
        let unknown = Key::Expression(Value::text("runtime key"));
        changed.edit(hash.clone(), unknown, Value::int(2), true);
        assert!(changed.get(&hash, &b, true).is_none());
    }

    #[test]
    fn joined_key_sets_exclude_only_keys_missing_from_every_path() {
        let arena = Expressions::default();
        let hash = Value::text("table");
        let key = |text| Key::new(&arena, &Value::text(text));
        let mut before = Facts::default();
        before.keys(&hash, &arena, [].into_iter());
        let mut changed = before.clone();
        changed.edit(hash.clone(), key("updated"), Value::Nil, true);
        before.intersect(&changed);
        assert!(before.get(&hash, &key("updated"), true).is_none());
        assert_eq!(before.get(&hash, &key("untouched"), true), Some(&Value::Bool(false)));
        before.forget_string_reads();
        assert_eq!(before.get(&hash, &key("untouched"), false), Some(&Value::Nil));
        before.forget_bindings();
        assert_eq!(before.get(&hash, &key("untouched"), true), Some(&Value::Bool(false)));
    }

    #[test]
    fn insertion_proof_separates_new_tables_from_unknown_writes_through_inputs() {
        use crate::{expr::Expr, runtime_hashes::Action};
        let mut arena = Expressions::default();
        let input = arena.fresh(Expr::HeapParameter { values: Types::BYTES }, Types::HASH);
        let first_expression = arena.nodes.len();
        let fresh = arena.fresh(Expr::CollectionSlot { event: first_expression as u32, values: None }, Types::HASH);
        let unknown = arena.fresh(Expr::HeapParameter { values: Types::BYTES }, Types::BYTES);
        let literal = Value::text("updated");
        let mut store = |hash, key| {
            let pair = arena.fresh(Expr::ArrayLiteral { items: vec![key, Value::Nil] }, Types::ARRAY);
            Action::Write { hash, pair, current_key: None, allocations: vec![] }
        };
        let private = store(fresh, unknown.clone());
        let known = store(input.clone(), literal.clone());
        let dynamic = store(input, unknown);
        let mut effects = Insertions::default();
        assert!(effects.action(&arena, first_expression, &private).is_some());
        assert!(effects.keys.is_empty());
        assert!(effects.action(&arena, first_expression, &known).is_some());
        assert!(effects.keys.contains(&native_postconditions::Key::from_value(&arena, &literal).unwrap()));
        assert!(effects.action(&arena, first_expression, &dynamic).is_none());
    }

    #[test]
    fn iteration_keys_follow_case_conversion_and_lookups_with_a_missing_entry() {
        use crate::{expr::{Expr, PureOp}, native_postconditions::Key as Literal};
        let mut arena = Expressions::default();
        let pair = arena.fresh(Expr::HashPairParameter {
            values: Types::BYTES, keys: Types::BYTES, ascii_keys: Some(vec![b"A".to_vec(), b"B".to_vec()].into()),
        }, Types::ARRAY);
        let key = arena.apply(PureOp::ArrayAt, vec![pair.clone(), Value::int(0)], Types::BYTES);
        let payload = arena.apply(PureOp::ArrayAt, vec![pair, Value::int(1)], Types::BYTES);
        arena.shared_string_writes = true;
        assert!(!arena.mutable_string_content(&key));
        assert!(arena.mutable_string_content(&payload));
        let lower = arena.apply(PureOp::Downcase, vec![key], Types::BYTES);
        let lookup = arena.fresh(Expr::FiniteStringLookup {
            key: lower.clone(), entries: vec![(b"a".to_vec(), Value::text("Alpha"))].into(), encoding: None,
        }, Types::OPTIONAL_BYTES);
        assert_eq!(Literal::candidates(&arena, &lookup), Some([
            Literal::Bytes(b"Alpha".to_vec()), Literal::Nil,
        ].into_iter().collect()));
        assert_eq!(Literal::candidates(&arena, &lower), Some([
            Literal::Bytes(b"a".to_vec()), Literal::Bytes(b"b".to_vec()),
        ].into_iter().collect()));
        let unknown = arena.fresh(Expr::HeapParameter { values: Types::BYTES }, Types::BYTES);
        assert!(Literal::candidates(&arena, &unknown).is_none());
    }
}
