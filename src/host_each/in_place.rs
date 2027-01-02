//! A forward destructive walk has two disjoint intervals. Only the suffix
//! supplies block arguments. A normal return commits one slot to the prefix;
//! a stop observes the prefix and suffix together, before the current store.
//! Versions name the same header event. They do not allocate Ruby arrays.
use super::*;
use crate::{
    arrays::objects::tree::Schema,
    heap_regions::{Domains, Regions, COLLECTIONS},
    runtime_hashes::{self, Allocation},
};

#[derive(Clone, Debug)]
pub(crate) struct Versions {
    pub header: crate::array_contents::Header,
    pub complete: Value,
    pub interrupted: Value,
}

#[derive(Default)]
pub(super) struct Stores {
    output: Domains,
    rows: Vec<live::Shape>,
    changed: bool,
    first: usize,
}

impl Stores {
    pub(super) fn new(first: usize) -> Self {
        Self { first, ..Default::default() }
    }

    /// Resolve the result in the block's exit state, before projecting away
    /// its private locals. A returned collector already has a live header.
    pub(super) fn commit(&mut self, m: &mut Machine, entry: &State, exit: &State, array: &Value,
        input: Types, value: Value, transfer: &mut Option<Action>,
    ) -> R<Value> {
        let value = match value {
            Value::Local(id) if exit.runtime_arrays.contains_key(&id) => exit.runtime_arrays[&id].clone(),
            Value::Local(id) if id >= entry.next_id => {
                let object = exit.object(&Value::Local(id))?;
                if object.class != "Array" || object.kind != "Array" || !object.ivars.is_empty()
                    || !object.site.is_empty() || exit.escaped_arrays.contains(&id) || exit.frozen.contains(&id)
                    || transfer.is_some() {
                    return Err("map! needs an independently represented result".into());
                }
                let mut types = Types(0);
                let mut items = Vec::new();
                for item in &object.data {
                    let item = exit.resolve_alias(item).clone();
                    let ty = runtime_hashes::type_with_symbol(&item)
                        .filter(|ty| !ty.contains(COLLECTIONS)).ok_or("map! nested literal needs represented leaves")?;
                    types = types.union(ty);
                    heap_strings::store_with(m, exit, Slot::Array, &item);
                    if let Some(shape) = live::shape(&m.expressions.borrow(), &item) { self.rows.push(shape); }
                    items.push(item);
                }
                let (event, slot) = runtime_hashes::collection_slot(m, Types::ARRAY, Some(types));
                m.expressions.borrow_mut().set_heap_regions(&slot, Regions::writable_array(types));
                *transfer = Some(Action::Materialize { allocations: vec![Allocation::Array { event, items, frozen: false }] });
                slot
            }
            other => other,
        };
        let types = runtime_hashes::type_with_symbol(&value).ok_or("shared Array map! needs represented items")?;
        let arena = m.expressions.borrow();
        let nested = arena.heap_regions(&value);
        self.changed |= !types.subset(input) || arena.heap_regions(array).is_some_and(|r| !r.accepts_array_push(types, nested));
        let mut domain = Regions::writable_array(types).whole;
        if types.contains(COLLECTIONS) {
            // A block-local allocation cannot already contain its parent,
            // and is represented by a mutable header, not a tuple or view.
            if crate::array_facts::allocation(&arena, &value).is_none_or(|id| (id as usize) < self.first) {
                return Err("map! needs a fresh child Array".into());
            }
            let child = nested.ok_or("map! needs a known child collection")?;
            if types != Types::ARRAY || child.whole.next() != Domains::default()
                || child.whole.values(Types::ARRAY).is_some_and(|ty| ty.contains(COLLECTIONS)) {
                return Err("map! needs a finite child shape".into());
            }
            domain.levels[1] = child.whole.levels[0];
            // Do not authorize insertion of other containers or widening
            // through a reference to an already published child.
            domain.levels[0].array_writes = 0;
        }
        if let Value::Dynamic { id, .. } = &value {
            let shape = arena.instance_refs.get(id).copied()
                .or_else(|| arena.object_rows.contains_key(id).then(|| live::root_shape(&arena, &value)));
            if let Some(shape) = shape {
                self.changed |= !matches!(array, Value::Dynamic { .. })
                    || live::root_shape(&arena, array) != shape;
                self.rows.push(shape);
            } else if types.contains(Types::INSTANCE) {
                return Err("map! needs a known element class".into());
            }
        }
        self.output = self.output.union(domain);
        drop(arena);
        heap_strings::store_with(m, exit, Slot::Array, &value);
        Ok(value)
    }

    pub(super) fn finish(mut self, m: &Machine, receiver: &Value, array: &Value, input: Types,
        stops: bool, nodes: &[EachNode],
    ) -> R<Option<Versions>> {
        if !self.changed { return Ok(None); }
        let header = crate::array_contents::Header::resolve(m, receiver, array)?;
        let event = header.event;
        let arena = m.expressions.borrow();
        // Pure collection operations can read an entire stack without an
        // ArrayAt action. They must obey the same condition as ordered reads.
        if arena.nodes[self.first..].iter().any(|node| matches!(node,
            Expr::SharedArrayContents { array: source, .. } if !crate::array_facts::disjoint(&arena, array, source)))
            || observes_prefix(&arena, array, nodes)
        {
            return Err("map! reads a partially transformed Array with a changing element type".into());
        }
        let original = arena.heap_regions(array).map_or_else(|| Regions::writable_array(input).whole, |r| r.whole);
        if input.contains(COLLECTIONS) && stops {
            return Err("map! cannot combine an unknown child with an interrupted walk".into());
        }
        let old_shape = input.contains(Types::INSTANCE).then(|| live::root_shape(&arena, array));
        drop(arena);
        // All exits of a completed map! contribute elements to ONE
        // header. A scalar value from any of them fits its new layout.
        // Joining different headers, or a possibly untouched suffix,
        // must still intersect the permissions of the alternatives.
        let mut output = self.output;
        if output.scalar_array() {
            output.levels[0].array_writes = output.levels[0].arrays;
        }
        let complete = version(m, event, output, &self.rows)?;
        let interrupted = if stops {
            self.rows.extend(old_shape);
            version(m, event, self.output.union(original), &self.rows)?
        } else { complete.clone() };
        Ok(Some(Versions { header, complete, interrupted }))
    }
}

pub(crate) fn version(m: &Machine, event: u32, domain: Domains, rows: &[live::Shape]) -> R<Value> {
    let mut arena = m.expressions.borrow_mut();
    let values = domain.values(Types::ARRAY);
    let array = if let Expr::SavedArray(saved) = arena.nodes[event as usize] {
        // A snapshot header lives at a request-owned address. Its expression
        // index is not an allocation event in this function's local frame.
        let view = arena.fresh(Expr::SavedArray(saved), Types::ARRAY);
        crate::array_contents::record(&mut arena, &view, crate::ids::ExprId(event));
        view
    } else {
        arena.fresh(Expr::CollectionSlot { event, values }, Types::ARRAY)
    };
    arena.set_heap_regions(&array, Regions::wide(domain));
    Schema::bind_join(&mut arena, &array, rows)?;
    Ok(array)
}

/// A copy made during a walk may retain the stack at any intermediate
/// position. In that case the ordinary persistent update is still required.
fn copies(action: &Action, aliases: impl Fn(&Value) -> bool) -> bool {
    let allocations = match action {
        Action::NativeCall { .. } => return true,
        Action::Copy { types, hash, .. } => return types.contains(Types::ARRAY) && aliases(hash),
        Action::Materialize { allocations } | Action::FreshCollection { allocations }
        | Action::WriteBinding { allocations, .. } | Action::ExceptionCause { allocations, .. }
        | Action::Merge { allocations, .. } | Action::Write { allocations, .. }
        | Action::PushArray { allocations, .. } | Action::StoreField { allocations, .. } => allocations,
        _ => return false,
    };
    allocations.iter().any(|a| matches!(a, Allocation::ArrayCopy { source, .. } if aliases(source)))
}

pub(crate) fn private_slots(iteration: &ArrayEach) -> bool {
    if iteration.in_place.is_none() { return false; }
    let mut private = true;
    iteration.walk_nodes(&mut |node| {
        if let EachNode::Hash { action, .. } = node {
            private &= !copies(action, |_| true);
        }
    });
    private
}

// Only the iterator's own element load is known to visit the original
// suffix. A second read through an alias could observe a committed slot.
fn observes_prefix(arena: &expr::Expressions, array: &Value, nodes: &[EachNode]) -> bool {
    let alias = |v: &Value| expr::types(v).is_some_and(|ty| ty.contains(Types::ARRAY))
        && !crate::array_facts::disjoint(arena, array, v);
    nodes.iter().any(|node| match node {
        EachNode::Loop { iteration, .. } =>
            alias(&iteration.array) || observes_prefix(arena, array, &iteration.nodes),
        EachNode::Hash { action, .. } => match action.as_ref() {
            Action::ArrayAt { array, .. } | Action::LastArray { array, .. }
            | Action::JoinArray { array, .. } | Action::InspectCollection { value: array, .. }
            | Action::ConcatArray { source: array, .. } => alias(array),
            Action::NativeCall { args, .. } => args.iter().any(alias),
            action => copies(action, alias),
        },
        _ => false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ids::NodeId, plan::Plan};

    #[test]
    fn a_store_through_an_unknown_alias_cannot_be_reordered() {
        let plan = Plan::default();
        let mut arena = plan.expressions.borrow_mut();
        let source = arena.fresh(Expr::HeapParameter { values: Types::INT }, Types::ARRAY);
        let alias = arena.fresh(Expr::HeapParameter { values: Types::INT }, Types::ARRAY);
        let first = arena.nodes.len();
        let fresh = arena.fresh(Expr::CollectionSlot { event: first as u32, values: Some(Types::INT) }, Types::ARRAY);
        let safe = |array| crate::effect_properties::check_array_writes(&arena, &source, first,
            &[Node::IteratorHash { action: Action::ClearArray { array }.into(), next: NodeId(1) }], &[], false).is_ok();
        assert!(safe(fresh));
        assert!(!safe(source.clone()));
        assert!(!safe(alias));
    }

    #[test]
    fn an_intermediate_copy_and_a_second_element_read_observe_the_prefix() {
        let plan = Plan::default();
        let mut arena = plan.expressions.borrow_mut();
        let mut allocate = || {
            let event = arena.nodes.len() as u32;
            arena.fresh(Expr::CollectionSlot { event, values: Some(Types::INT) }, Types::ARRAY)
        };
        let source = allocate();
        let private = allocate();
        let observes = |action: Action| observes_prefix(&arena, &source,
            &[EachNode::Hash { action: action.into(), next: NodeId(1) }]);
        assert!(observes(Action::LastArray { event: 2, array: source.clone() }));
        assert!(!observes(Action::LastArray { event: 2, array: private }));
        let dup = Action::FreshCollection { allocations: vec![
            Allocation::ArrayCopy { event: 3, source: source.clone(), length: None },
        ] };
        assert!(copies(&dup, |_| true));
        assert!(observes(dup));
    }
}
