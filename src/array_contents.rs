//! An ordered Array read captures an address. Its contents can subsequently
//! change through a different name. Keep the address proof on the expression
//! and the current element contract on the path which performed the store.
//! Nothing in this table is emitted at runtime.
use crate::{
    arrays::objects::live, builtins::Failure, expr::{Expr, Expressions, Types},
    ids::ExprId, machine::Machine, state::State, value::Value,
};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Contents(im_rc::HashMap<ExprId, View>);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Relation { Same, Separate }

#[derive(Clone, Debug, PartialEq, Eq)]
struct View {
    current: Value,
    // A collection could have retained the header before its last change.
    // Keep every write permission that such a store could have observed.
    prior_writes: Types,
    // Local evidence for just this invocation. Unknown aliases are omitted.
    parameters: std::collections::BTreeMap<ExprId, Relation>,
}

impl Contents {
    pub(crate) fn is_empty(&self) -> bool { self.0.is_empty() }

    pub(crate) fn headers(&self) -> impl Iterator<Item = ExprId> + '_ {
        self.0.keys().copied()
    }

    pub(crate) fn read<'a>(&'a self, arena: &Expressions, value: &'a Value) -> &'a Value {
        if self.0.is_empty() { return value; }
        let Some(key) = identity(arena, value) else { return value };
        self.0.get(&key).or_else(|| self.0.values().find(|v| v.parameters.get(&key) == Some(&Relation::Same)))
            .map_or(value, |v| &v.current)
    }

    pub(crate) fn relation(&self, arena: &Expressions, header: ExprId, value: &Value) -> Option<Relation> {
        let key = identity(arena, value)?;
        if key == header { return Some(Relation::Same); }
        if crate::array_facts::disjoint(arena, &pointer(key), &pointer(header)) {
            return Some(Relation::Separate);
        }
        self.0.get(&header)?.parameters.get(&key).copied()
    }

    pub(crate) fn separate(&mut self, header: ExprId, parameter: ExprId) {
        if let Some(view) = self.0.get_mut(&header) {
            view.parameters.insert(parameter, Relation::Separate);
        }
    }

    pub(crate) fn writes(&self, arena: &Expressions, header: ExprId) -> Types {
        let view = self.0.get(&header);
        let base = pointer(header);
        let value = view.map_or(&base, |v| &v.current);
        let current = arena.heap_regions(value).map_or(Types(u16::MAX), |r| r.whole.writes(Types::ARRAY));
        view.map_or(current, |v| current.union(v.prior_writes))
    }

    pub(crate) fn check_read(&self, arena: &Expressions, value: &Value) -> Result<(), Failure> {
        self.validate(arena, value, None, None)
    }

    fn excludes_saved(&self, arena: &Expressions, key: ExprId, saved: ExprId, value: &Value,
        reads: Option<&crate::hash_read_facts::Facts>) -> bool
    {
        let Some(regions) = arena.heap_regions(value) else { return false };
        let required = regions.whole.writes(Types::ARRAY);
        if required.subset(self.writes(arena, saved)) { return false; }
        // The object graph schema validates every child at insertion.
        // A scalar-only saved header could never have supplied a child
        // which accepts rows, even before a destructive transformation.
        if required == Types::INSTANCE && arena.instance_refs.get(&key)
            .is_some_and(|shape| arena.object_rows.contains_key(&shape.rows))
        {
            return true;
        }
        matches!(arena.nodes.get(key.0 as usize), Some(Expr::HashReadSlot { environment_string: false, .. }))
            && reads.is_some_and(|r| r.partition_array(arena, key))
    }

    fn validate(&self, arena: &Expressions, value: &Value, reads: Option<&crate::hash_read_facts::Facts>,
        append: Option<Types>)
        -> Result<(), Failure>
    {
        let key = identity(arena, value).ok_or("unidentified Array read")?;
        for (&other, view) in &self.0 {
            if self.relation(arena, other, value).is_some() { continue; }
            // A verified store only exposes write permissions shared by
            // every possible input header. Class layout or element type
            // alone is insufficient: require evidence from the producer.
            if matches!(arena.nodes.get(other.0 as usize), Some(Expr::SavedArray(_)))
                && self.excludes_saved(arena, key, other, value, reads)
            {
                continue;
            }
            let current = &view.current;
            // Appending immediate values does not inspect existing elements.
            // Check the proposed write against each possible current view.
            // The Array operation also validates the receiver's own bounds.
            if append.is_some_and(|items| arena.heap_regions(current)
                .is_some_and(|r| r.whole.scalar_array() && r.accepts_array_push(items, None)))
            {
                continue;
            }
            // A joined reference can hold the changed header or a different
            // one. Its scalar element contract must cover either read and
            // permit only writes accepted by both. Keep the alias possible.
            // Ordered binding loads use the same bounds as loop inputs.
            // In particular, a cell can still contain its zero-trip seed.
            if matches!(arena.nodes.get(key.0 as usize), Some(
                Expr::HandlerValue { shared_heap_read: true, element: Some((_, None)), .. }
                | Expr::HashReadSlot { environment_string: true, types: Types::ARRAY, .. }
            )) && arena.heap_regions(value).zip(arena.heap_regions(current)).is_some_and(|(read, updated)| {
                let scalar = |r: &crate::heap_regions::Regions| {
                    if *r != crate::heap_regions::Regions::wide(r.whole) { return None; }
                    // Binding domains may have an unknown tail. If the
                    // elements are scalars there is no edge to that tail.
                    let mut root = crate::heap_regions::Domains::default();
                    root.levels[0] = r.whole.levels[0];
                    root.scalar_array().then_some(root)
                };
                scalar(read).zip(scalar(updated)).is_some_and(|(a, b)| a.carried(b) == a)
            }) {
                continue;
            }
            return Err("Array read may alias another header with changed contents".into());
        }
        Ok(())
    }
}

pub(crate) fn check_access(m: &Machine, value: &Value) -> Result<(), Failure> {
    m.state.array_contents.validate(&m.expressions.borrow(), value, Some(&m.iterator_hash_reads), None)
}

pub(crate) fn check_append(m: &Machine, value: &Value, args: &[Value]) -> Result<(), Failure> {
    let immediate = Types::NIL.union(Types::BOOL).union(Types::INT).union(Types::SYMBOL);
    let items = args.iter().try_fold(Types(0), |all, item|
        crate::runtime_hashes::type_with_symbol(item).map(|ty| all.union(ty)));
    m.state.array_contents.validate(&m.expressions.borrow(), value, Some(&m.iterator_hash_reads),
        items.filter(|types| types.subset(immediate)))
}

pub(crate) fn pointer(id: ExprId) -> Value { Value::Dynamic { id, types: Types::ARRAY } }

/// Follow a *proven* identity, never a class layout. In particular, two
/// instances of the same class can own different lists in the same field.
pub(crate) fn identity(arena: &Expressions, value: &Value) -> Option<ExprId> {
    let Value::Dynamic { id, types: Types::ARRAY } = value else { return None };
    let event = match arena.nodes.get(id.0 as usize)? {
        Expr::CollectionSlot { event, .. } | Expr::Snapshot { event, .. } => ExprId(*event),
        _ => *id,
    };
    Some(arena.array_headers.get(&event).copied().unwrap_or(event))
}

pub(crate) fn publish(arena: &mut Expressions, value: &Value) {
    if let Some(header) = identity(arena, value) {
        arena.array_headers.insert(header, header);
    }
}

pub(crate) fn record(arena: &mut Expressions, snapshot: &Value, source: ExprId) {
    let Value::Dynamic { id, types: Types::ARRAY } = snapshot else { return };
    if let Some(header) = identity(arena, &pointer(source)) {
        arena.array_headers.insert(*id, header);
        arena.array_headers.insert(header, header);
    }
}

/// A private allocation can change domain for the rest of the caller's
/// lifetime. A header accessible through a field must regain a compatible
/// contract before handing it back to untracked code.
#[derive(Clone, Debug)]
pub(crate) struct Header {
    key: ExprId,
    owner: Option<u64>,
    prior_writes: Types,
    pub(crate) event: u32,
}

impl Header {
    pub(crate) fn resolve(m: &Machine, receiver: &Value, array: &Value) -> Result<Self, Failure> {
        let arena = m.expressions.borrow();
        let key = identity(&arena, array).ok_or("destructive walk needs a represented Array")?;
        let owner = match receiver {
            Value::Local(id) if m.state.runtime_arrays.get(id) == Some(array)
                && !m.state.escaped_arrays.contains(id) && !arena.array_headers.contains_key(&key) => Some(*id),
            _ => None,
        };
        let event = match &arena.nodes[key.0 as usize] {
            Expr::CollectionSlot { event, .. } if *event == key.0 => *event,
            // All views of this initial object refer to one RubyState header.
            Expr::SavedArray(_) => key.0,
            Expr::Snapshot { event, value: Value::Dynamic { id, .. }, .. }
                if matches!(arena.nodes[id.0 as usize], Expr::LoadField { .. }) => *event,
            _ => return Err("destructive walk needs a stable Array address".into()),
        };
        let prior_writes = m.state.array_contents.writes(&arena, key);
        Ok(Self { key, owner, prior_writes, event })
    }

    pub(crate) fn install(&self, state: &mut State, value: Value) {
        if let Some(id) = self.owner {
            state.runtime_arrays.insert(id, value);
        } else {
            let views = &mut state.array_contents.0;
            if let Some(view) = views.get_mut(&self.key) {
                view.prior_writes = view.prior_writes.union(self.prior_writes);
                view.current = value;
            } else {
                views.insert(self.key, View { current: value, prior_writes: self.prior_writes, parameters: Default::default() });
            }
        }
    }

    pub(crate) fn bind(&self, state: &mut State, value: Value, prior_writes: Types,
        parameters: std::collections::BTreeMap<ExprId, Relation>,
    ) {
        state.array_contents.0.insert(self.key, View { current: value, prior_writes, parameters });
    }

    pub(crate) fn flatten(&self, m: &mut Machine, value: Value, leaves: Types,
        rows: Option<live::Shape>,
    ) -> Result<(), Failure> {
        if self.owner.is_some() {
            self.install(&mut m.state, value);
            return Ok(());
        }
        let base = pointer(self.key);
        let (types, shape) = {
            let arena = m.expressions.borrow();
            let types = arena.heap_regions(&base).and_then(|r| r.whole.values(Types::ARRAY));
            (types, live::root_shape(&arena, &base))
        };
        if !leaves.subset(types.unwrap_or(Types(0))) {
            self.install(&mut m.state, value);
            return Ok(());
        }
        if leaves.contains(Types::INSTANCE) {
            let actual = rows.ok_or("flattened object needs its element layout")?;
            crate::arrays::objects::tree::Schema::connect(m, shape, actual)?;
        }
        // Preserve the history of permissions on a borrowed header, even
        // when the current elements fit its original layout again.
        if matches!(m.expressions.borrow().nodes.get(self.key.0 as usize), Some(Expr::SavedArray(_))) {
            self.install(&mut m.state, value);
        } else {
            m.state.array_contents.0.remove(&self.key);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn allocate(arena: &mut Expressions) -> Value {
        let event = arena.nodes.len() as u32;
        arena.fresh(Expr::CollectionSlot { event, values: Some(Types::INT) }, Types::ARRAY)
    }

    fn capture(arena: &mut Expressions, value: &Value) -> Value {
        let event = arena.nodes.len() as u32;
        let snapshot = arena.fresh(Expr::Snapshot {
            event, value: value.clone(), frozen: false, ascii: false,
        }, Types::ARRAY);
        let Value::Dynamic { id, .. } = value else { unreachable!() };
        record(arena, &snapshot, *id);
        snapshot
    }

    #[test]
    fn writing_through_an_alias_forgets_only_the_affected_index_observations() {
        let mut arena = Expressions::default();
        let original = allocate(&mut arena);
        let captured = capture(&mut arena, &original);
        let other = allocate(&mut arena);
        let mut facts = crate::array_facts::Facts::default();
        facts.indexed_reads.insert((original.clone(), 0), Value::int(7));
        facts.indexed_reads.insert((original.clone(), -1), Value::int(9));
        facts.indexed_reads.insert((other.clone(), 0), Value::int(11));
        facts.write(&arena, &captured);
        assert_eq!(facts.indexed_reads.len(), 1);
        assert_eq!(facts.indexed_reads.get(&(other, 0)), Some(&Value::int(11)));
    }

    #[test]
    fn an_initialized_array_keeps_its_address_across_content_versions() {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let m = Machine::new(world).unwrap();
        let mut arena = m.expressions.borrow_mut();
        let base = arena.intern(Expr::SavedArray(7), Types::ARRAY);
        let other = arena.intern(Expr::SavedArray(8), Types::ARRAY);
        let fresh = allocate(&mut arena);
        let alias = capture(&mut arena, &base);
        drop(arena);

        let header = Header::resolve(&m, &alias, &alias).unwrap();
        let domain = crate::heap_regions::Regions::writable_array(Types::SYMBOL.union(Types::NIL));
        let view = crate::host_each::in_place::version(&m, header.event, domain.whole, &[]).unwrap();
        let mut branch = m.state.clone();
        header.install(&mut branch, view.clone());
        let arena = m.expressions.borrow();
        assert_ne!(view, base);
        assert_eq!(identity(&arena, &view), identity(&arena, &base));
        assert_eq!(m.state.array_contents.read(&arena, &base), &base);
        assert_eq!(branch.array_contents.read(&arena, &alias), &view);
        assert_eq!(arena.heap_regions(&view), Some(&domain));
        assert!(branch.array_contents.check_read(&arena, &other).is_ok());
        assert!(branch.array_contents.check_read(&arena, &fresh).is_ok());
        assert!(!crate::array_facts::disjoint(&arena, &view, &alias));
    }

    #[test]
    fn a_join_may_read_an_alias_only_with_compatible_writes_and_reads() {
        use crate::heap_regions::Regions;
        let mut arena = Expressions::default();
        let base = allocate(&mut arena);
        let mut state = Contents::default();
        let actual = Regions::writable_array(Types::SYMBOL.union(Types::NIL));
        arena.set_heap_regions(&base, actual.clone());
        state.0.insert(identity(&arena, &base).unwrap(), View { current: base.clone(), prior_writes: Types(0), parameters: Default::default() });
        let mut joined = |bounds: Regions| {
            let items = bounds.whole.values(Types::ARRAY).unwrap();
            let handler = arena.fresh(Expr::HandlerValue {
                event: 2, field: 0, non_ascii: None, joined_string: false, shared_heap_read: true,
                encoding: None, modes: None, element: Some((items, None)),
            }, Types::ARRAY);
            let binding = arena.fresh(Expr::HashReadSlot {
                event: 3, types: Types::ARRAY, encoding: None, environment_string: true, owned_string: false,
            }, Types::ARRAY);
            arena.set_heap_regions(&handler, bounds.clone());
            arena.set_heap_regions(&binding, bounds);
            let result = state.check_read(&arena, &handler);
            assert_eq!(result.is_ok(), state.check_read(&arena, &binding).is_ok());
            result
        };
        let alternative = Regions::writable_array(Types::BYTES);
        let safe = Regions::wide(actual.whole.carried(alternative.whole));
        assert!(joined(safe).is_ok());
        assert!(joined(Regions::shared(Types::SYMBOL.union(Types::NIL), Types(0))).is_ok());
        assert!(joined(Regions::writable_array(Types::SYMBOL)).is_err());
        assert!(joined(Regions::writable_array(Types::SYMBOL.union(Types::NIL).union(Types::BYTES))).is_err());
    }

    #[test]
    fn a_row_array_needs_a_checked_origin_and_no_prior_compatible_view() {
        use crate::heap_regions::Regions;
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "ireps": [], "objects": []
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (table, value, key) = {
            let mut arena = m.expressions.borrow_mut();
            let input = arena.intern(Expr::SavedArray(5), Types::ARRAY);
            let key = identity(&arena, &input).unwrap();
            let current = arena.fresh(Expr::SavedArray(5), Types::ARRAY);
            record(&mut arena, &current, key);
            arena.set_heap_regions(&current, Regions::writable_array(Types::SYMBOL));
            m.state.array_contents.0.insert(key, View {
                current, prior_writes: Types::INT, parameters: Default::default(),
            });
            let table = arena.fresh(Expr::Field(b"rows".to_vec()), Types::HASH);
            let value = arena.fresh(Expr::Field(b"children".to_vec()), Types::ARRAY);
            arena.set_heap_regions(&value, Regions::writable_array(Types::INSTANCE));
            (table, value, key)
        };
        assert!(check_access(&m, &value).is_err());
        live::indexed_row(&mut m, &table, &value, "Node", [("@key", Types::INT)]);
        assert!(check_access(&m, &value).is_ok());
        m.state.array_contents.0.get_mut(&key).unwrap().prior_writes = Types::INSTANCE;
        assert!(check_access(&m, &value).is_err());
    }

    #[test]
    fn partition_reads_require_evidence_from_every_previous_version() {
        use crate::{hash_read_facts::{Facts, Key}, heap_regions::Regions};

        let mut arena = Expressions::default();
        let base = arena.intern(Expr::SavedArray(9), Types::ARRAY);
        let key = identity(&arena, &base).unwrap();
        let source = arena.fresh(Expr::CollectionSlot { event: 1, values: None }, Types::HASH);
        let region = Regions::partitioned_collector();
        arena.set_heap_regions(&source, region.clone());
        let types = Types::ARRAY.union(Types::NIL);
        let read = arena.fresh(Expr::HashReadSlot {
            event: 2, types, encoding: None, environment_string: false, owned_string: false,
        }, types);
        arena.set_heap_regions(&read, region.tail());
        let Value::Dynamic { id, .. } = read else { panic!() };
        let narrowed = pointer(id);
        let mut facts = Facts::default();
        facts.observe(source, Key::Expression(Value::Symbol("key".into())), false, read);
        let mut contents = Contents::default();
        let current = arena.fresh(Expr::SavedArray(9), Types::ARRAY);
        record(&mut arena, &current, key);
        arena.set_heap_regions(&current, Regions::writable_array(Types::SYMBOL));
        contents.0.insert(key, View { current, prior_writes: Types::INT, parameters: Default::default() });
        assert!(contents.validate(&arena, &narrowed, Some(&facts), None).is_ok());
        assert!(contents.check_read(&arena, &narrowed).is_err());
        // The table could have retained this same Array while its write
        // permissions were broader. Its current type alone proves nothing.
        contents.0.get_mut(&key).unwrap().prior_writes = Types::OPTIONAL_BYTES;
        assert!(contents.validate(&arena, &narrowed, Some(&facts), None).is_err());
    }

    #[test]
    fn a_view_has_its_own_domain_but_keeps_the_header_on_one_path() {
        let mut arena = Expressions::default();
        let base = allocate(&mut arena);
        let alias = capture(&mut arena, &base);
        let alias_again = capture(&mut arena, &alias);
        let replacement = allocate(&mut arena);
        let key = identity(&arena, &base).unwrap();
        let view = arena.fresh(Expr::CollectionSlot {
            event: key.0, values: Some(Types::BYTES),
        }, Types::ARRAY);
        let original = Contents::default();
        let mut branch = original.clone();
        branch.0.insert(key, View { current: view.clone(), prior_writes: Types(0), parameters: Default::default() });
        assert_eq!(branch.read(&arena, &alias_again), &view);
        assert_eq!(original.read(&arena, &alias), &alias);
        assert_eq!(branch.read(&arena, &replacement), &replacement);
        assert!(!crate::array_facts::disjoint(&arena, &alias, &view));
        assert!(crate::array_facts::disjoint(&arena, &replacement, &view));
        assert_eq!(crate::array_facts::allocation(&arena, &view), None);
        let unknown = arena.fresh(Expr::HeapParameter { values: Types::INT }, Types::ARRAY);
        assert!(branch.check_read(&arena, &unknown).is_err());
        assert!(branch.check_read(&arena, &alias).is_ok());
        assert!(branch.check_read(&arena, &replacement).is_ok());
    }
}
