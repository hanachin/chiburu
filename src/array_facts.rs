//! Ordered observations of shared Array headers. A shallow copy has its own
//! header even when both Arrays contain the same mutable objects.
use crate::{
    argument_writes::{Family, Writes},
    expr::{Expr, Expressions, Types},
    hash_iteration_effects::Root,
    heap_regions::Regions,
    integer_limits::IntegerDomain,
    ids::ExprId,
    recursive_methods::Function,
    runtime_hashes::Allocation,
    value::Value,
};
use im_rc::HashMap;
use std::{collections::{BTreeMap, BTreeSet}, rc::Rc};

// A returned summary describes the keys at the instant of return. In the
// caller keep a handle in the ordered Hash facts, where alias writes can
// invalidate it even when the containing Array is a shallow copy.
#[derive(Clone, Debug, PartialEq, Eq)]
enum ChildHash {
    Returned(crate::hash_read_facts::Keys),
    Live(Value),
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum HashOrigin {
    // The activation or one of its callees allocates this child on each exit.
    Fresh,
    // Summary slots use argument positions. Caller facts use expression identities.
    Argument(usize),
    Pointer(ExprId),
    Live(Rc<BTreeSet<Root>>),
}

/// Immutable scalar observations about the current contents of one Array.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Shape {
    length: usize,
    integers: Vec<(usize, IntegerDomain)>,
    hashes: BTreeMap<usize, ChildHash>,
    hash_origins: BTreeMap<usize, HashOrigin>,
}

impl Shape {
    pub(crate) fn scalar_only(&self) -> bool {
        self.hashes.is_empty() && self.hash_origins.is_empty()
    }

    fn from_items(arena: &Expressions, items: &[Value], allocations: &[Allocation]) -> Self {
        let integers = items.iter().take(crate::heap_regions::INDEX_LIMIT).enumerate()
            .filter(|(_, value)| crate::expr::types(value) == Some(Types::INT))
            .filter_map(|(index, value)| Some((index, arena.binding_integer_domain(value)?)))
            .collect();
        let mut hashes = BTreeMap::new();
        let mut hash_origins = BTreeMap::new();
        for (index, item) in items.iter().take(crate::heap_regions::INDEX_LIMIT).enumerate() {
            let Value::Dynamic { id, types: Types::HASH } = item else { continue };
            let allocation = allocations.iter().find(|allocation| matches!(allocation,
                Allocation::Hash { event, .. } | Allocation::HashCopy { event, .. } if *event == id.0));
            let Some(allocation) = allocation else {
                hash_origins.insert(index, HashOrigin::Pointer(*id));
                continue;
            };
            hash_origins.insert(index, HashOrigin::Fresh);
            let Allocation::Hash { pairs, .. } = allocation else { continue };
            if pairs.len() > crate::hash_read_facts::Facts::KEY_LIMIT { continue; }
            let keys = pairs.iter().map(|pair| {
                let Value::Dynamic { id, .. } = pair else { return None };
                let Expr::ArrayLiteral { items } = arena.nodes.get(id.0 as usize)? else { return None };
                let [key, _] = items.as_slice() else { return None };
                crate::native_postconditions::Key::from_value(arena, key)
            }).collect::<Option<_>>();
            if let Some(keys) = keys {
                hashes.insert(index, ChildHash::Returned(keys));
            }
        }
        Self { length: items.len(), integers, hashes, hash_origins }
    }

    fn integer(&self, index: usize) -> Option<IntegerDomain> {
        self.integers.iter().find(|(slot, _)| *slot == index).map(|(_, domain)| *domain)
    }

    // On every incoming path the slot must be present and hold an integer.
    pub(crate) fn join(&self, other: &Self) -> Option<Self> {
        if self.length != other.length { return None; }
        let integers = self.integers.iter().filter_map(|(index, left)|
            Some((*index, left.union(other.integer(*index)?)))).collect();
        let hashes = self.hashes.iter().filter_map(|(index, left)| {
            let right = other.hashes.get(index)?;
            let joined = match (left, right) {
                (ChildHash::Returned(a), ChildHash::Returned(b)) => {
                    let keys = a.clone().union(b.clone());
                    if keys.len() > crate::hash_read_facts::Facts::KEY_LIMIT { return None; }
                    ChildHash::Returned(keys)
                }
                _ if left == right => left.clone(),
                _ => return None,
            };
            Some((*index, joined))
        }).collect();
        let hash_origins = self.hash_origins.iter().filter_map(|(index, left)| {
            let right = other.hash_origins.get(index)?;
            match (left, right) {
                _ if left == right => Some((*index, left.clone())),
                (HashOrigin::Live(left), HashOrigin::Live(right)) => {
                    let origins: BTreeSet<_> = left.union(right).copied().collect();
                    (origins.len() <= crate::heap_regions::INDEX_LIMIT)
                        .then(|| (*index, HashOrigin::Live(Rc::new(origins))))
                }
                _ => None,
            }
        }).collect();
        Some(Self { length: self.length, integers, hashes, hash_origins })
    }

    pub(crate) fn after_append(mut self, count: usize) -> Self {
        self.length += count;
        self
    }

    pub(crate) fn after_remove(mut self, first: bool) -> Self {
        if first {
            self.integers.retain_mut(|(index, _)| {
                if *index == 0 { return false; }
                *index -= 1;
                true
            });
        } else {
            self.integers.retain(|(index, _)| index + 1 < self.length);
        }
        self.hashes = self.hashes.into_iter().filter_map(|(index, hash)| {
            let next = if first { index.checked_sub(1)? } else { index };
            (next + 1 < self.length).then_some((next, hash))
        }).collect();
        self.hash_origins = self.hash_origins.into_iter().filter_map(|(index, origin)| {
            let next = if first { index.checked_sub(1)? } else { index };
            (next + 1 < self.length).then_some((next, origin))
        }).collect();
        self.length = self.length.saturating_sub(1);
        self
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Facts {
    pub(crate) fields: crate::arrays::objects::field_versions::Versions,
    // A stable index denotes the same object until a possible write.
    // The -1 entry also serves Array#last and an immediately preceding push.
    pub(crate) indexed_reads: HashMap<(Value, i64), Value>,
    pub(crate) positions: HashMap<Value, Regions>,
    shapes: HashMap<Value, Shape>,
}

// Shared Array collection slots are allocated by Array, SplitArray or
// ArrayCopy. Loaded children and call results do not carry this proof.
pub(crate) fn allocation(arena: &Expressions, value: &Value) -> Option<u32> {
    let Value::Dynamic { id, types: Types::ARRAY } = value else { return None };
    match arena.nodes.get(id.0 as usize)? {
        Expr::CollectionSlot { event, .. } if *event == id.0 => Some(*event),
        _ => None,
    }
}

pub(crate) fn disjoint(arena: &Expressions, value: &Value, target: &Value) -> bool {
    let (Value::Dynamic { id: read, .. }, Value::Dynamic { id: write, .. }) = (value, target)
        else { return false };
    // A captured field read or a different element contract can have a
    // different expression id while denoting the very same allocation.
    // This does not make the later expression a fresh allocation.
    let origin = |v: &Value| {
        let id = crate::array_contents::identity(arena, v)?;
        // Snapshot identities and fresh allocation events have separate
        // namespaces. A view remains tied to its original allocation.
        match arena.nodes.get(id.0 as usize)? {
            Expr::SavedArray(saved) => Some((true, *saved)),
            _ => allocation(arena, &crate::array_contents::pointer(id)).map(|event| (false, u64::from(event))),
        }
    };
    origin(value).zip(origin(target)).is_some_and(|(a, b)| a != b)
        || arena.array_copy_sources.get(read) == Some(write)
        || arena.array_copy_sources.get(write) == Some(read)
}

pub(crate) fn returned_shape(
    completion: &crate::machine::Completion, arena: &Expressions, facts: &Facts,
    hashes: &crate::hash_read_facts::Facts, allocations: &[Allocation], first_expression: usize, parameters: &[ExprId],
) -> Option<Shape> {
    use crate::machine::Completion;
    let value = match completion {
        Completion::Return(value) => value,
        Completion::Control(Value::Transfer { value, .. }) => value.as_ref(),
        _ => return None,
    };
    let mut shape = facts.summary(value, hashes).or_else(|| {
        let event = allocation(arena, value)?;
        allocations.iter().find_map(|a| match a {
            Allocation::Array { event: target, items, .. } if *target == event =>
                Some(Shape::from_items(arena, items, allocations)),
            _ => None,
        })
    })?;
    shape.hash_origins.retain(|_, origin| {
        match origin {
            HashOrigin::Fresh => true,
            HashOrigin::Pointer(id) => {
                let Some(slot) = parameters.iter().position(|parameter| parameter == id) else { return false };
                *origin = HashOrigin::Argument(slot);
                true
            }
            HashOrigin::Live(roots) if roots.iter().all(|root| match root {
                Root::Allocation(event) | Root::NativeReturn(event) => *event as usize >= first_expression,
                Root::Collector(_) | Root::Decoded => false,
            }) => {
                *origin = HashOrigin::Fresh;
                true
            }
            _ => false,
        }
    });
    Some(shape)
}

impl Facts {
    pub(crate) fn forget_elements(&mut self) {
        self.fields.forget_members();
        *self = Self { fields: std::mem::take(&mut self.fields), ..Self::default() };
    }

    // A native result can be Array | nil until a branch refines its tag.
    // Both views of an Array describe the same runtime header.
    fn array_key(value: &Value) -> Option<Value> {
        let Value::Dynamic { id, types } = value else { return None };
        types.contains(Types::ARRAY).then_some(Value::Dynamic { id: *id, types: Types::ARRAY })
    }

    pub(crate) fn length(&self, value: &Value) -> Option<usize> {
        Some(self.shape(value)?.length)
    }

    pub(crate) fn shape(&self, value: &Value) -> Option<&Shape> {
        self.shapes.get(&Self::array_key(value)?)
    }

    pub(crate) fn integer(&self, value: &Value, index: usize) -> Option<IntegerDomain> {
        self.shape(value)?.integer(index)
    }

    pub(crate) fn summary(&self, value: &Value, hashes: &crate::hash_read_facts::Facts) -> Option<Shape> {
        let mut shape = self.shape(value)?.clone();
        shape.hashes.retain(|_, field| {
            let ChildHash::Live(handle) = field else { return false };
            let Some(keys) = hashes.bound(handle) else { return false };
            *field = ChildHash::Returned(keys.clone());
            true
        });
        Some(shape)
    }

    pub(crate) fn install_return(&mut self, value: &Value, mut shape: Shape, hashes: &mut crate::hash_read_facts::Facts) {
        for (&index, field) in &mut shape.hashes {
            if let ChildHash::Returned(keys) = field {
                let handle = Value::Record("array element key bound".into(),
                    vec![value.clone(), Value::int(index as i64)].into());
                hashes.set_bound(handle.clone(), keys.clone());
                *field = ChildHash::Live(handle);
            }
        }
        self.set_shape(value, shape);
    }

    pub(crate) fn install_native_return(
        &mut self, value: &Value, mut shape: Shape, event: u32, arguments: &[Value], allocations: &[Allocation],
        hashes: &mut crate::hash_read_facts::Facts,
    ) {
        // Different children returned by this call can still alias each other.
        let root = Rc::new(BTreeSet::from([Root::NativeReturn(event)]));
        shape.hash_origins.retain(|_, origin| {
            *origin = match origin {
                HashOrigin::Fresh => HashOrigin::Live(root.clone()),
                HashOrigin::Argument(slot) => {
                    let Some(Value::Dynamic { id, .. }) = arguments.get(*slot) else { return false };
                    if allocations.iter().any(|a| matches!(a, Allocation::Hash { event, .. } |
                        Allocation::HashCopy { event, .. } if *event == id.0)) {
                        HashOrigin::Live(Rc::new(BTreeSet::from([Root::Allocation(id.0)])))
                    } else {
                        HashOrigin::Pointer(*id)
                    }
                }
                _ => return false,
            };
            true
        });
        self.install_return(value, shape, hashes);
    }

    pub(crate) fn note_array_allocation(
        &mut self, arena: &Expressions, array: &Value, items: &[Value], allocations: &[Allocation],
        hashes: &mut crate::hash_read_facts::Facts,
    ) {
        let mut shape = Shape::from_items(arena, items, allocations);
        if shape.hash_origins.is_empty() { return; }
        for (&index, origin) in &mut shape.hash_origins {
            if *origin != HashOrigin::Fresh { continue; }
            let Value::Dynamic { id, .. } = &items[index] else { unreachable!() };
            *origin = HashOrigin::Live(Rc::new(BTreeSet::from([Root::Allocation(id.0)])));
        }
        self.install_return(array, shape, hashes);
    }

    pub(crate) fn note_hash_read(
        &self, arena: &mut Expressions, array: &Value, index: usize, result: &Value,
    ) {
        let Some(HashOrigin::Live(origins)) = self.shape(array)
            .and_then(|shape| shape.hash_origins.get(&index)) else { return };
        if let Value::Dynamic { id, types } = result {
            if types.contains(Types::HASH) {
                arena.array_child_hash_origins.insert(*id, origins.clone());
            }
        }
    }

    pub(crate) fn child_keys(&self, array: &Value, index: usize, hashes: &crate::hash_read_facts::Facts)
        -> Option<crate::hash_read_facts::Keys> {
        let ChildHash::Live(handle) = self.shape(array)?.hashes.get(&index)? else { return None };
        hashes.bound(handle).cloned()
    }

    // Promotion can allocate a collector before entering a loop whose
    // reachable body never appends. Its layout may allow many elements,
    // but the next iterator cannot observe even one. Check every edge
    // before exporting this fact to all exits, including early returns.
    pub(crate) fn empty_collectors(&mut self, before: &[crate::runtime_hashes::Action], body: &crate::plan::ArrayEach) {
        use crate::{plan::EachNode, runtime_hashes::Action};
        if before.is_empty() || body.source_loop_initial().is_none() { return; }
        let can_fill = |a: &Action| matches!(a, Action::NativeCall { .. } | Action::PushArray { .. }
            | Action::ConcatArray { .. } | Action::EditArray { .. });
        if before.iter().any(can_fill) { return; }
        let mut may_write = false;
        body.walk_nodes(&mut |node| match node {
            EachNode::Hash { action, .. } => may_write |= can_fill(action),
            EachNode::Loop { iteration, .. } => may_write |= iteration.in_place.is_some(),
            _ => {}
        });
        if may_write { return; }
        for action in before {
            let Action::Materialize { allocations } = action else { continue };
            for allocation in allocations {
                let Allocation::Array { event, items, .. } = allocation else { continue };
                if items.is_empty() {
                    self.set_shape(&Value::Dynamic { id: ExprId(*event), types: Types::ARRAY }, Shape::default());
                }
            }
        }
    }

    pub(crate) fn set_shape(&mut self, value: &Value, shape: Shape) {
        if let Some(key) = Self::array_key(value) { self.shapes.insert(key, shape); }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.indexed_reads.is_empty() && self.positions.is_empty() && self.shapes.is_empty() && self.fields.is_empty()
    }

    pub(crate) fn write(&mut self, arena: &Expressions, target: &Value) {
        if self.is_empty() { return; }
        self.fields.forget_members();
        let disjoint = |value: &Value| disjoint(arena, value, target);
        self.indexed_reads.retain(|(array, _), _| disjoint(array));
        self.positions.retain(|value, _| disjoint(value));
        self.shapes.retain(|value, _| disjoint(value));
    }

    /// Only incoming observations that survive every normal exit are available
    /// on the shared continuation. Exceptional exits retain their own machine.
    pub(crate) fn intersect(&mut self, other: &Self) {
        self.fields.intersect(&other.fields);
        if !self.indexed_reads.ptr_eq(&other.indexed_reads) {
            self.indexed_reads.retain(|value, fact| other.indexed_reads.get(value) == Some(fact));
        }
        if !self.positions.ptr_eq(&other.positions) {
            self.positions.retain(|value, fact| other.positions.get(value) == Some(fact));
        }
        if !self.shapes.ptr_eq(&other.shapes) {
            let mut merged = HashMap::new();
            for (value, shape) in &self.shapes {
                if let Some(joined) = other.shapes.get(value).and_then(|other| shape.join(other)) {
                    merged.insert(value.clone(), joined);
                }
            }
            self.shapes = merged;
        }
    }
}

pub(crate) fn after_native_call(
    facts: &mut Facts, arena: &Expressions, functions: &[Function], root: usize, arguments: &[Value], stores_fields: bool,
) {
    if facts.is_empty() { return; }
    if stores_fields { facts.fields = Default::default(); }
    if let Some(written) = Writes::collect(functions, root, arguments.len(), Family::Array) {
        for slot in written {
            facts.write(arena, &arguments[slot]);
        }
    } else {
        facts.forget_elements();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn array(arena: &mut Expressions) -> Value {
        let event = arena.nodes.len() as u32;
        arena.fresh(Expr::CollectionSlot { event, values: Some(Types::INT) }, Types::ARRAY)
    }

    fn observe(facts: &mut Facts, value: &Value) {
        facts.set_shape(value, Shape { length: 3, ..Shape::default() });
        facts.indexed_reads.insert((value.clone(), -1), Value::int(9));
        facts.positions.insert(value.clone(), Regions::shared(Types::INT, Types::NIL));
    }

    fn check(facts: &Facts, value: &Value, present: bool) {
        assert_eq!(facts.shapes.contains_key(value), present);
        assert_eq!(facts.positions.contains_key(value), present);
        assert_eq!(facts.indexed_reads.contains_key(&(value.clone(), -1)), present);
    }

    #[test]
    fn empty_promoted_arrays_skip_the_consumer_only_if_no_edge_can_fill_them() {
        use crate::{ids::NodeId, plan::{ArrayEach, EachNode}, runtime_hashes::Action};
        let mut arena = Expressions::default();
        let collector = array(&mut arena);
        let Value::Dynamic { id, .. } = collector else { unreachable!() };
        let before = [Action::Materialize { allocations: vec![Allocation::Array {
            event: id.0, items: vec![], frozen: false,
        }] }];
        let mut body = ArrayEach {
            array: Value::Record("while initial registers".into(), vec![].into()),
            hash_input: false, shared_array_input: false, reverse: false,
            in_place: None, indexed: false, input_start: None, hash: None, collect: false,
            shared_output: false, parameter: ExprId(1), root: NodeId(0),
            nodes: vec![EachNode::Stop { index: 0, value: None, append: None, cursor: None }],
        };
        let length = |body: &ArrayEach| {
            let mut facts = Facts::default();
            facts.empty_collectors(&before, body);
            facts.length(&collector)
        };
        assert_eq!(length(&body), Some(0));
        let alias = arena.fresh(Expr::HeapParameter { values: Types::INT }, Types::ARRAY);
        body.nodes.push(EachNode::Hash { action: Rc::new(Action::PushArray {
            array: alias, items: vec![Value::int(1)], allocations: vec![],
        }), next: NodeId(0) });
        body.nodes.push(EachNode::Branch { test: Value::Nil, yes: NodeId(0), no: NodeId(1) });
        body.root = NodeId(2);
        assert_eq!(length(&body), None);
    }

    #[test]
    fn only_proven_disjoint_headers_survive_a_write() {
        let mut arena = Expressions::default();
        let source = arena.fresh(Expr::HeapParameter { values: Types::INT }, Types::ARRAY);
        let other = array(&mut arena);
        let copy = array(&mut arena);
        let (Value::Dynamic { id, .. }, Value::Dynamic { id: original, .. }) = (&copy, &source) else { unreachable!() };
        arena.array_copy_sources.insert(*id, *original);
        let mut entry = Facts::default();
        for value in [&source, &other, &copy] { observe(&mut entry, value); }

        let mut through_copy = entry.clone();
        through_copy.write(&arena, &copy);
        check(&through_copy, &source, true);
        check(&through_copy, &other, true);
        check(&through_copy, &copy, false);

        let mut through_source = entry.clone();
        through_source.write(&arena, &source);
        check(&through_source, &source, false);
        check(&through_source, &copy, true);
        let unknown = arena.fresh(Expr::HeapParameter { values: Types::ARRAY }, Types::ARRAY);
        through_source.write(&arena, &unknown);
        assert!(through_source.is_empty());
    }

    #[test]
    fn array_length_survives_narrowing_the_native_result_tag() {
        let mut arena = Expressions::default();
        let value = array(&mut arena);
        let Value::Dynamic { id, .. } = value else { unreachable!() };
        let union = Value::Dynamic { id, types: Types::NIL.union(Types::ARRAY) };
        let mut facts = Facts::default();
        facts.set_shape(&union, Shape { length: 3, ..Shape::default() });
        assert_eq!(facts.length(&value), Some(3));
        facts.write(&arena, &value);
        assert_eq!(facts.length(&union), None);
    }

    #[test]
    fn normal_join_keeps_only_identical_observations() {
        let mut arena = Expressions::default();
        let a = array(&mut arena);
        let b = array(&mut arena);
        let mut entry = Facts::default();
        for v in [&a, &b] { observe(&mut entry, v); }
        let mut modified = entry.clone();
        modified.write(&arena, &a);
        modified.set_shape(&a, Shape { length: 1, ..Shape::default() });
        entry.intersect(&modified);
        check(&entry, &a, false);
        check(&entry, &b, true);
    }

    #[test]
    fn hash_keys_follow_shallow_copies_and_expire_after_an_unknown_alias_store() {
        use crate::{hash_read_facts, native_postconditions::Key};
        let mut arena = Expressions::default();
        let original = array(&mut arena);
        let copy = array(&mut arena);
        let keys = [Key::Bytes(b"a".to_vec())].into_iter().collect();
        let shape = Shape {
            length: 2, hashes: [(1, ChildHash::Returned(keys))].into_iter().collect(), ..Shape::default()
        };
        let mut facts = Facts::default();
        let mut hashes = hash_read_facts::Facts::default();
        facts.install_return(&original, shape, &mut hashes);
        facts.set_shape(&copy, facts.shape(&original).unwrap().clone().after_remove(true));
        assert_eq!(facts.child_keys(&copy, 0, &hashes), facts.child_keys(&original, 1, &hashes));
        let alias = Value::text("alias");
        hashes.edit(alias.clone(), hash_read_facts::Key::Literal(Key::Bytes(b"b".to_vec())), Value::Nil, true);
        assert_eq!(facts.child_keys(&copy, 0, &hashes).unwrap().len(), 2);
        hashes.edit(alias.clone(), hash_read_facts::Key::Expression(alias), Value::Nil, true);
        assert!(facts.child_keys(&copy, 0, &hashes).is_none());
        assert!(facts.summary(&original, &hashes).unwrap().hashes.is_empty());
    }

    #[test]
    fn forwarding_exports_only_hashes_allocated_during_the_activation() {
        use crate::{hash_read_facts, machine::Completion};
        let mut arena = Expressions::default();
        let array = array(&mut arena);
        let shape = Shape {
            length: 1, hash_origins: [(0, HashOrigin::Fresh)].into_iter().collect(),
            ..Shape::default()
        };
        let mut facts = Facts::default();
        let mut hashes = hash_read_facts::Facts::default();
        facts.install_native_return(&array, shape, 10, &[], &[], &mut hashes);
        let ret = Completion::Return(array);
        let local = returned_shape(&ret, &arena, &facts, &hashes, &[], 10, &[]).unwrap();
        assert_eq!(local.hash_origins.get(&0), Some(&HashOrigin::Fresh));
        let borrowed = returned_shape(&ret, &arena, &facts, &hashes, &[], 11, &[]).unwrap();
        assert!(borrowed.hash_origins.is_empty());
        assert!(local.join(&borrowed).unwrap().hash_origins.is_empty());
    }

    #[test]
    fn returned_hash_argument_keeps_its_callers_identity() {
        use crate::{hash_read_facts, machine::Completion};
        let mut arena = Expressions::default();
        let formal = arena.fresh(Expr::HeapParameter { values: Types::BYTES }, Types::HASH);
        let Value::Dynamic { id: formal_id, .. } = formal else { unreachable!() };
        let tuple = array(&mut arena);
        let event = allocation(&arena, &tuple).unwrap();
        let allocation = Allocation::Array { event, items: vec![formal], frozen: false };
        let returned = Completion::Return(tuple.clone());
        let thrown = Completion::Control(Value::Transfer { kind: "throw".into(),
            target: Box::new(Value::Symbol("stop".into())), value: Box::new(tuple.clone()) });
        let mut facts = Facts::default();
        let mut hashes = hash_read_facts::Facts::default();
        let shape = |exit, slots: &[ExprId]| returned_shape(exit, &arena, &facts, &hashes,
            std::slice::from_ref(&allocation), 0, slots).unwrap();
        let summary = shape(&returned, &[formal_id]);
        assert_eq!(summary, shape(&thrown, &[formal_id]));
        assert_eq!(summary.hash_origins.get(&0), Some(&HashOrigin::Argument(0)));
        assert!(summary.join(&shape(&returned, &[])).unwrap().hash_origins.is_empty());

        // A caller can forward its own argument again, in another position.
        let caller = arena.fresh(Expr::HeapParameter { values: Types::BYTES }, Types::HASH);
        let Value::Dynamic { id: caller_id, .. } = caller else { unreachable!() };
        facts.install_native_return(&tuple, summary, 100, &[caller], &[], &mut hashes);
        let forwarded = returned_shape(&returned, &arena, &facts, &hashes, &[], 0,
            &[formal_id, caller_id]).unwrap();
        assert_eq!(forwarded.hash_origins.get(&0), Some(&HashOrigin::Argument(1)));
        // Two invocations on the same Hash preserve the very same allocation.
        let event = arena.nodes.len() as u32;
        let hash = arena.fresh(Expr::CollectionSlot { event, values: None }, Types::HASH);
        let allocation = Allocation::Hash { event, pairs: vec![], types: Types::HASH, frozen: false };
        for call in [101, 102] {
            facts.install_native_return(&tuple, forwarded.clone(), call, &[Value::Nil, hash.clone()],
                std::slice::from_ref(&allocation), &mut hashes);
            let child = &facts.shape(&tuple).unwrap().hash_origins[&0];
            assert_eq!(child, &HashOrigin::Live(Rc::new(BTreeSet::from([Root::Allocation(event)]))));
        }
        facts.write(&arena, &tuple);
        assert!(facts.shape(&tuple).is_none());
    }

    #[test]
    fn tuple_join_preserves_integer_choices_at_matching_positions() {
        let mut arena = Expressions::default();
        let a = Shape::from_items(&arena, &[Value::int(201), Value::text("a"), Value::int(31)], &[]);
        let b = Shape::from_items(&arena, &[Value::int(404), Value::int(7), Value::int(47)], &[]);
        let joined = a.join(&b).unwrap();
        assert!(joined.integer(1).is_none());
        let read = arena.fresh(Expr::HeapParameter { values: Types::INT }, Types::INT);
        let first = joined.integer(0).unwrap().annotate(&mut arena, read, Types::INT);
        assert_eq!(arena.compare_integers(crate::expr::PureOp::Equal, &first, &Value::int(304)), Some(false));
        assert_eq!(arena.compare_integers(crate::expr::PureOp::Equal, &first, &Value::int(201)), None);
        let shorter = joined.clone().after_remove(true);
        assert!(shorter.integer(0).is_none());
        assert_eq!(shorter.integer(1), joined.integer(2));
        assert!(joined.join(&shorter).is_none());
        assert!(shorter.after_remove(false).integer(1).is_none());
    }

}
