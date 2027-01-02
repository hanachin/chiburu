//! String header facts for values crossing shared collection and native boundaries.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, Expr, Expressions, PureOp, Types},
    machine::Machine,
    value::Value,
};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub(crate) enum Slot {
    Hash,
    Params,
    IndifferentHash,
    Array,
    // Explicit element stores, including writes through unknown aliases.
    // Excludes initial contents of independently allocated bulk results.
    StoredArray,
    Argument(u64, usize),
    Return(u64),
}

impl Slot {
    pub(crate) fn relink(self, links: &crate::load_hints::links::Links) -> Result<Self, &'static str> {
        Ok(match self {
            Self::Argument(rid, index) => Self::Argument(links.current(rid)?, index),
            Self::Return(rid) => Self::Return(links.current(rid)?),
            other => other,
        })
    }
}

pub(crate) fn array_slot(arena: &Expressions, array: &Value) -> Slot {
    // A promoted collector was seeded with explicit stores. A split
    // or mapping result has no such guarantee, even with the same types.
    let collector = crate::array_contents::identity(arena, array)
        .is_some_and(|id| arena.heap_strings.get(&id) == Some(&Slot::StoredArray));
    if collector || crate::arrays::objects::tree::packed_string_array(arena, array) {
        Slot::StoredArray
    } else { Slot::Array }
}

// A callback observes the same stores as an indexed read. Derive the
// producer from the actual header before its elements become parameters.
pub(crate) fn annotate_element(arena: &mut Expressions, array: &Value, item: &Value) {
    let slot = array_slot(arena, array);
    annotate(arena, item, slot);
}

pub(crate) fn hash_slot(arena: &Expressions, hash: &Value) -> Slot {
    if let Value::Dynamic { id, .. } = hash {
        if matches!(arena.nodes[id.0 as usize], Expr::EachHash { .. }) {
            if let Some(slot) = arena.heap_strings.get(id) {
                return *slot;
            }
        }
    }
    match expr::types(hash) {
        Some(Types::QUERY_PARAMS) => Slot::Params,
        Some(Types::INDIFFERENT_HASH) => Slot::IndifferentHash,
        _ => Slot::Hash,
    }
}

pub(crate) fn hash_class(world: &crate::world::World, class: &str) -> Slot {
    match class {
        _ if world.runtime_classes.is_nested(class) => Slot::Params,
        _ if world.runtime_classes.is_subclass(class) => Slot::IndifferentHash,
        _ => Slot::Hash,
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash, serde::Serialize, serde::Deserialize)]
pub struct Modes(u8);

impl Modes {
    pub(crate) const EMPTY: Self = Self(0);
    pub(crate) const ALL: Self = Self(7);
    const TEXT: Self = Self(bit(Encoding::Utf8) | bit(Encoding::Ascii));

    pub(crate) fn singleton(self) -> Option<Encoding> {
        self.iter().find(|&mode| self == Self::one(mode))
    }

    pub(crate) fn only_text(self) -> bool {
        self != Self::default() && self.subset(Self::TEXT)
    }

    pub(crate) fn one(mode: Encoding) -> Self {
        Self(bit(mode))
    }

    pub(crate) fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    pub(crate) fn contains(self, mode: Encoding) -> bool {
        self.0 & bit(mode) != 0
    }

    pub(crate) fn subset(self, other: Self) -> bool {
        self.0 & !other.0 == 0
    }

    pub(crate) fn iter(self) -> impl Iterator<Item = Encoding> {
        [Encoding::Utf8, Encoding::Binary, Encoding::Ascii]
            .into_iter().filter(move |mode| self.contains(*mode))
    }
}

const fn bit(mode: Encoding) -> u8 {
    match mode {
        Encoding::Utf8 => 1,
        Encoding::Binary => 2,
        Encoding::Ascii => 4,
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Facts {
    written: BTreeMap<Slot, Modes>,
    may_be_mutable: BTreeSet<Slot>,
    require_frozen: BTreeSet<Slot>,
    edges: BTreeSet<(Slot, Slot)>,
    required: BTreeSet<(Slot, u8)>,
    unchanged_retags: BTreeSet<(Slot, u8)>,
    observed: BTreeSet<Slot>,
    bounds: BTreeMap<Slot, Modes>,
}

/// Native bodies read a few heap slots but may publish facts for many more.
/// A later unrelated store cannot change the result of a recorded query.
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub(crate) enum Query { Domain(Slot), Frozen(Slot), Bound(Slot) }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Answer { Modes(Option<Modes>), Frozen(bool) }

impl Query {
    pub(crate) fn answer(self, facts: &Facts) -> Answer {
        match self {
            Self::Domain(slot) => Answer::Modes(facts.domains().get(&slot).copied()),
            Self::Frozen(slot) => Answer::Frozen(facts.definitely_frozen(slot)),
            Self::Bound(slot) => Answer::Modes(facts.domains_for_replay(&slot)),
        }
    }

    fn observe(self, machine: &Machine, facts: &Facts) -> Answer {
        crate::load_hints::inputs::heap_read(self);
        let answer = self.answer(facts);
        if let Some(reads) = &machine.native_dependencies {
            reads.borrow_mut().note_heap(self, answer);
        }
        answer
    }
}

/// Independent contributions to the shared string analysis. Two
/// specializations may store exactly the same fact. The second store is
/// still required if only the second specialization survives a restart.
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub(crate) enum Write {
    Store(Slot, Modes, bool),
    Flow(Slot, Slot),
}

impl Write {
    pub(crate) fn relink(self, links: &crate::load_hints::links::Links) -> Result<Self, &'static str> {
        Ok(match self {
            Self::Store(slot, modes, mutable) => Self::Store(slot.relink(links)?, modes, mutable),
            Self::Flow(from, to) => Self::Flow(from.relink(links)?, to.relink(links)?),
        })
    }

    fn apply(self, facts: &mut Facts) {
        match self {
            Self::Store(slot, modes, mutable) => {
                if mutable { facts.may_be_mutable.insert(slot); }
                let entry = facts.written.entry(slot).or_default();
                *entry = entry.union(modes);
            }
            Self::Flow(from, to) => { facts.edges.insert((from, to)); }
        }
    }

    fn record(self, facts: &mut Facts) {
        crate::load_hints::inputs::heap_write(self);
        self.apply(facts);
    }
}

impl Facts {
    // Preserve aliases between inputs, results and collection stores even
    // when two linked definitions exchange their record numbers.
    pub(crate) fn relink(&mut self, links: &crate::load_hints::links::Links) -> Result<(), &'static str> {
        macro_rules! remap {
            ($($field:ident),*) => {$(
                self.$field = self.$field.iter().map(|&(slot, v)| Ok((slot.relink(links)?, v)))
                    .collect::<Result<_, &'static str>>()?;
            )*};
        }
        remap!(required, unchanged_retags);
        for map in [&mut self.written, &mut self.bounds] {
            *map = map.iter().map(|(&slot, &v)| Ok((slot.relink(links)?, v)))
                .collect::<Result<_, &'static str>>()?;
        }
        for set in [&mut self.may_be_mutable, &mut self.require_frozen, &mut self.observed] {
            *set = set.iter().map(|slot| slot.relink(links)).collect::<Result<_, _>>()?;
        }
        self.edges = self.edges.iter().map(|&(from, to)| Ok((from.relink(links)?, to.relink(links)?)))
            .collect::<Result<_, &'static str>>()?;
        Ok(())
    }

    pub(crate) fn includes(&self, published: &Self) -> bool {
        published.written.iter().all(|(slot, modes)| self.written.get(slot).is_some_and(|now| modes.subset(*now)))
            && published.may_be_mutable.is_subset(&self.may_be_mutable)
            && published.require_frozen.is_subset(&self.require_frozen)
            && published.edges.is_subset(&self.edges)
            && published.required.is_subset(&self.required)
            && published.unchanged_retags.is_subset(&self.unchanged_retags)
            && published.observed.is_subset(&self.observed)
            && self.bounds == published.bounds
    }

    // With no queries the transfer only joins facts. If B is the old
    // input and W the writes, replaying B ∪ W on C gives C ∪ W whenever
    // B ⊆ C on the targets. Require containment even for idempotent writes:
    // a before/after diff alone would lose them on a narrower input.
    pub(crate) fn replay_stores(&mut self, before: &Self, after: &Self, writes: &BTreeSet<Slot>) -> bool {
        if self == before {
            *self = after.clone();
            return true;
        }
        if self.bounds != before.bounds || writes.iter().any(|slot| {
            before.written.get(slot).is_some_and(|old| !self.written.get(slot).is_some_and(|now| old.subset(*now)))
                || before.may_be_mutable.contains(slot) && !self.may_be_mutable.contains(slot)
        }) || before.edges.iter().any(|edge| writes.contains(&edge.1) && !self.edges.contains(edge)) {
            return false;
        }
        for slot in writes {
            if let Some(modes) = after.written.get(slot) {
                let entry = self.written.entry(*slot).or_default();
                *entry = entry.union(*modes);
            }
            if after.may_be_mutable.contains(slot) { self.may_be_mutable.insert(*slot); }
        }
        self.edges.extend(after.edges.iter().filter(|(_, target)| writes.contains(target)).copied());
        true
    }

    // Bounds are immutable within a pass. A body consulting only these
    // bounds is independent of unrelated stores, but even an idempotent
    // observation must be published again for representation selection.
    pub(crate) fn replay_bounded(&mut self, before: &Self, after: &Self, inputs: &crate::load_hints::inputs::Inputs) -> bool {
        if inputs.heap_read || inputs.observed_bounds.iter().any(|slot|
            self.domains_for_replay(slot) != before.domains_for_replay(slot))
        { return false; }
        let apply = |facts: &mut Facts| {
            for write in &inputs.heap_writes { write.apply(facts); }
            facts.observed.extend(&inputs.observed_bounds);
        };
        // A speculative child may have rolled its stores back. Only
        // replay a transfer that reconstructs the published output.
        let mut check = before.clone();
        apply(&mut check);
        if check != *after { return false; }
        apply(self);
        true
    }

    pub(crate) fn replay(&self) -> Option<Self> {
        let domains = self.domains();
        self.observed.iter().any(|slot| domains.get(slot).is_some_and(|domain| {
            *domain != Modes::ALL && *domain != Modes::default()
        })).then(|| Self { bounds: domains, ..Self::default() })
    }

    pub(crate) fn respects_bounds(&self) -> bool {
        let domains = self.domains();
        self.observed.iter().all(|slot| {
            let Some(bound) = self.domains_for_replay(slot) else { return true };
            domains.get(slot).is_some_and(|domain| {
                *domain != Modes::default() && domain.subset(bound)
            })
        })
    }

    fn domains_for_replay(&self, slot: &Slot) -> Option<Modes> {
        self.bounds.get(slot).copied().filter(|modes| *modes != Modes::default())
    }

    fn domains(&self) -> BTreeMap<Slot, Modes> {
        let mut facts = self.written.clone();
        loop {
            let mut changed = false;
            for &(source, target) in &self.edges {
                let from = facts.get(&source).copied().unwrap_or_default();
                let to = facts.entry(target).or_default();
                let joined = to.union(from);
                changed |= *to != joined;
                *to = joined;
            }
            if !changed {
                return facts;
            }
        }
    }

    fn definitely_frozen(&self, slot: Slot) -> bool {
        let mut pending = vec![slot];
        let mut seen = BTreeSet::new();
        let mut written = false;
        while let Some(slot) = pending.pop() {
            if !seen.insert(slot) {
                continue;
            }
            if self.may_be_mutable.contains(&slot) {
                return false;
            }
            written |= self.written.get(&slot).is_some_and(|modes| *modes != Modes::default());
            pending.extend(self.edges.iter().filter_map(|(source, target)| (*target == slot).then_some(*source)));
        }
        written
    }

    pub(crate) fn validate(&self) -> Result<(), Failure> {
        if self.required.is_empty() && self.unchanged_retags.is_empty()
            && self.observed.is_empty() && self.require_frozen.is_empty()
        {
            return Ok(());
        }
        let domains = self.domains();
        for slot in &self.observed {
            if !domains.get(slot).is_some_and(|domain| *domain != Modes::default()) {
                return Err(format!("shared String encoding has no proved source for {slot:?}").into());
            }
        }
        if let Some(slot) = self.require_frozen.iter().find(|&&slot| !self.definitely_frozen(slot)) {
            return Err(format!("shared String frozen state varies for {slot:?}").into());
        }
        for &(slot, encoding) in &self.required {
            verify(&domains, slot, encoding)?;
        }
        for &(slot, encoding) in &self.unchanged_retags {
            verify(&domains, slot, encoding).map_err(|_| Failure::NeedSharedStringRetags)?;
        }
        Ok(())
    }
}

fn verify(domains: &BTreeMap<Slot, Modes>, slot: Slot, encoding: u8) -> Result<(), Failure> {
    verify_mode(domains.get(&slot).copied(), slot, encoding)
}

fn verify_mode(domain: Option<Modes>, slot: Slot, encoding: u8) -> Result<(), Failure> {
    let domain = domain.unwrap_or_default();
    if domain != Modes(encoding) {
        return Err(format!(
            "changing a shared String encoding requires alias-aware headers ({slot:?}: {domain:?})",
        ).into());
    }
    Ok(())
}

pub(crate) fn annotate(arena: &mut Expressions, value: &Value, slot: Slot) {
    if let Value::Dynamic { id, .. } = value {
        arena.heap_strings.insert(*id, slot);
    }
}

pub(crate) fn copy_slot(arena: &mut Expressions, source: &Value, result: &Value) {
    if let Some(slot) = origin(arena, source, 64) {
        annotate(arena, result, slot);
    }
}

fn origin(arena: &Expressions, value: &Value, depth: u8) -> Option<Slot> {
    let Value::Dynamic { id, .. } = value else {
        return None;
    };
    if depth == 0 {
        return None;
    }
    if let Some(slot) = arena.heap_strings.get(id) {
        return Some(*slot);
    }
    match &arena.nodes[id.0 as usize] {
        Expr::Apply {
            op: PureOp::ArrayAt,
            args,
        } => {
            if let Some(pair) = arena.hash_api_pair(&args[0]) {
                // The key is frozen and the value can still alias a stored String.
                if !matches!(args[1].small(), Ok(0 | -2)) {
                    return arena.heap_strings.get(&pair).copied();
                }
            }
            if arena.hash_pair_field(value, 1) {
                let Value::Dynamic { id, .. } = args[0] else { return None };
                arena.heap_strings.get(&id).copied()
            } else {
                filtered_origin(arena, &args[0], depth - 1)
            }
        }
        Expr::Snapshot { value, .. } | Expr::KnownBytes { value, .. } => origin(arena, value, depth - 1),
        Expr::Select { yes, no, .. } => {
            let yes_slot = origin(arena, yes, depth - 1);
            let no_slot = origin(arena, no, depth - 1);
            if !expr::types(yes).is_some_and(|types| types.contains(Types::BYTES)) {
                no_slot
            } else if !expr::types(no).is_some_and(|types| types.contains(Types::BYTES))
                || yes_slot == no_slot
            {
                yes_slot
            } else {
                None
            }
        }
        _ => None,
    }
}

fn filtered_origin(arena: &Expressions, value: &Value, depth: u8) -> Option<Slot> {
    if depth == 0 {
        return None;
    }
    let Value::Dynamic { id, .. } = value else { return None };
    match &arena.nodes[id.0 as usize] {
        Expr::SharedArrayContents { array, .. } => Some(array_slot(arena, array)),
        Expr::Snapshot { value, .. } | Expr::ArrayCopy { value }
        | Expr::ArrayWindow { array: value, .. }
        | Expr::Iterate { array: value, mode: crate::expr::Iteration::Select
            | crate::expr::Iteration::Reject | crate::expr::Iteration::Compact, .. } =>
            filtered_origin(arena, value, depth - 1),
        _ => None,
    }
}

fn note_store(m: &Machine, slot: Slot) {
    if let Some(reads) = &m.native_dependencies { reads.borrow_mut().note_store(slot); }
}

pub(crate) fn flow(m: &Machine, source: Slot, target: Slot) {
    if source != target {
        note_store(m, target);
        Write::Flow(source, target).record(&mut m.heap_strings.borrow_mut());
    }
}

pub(crate) fn store_unfrozen(m: &Machine, target: Slot, encoding: Option<Encoding>) {
    note_store(m, target);
    let encodings = encoding.map_or(Modes::ALL, Modes::one);
    Write::Store(target, encodings, true).record(&mut m.heap_strings.borrow_mut());
}

pub(crate) fn store(m: &Machine, target: Slot, value: &Value) {
    let value = m.resolve(value);
    store_with(m, &m.state, target, &value);
}

pub(crate) fn store_with(m: &Machine, state: &crate::state::State, target: Slot, value: &Value) {
    record_store(m, state, target, value, false);
}

fn independent_array(m: &Machine, array: &Value) -> bool {
    let arena = m.expressions.borrow();
    // A fresh header has its own write contract. A projected Array
    // carries the intersection of the write permissions of all its
    // inputs. A header accepting other scalars cannot be an alias
    // of a field limited to String and nil.
    // Readable types alone do not establish this. A destructive
    // transformation with an older view also needs the full union.
    m.state.array_contents.is_empty()
        && matches!(arena.ordered_result(array),
            Some(Expr::Parameter { .. } | Expr::CollectionSlot { .. }))
        && arena.heap_regions(array).is_some_and(|region| {
            let writes = region.whole.writes(Types::ARRAY);
            !writes.subset(Types::OPTIONAL_BYTES)
        })
}

pub(crate) fn append_strings(m: &Machine, array: &Value, mode: Option<Encoding>) {
    // Bulk and individual writes must invalidate the same readers.
    let target = if independent_array(m, array) { Slot::Array } else {
        flow(m, Slot::StoredArray, Slot::Array);
        Slot::StoredArray
    };
    store_unfrozen(m, target, mode);
}

pub(crate) fn append(m: &Machine, array: &Value, value: &Value) {
    let independent = independent_array(m, array);
    record_store(m, &m.state, Slot::Array, &m.resolve(value), independent);
}

fn record_store(m: &Machine, state: &crate::state::State, target: Slot, value: &Value, independent: bool) {
    if !expr::types(value).is_some_and(|types| types.contains(Types::BYTES)) {
        return;
    }
    // A push or indexed store may reach a packed field even if the
    // writer lost the allocation provenance. All other Array reads
    // see these writes as well as independently allocated results.
    let target = if target == Slot::Array && !independent {
        flow(m, Slot::StoredArray, Slot::Array);
        Slot::StoredArray
    } else { target };
    let arena = m.expressions.borrow();
    note_store(m, target);
    let mut facts = m.heap_strings.borrow_mut();
    let mut pending = vec![value];
    let mut seen = BTreeSet::new();
    while let Some(value) = pending.pop() {
        if !expr::types(value).is_some_and(|types| types.contains(Types::BYTES)) {
            continue;
        }
        if let Value::Dynamic { id, .. } = value {
            if !seen.insert(*id) {
                continue;
            }
            if let Expr::Select { yes, no, .. } = &arena.nodes[id.0 as usize] {
                pending.extend([yes, no]);
                continue;
            }
        }
        // A collection read can carry a stricter guarantee than the
        // union of the collection's stores (e.g. a capture column).
        // Transfer that guarantee, not every unrelated Array's tag.
        let source = origin(&arena, value, 32).filter(|_| arena.encoding(value).is_none());
        let mutable = source.is_none() && !crate::string_mutability::definitely_frozen(&arena, value, state, 64);
        if let Some(source) = source {
            if source != target {
                Write::Flow(source, target).record(&mut facts);
            }
        }
        let encodings = if source.is_none() {
            expression_modes(&arena, value, 32)
        } else {
            Modes::default()
        };
        Write::Store(target, encodings, mutable).record(&mut facts);
    }
}

/// These facts follow the pointer's producer, independent of analysis order.
pub(crate) fn expression_modes(arena: &Expressions, value: &Value, fuel: u8) -> Modes {
    if !expr::types(value).is_some_and(|types| types.contains(Types::BYTES)) {
        return Modes::default();
    }
    if fuel == 0 || arena.shared_string_retags && arena.may_alias_retagged_string(value) {
        return Modes::ALL;
    }
    if let Some(mode) = arena.encoding(value) {
        return Modes::one(mode);
    }
    let Value::Dynamic { id, .. } = value else { return Modes::ALL };
    match &arena.nodes[id.0 as usize] {
        Expr::RegionValue { modes, .. } if *modes != Modes::default() => *modes,
        Expr::HandlerValue { modes: Some(modes), .. }
        | Expr::LoadField { modes: Some(modes), .. } => *modes,
        Expr::Select { yes, no, .. } => {
            expression_modes(arena, yes, fuel - 1).union(expression_modes(arena, no, fuel - 1))
        }
        Expr::Copy { value } | Expr::Snapshot { value, .. }
        | Expr::MatchCapture { subject: value, .. } | Expr::StringRange { value, .. }
        | Expr::StringCharacter { value } => expression_modes(arena, value, fuel - 1),
        _ => Modes::ALL,
    }
}

/// The arena records escapes across *all* successors. A sibling can
/// expose an input to mutation without reaching this read. The request
/// boundary interns each field once. A write before its first reference
/// cannot target that field, even through an alias. Require this for
/// the original field, not just a later copy of its possibly changed tag.
pub(crate) fn initial_input_mode(m: &Machine, arena: &Expressions, value: &Value) -> Option<Encoding> {
    // Once the admission contract changes, entry exploration samples
    // branches and discards the graph. Leave it on the shared facts:
    // removing a fork there can change which other branches it samples.
    if !arena.shared_string_retags || !m.at_entry() || m.source_loop.is_some()
        || m.native_admission.borrow().dirty
    {
        return None;
    }
    let mut cursor = value;
    let mut tag = None;
    for _ in 0..32 {
        let Value::Dynamic { id, .. } = cursor else { return None };
        let index = id.0 as usize;
        if index < m.state.string_write_end { return None; }
        match &arena.nodes[index] {
            Expr::Field(_) => return Some(tag.unwrap_or(Encoding::Utf8)),
            Expr::Encoded { value, encoding, request_input: true } => {
                tag = Some(*encoding);
                cursor = value;
            }
            Expr::Snapshot { value, .. } | Expr::Copy { value }
            | Expr::StringRange { value, .. }
            | Expr::MatchCapture { subject: value, .. } => cursor = value,
            _ => return None,
        }
    }
    None
}

// A snapshot holds a pointer to a mutable header. The tag at the time
// of the transfer is valid on paths with no intervening alias writes.
// Track that fact separately from predicates that re-read the header.
pub(crate) fn tag_observation(value: &Value) -> Value {
    Value::Record("observed-string-tag".into(), vec![value.clone()].into())
}

pub(crate) fn transferred_tag(m: &Machine, arena: &Expressions, value: &Value) -> Option<Encoding> {
    let Value::Dynamic { id, types: Types::BYTES } = value else { return None };
    let Expr::HandlerValue { encoding: Some(mode), shared_heap_read: true, .. } =
        arena.nodes[id.0 as usize] else { return None };
    (m.state.assumptions.get(&tag_observation(value)) == Some(&Value::Bool(true))).then_some(mode)
}

pub(crate) fn modes(m: &Machine, value: &Value) -> Modes {
    let arena = m.expressions.borrow();
    // A copy has a new identity, but inherits the source's tag. Check
    // provenance even when the copy itself has never escaped.
    if let Some(mode) = initial_input_mode(m, &arena, value).or_else(|| transferred_tag(m, &arena, value)) {
        return Modes::one(mode);
    }
    if arena.shared_string_retags && arena.may_alias_retagged_string(value) {
        return Modes::ALL;
    }
    let modes = expression_modes(&arena, value, 32);
    if modes != Modes::ALL && modes != Modes::default() {
        return modes;
    }
    let modes = Modes::ALL;
    let Some(slot) = origin(&arena, value, 32) else { return modes };
    let mut facts = m.heap_strings.borrow_mut();
    facts.observed.insert(slot);
    let Answer::Modes(bound) = Query::Bound(slot).observe(m, &facts) else { unreachable!() };
    bound.unwrap_or(modes)
}

pub(crate) fn tracked(arena: &Expressions, value: &Value) -> bool {
    origin(arena, value, 32).is_some()
}

pub(crate) fn collection_value(arena: &Expressions, value: &Value) -> bool {
    matches!(origin(arena, value, 32),
        Some(Slot::Hash | Slot::Params | Slot::IndifferentHash | Slot::Array | Slot::StoredArray))
}

pub(crate) fn unchanged_retag(m: &Machine, value: &Value, encoding: Encoding) -> Result<bool, Failure> {
    let Some(slot) = origin(&m.expressions.borrow(), value, 32) else { return Ok(false) };
    let encoding = bit(encoding);
    let mut facts = m.heap_strings.borrow_mut();
    let Answer::Modes(domain) = Query::Domain(slot).observe(m, &facts) else { unreachable!() };
    if domain.is_some_and(|domain| domain != Modes::default()) {
        verify_mode(domain, slot, encoding).map_err(|_| Failure::NeedSharedStringRetags)?;
    }
    facts.unchanged_retags.insert((slot, encoding));
    Ok(true)
}

// A content mutation with no shared implementation may still be compiled if
// the frozen guard is proved to fail for every incoming String.
pub(crate) fn proves_frozen(m: &Machine, value: &Value) -> bool {
    let Some(slot) = origin(&m.expressions.borrow(), value, 32) else {
        return false;
    };
    let mut facts = m.heap_strings.borrow_mut();
    if Query::Frozen(slot).observe(m, &facts) != Answer::Frozen(true) {
        return false;
    }
    facts.require_frozen.insert(slot);
    true
}

/// Read the current singleton domain and require it to stay exact after
/// analysis has seen every path that can store into this slot.
pub(crate) fn replacement_mode(m: &Machine, value: &Value) -> Result<Option<Encoding>, Failure> {
    let slot = {
        let arena = m.expressions.borrow();
        if arena.shared_string_retags && arena.may_alias_retagged_string(value) {
            return Ok(None);
        }
        if let Some(encoding) = arena.encoding(value) {
            return Ok(Some(encoding));
        }
        origin(&arena, value, 32)
    };
    let Some(slot) = slot else { return Ok(None) };
    Ok(exact_mode(m, slot))
}

fn exact_mode(m: &Machine, slot: Slot) -> Option<Encoding> {
    let mut facts = m.heap_strings.borrow_mut();
    let Answer::Modes(domain) = Query::Domain(slot).observe(m, &facts) else { unreachable!() };
    let mode = domain?.singleton()?;
    facts.required.insert((slot, bit(mode)));
    Some(mode)
}

// A reduction selecting an existing element preserves its tag on every
// non-nil exit. Use the same read and replay obligation as an indexed load.
pub(crate) fn element_mode(m: &Machine, array: &Value) -> Option<Encoding> {
    let arena = m.expressions.borrow();
    if arena.shared_string_retags { return None; }
    exact_mode(m, array_slot(&arena, array))
}

pub(crate) fn require(
    m: &Machine,
    value: &Value,
    encoding: Encoding,
) -> Result<bool, Failure> {
    let arena = m.expressions.borrow();
    if arena.shared_string_retags && arena.may_alias_retagged_string(value) {
        return Ok(false);
    }
    let Some(slot) = origin(&arena, value, 32) else { return Ok(false) };
    let mut facts = m.heap_strings.borrow_mut();
    let encoding = bit(encoding);
    let Answer::Modes(domain) = Query::Domain(slot).observe(m, &facts) else { unreachable!() };
    if domain.is_some_and(|domain| domain != Modes::default()) {
        verify_mode(domain, slot, encoding)?;
    }
    facts.required.insert((slot, encoding));
    Ok(true)
}

#[cfg(test)]
mod replay_tests {
    use super::*;

    fn machine() -> Machine {
        let world = crate::world::World::new(serde_json::json!({
            "classes": {}, "objects": [], "methods": {},
            "ireps": [{"id": 1, "nregs": 2, "nlocals": 1, "ilen": 1,
                "symbols": [], "children": [], "pool": [],
                "instructions": [{"pc": 0, "op": "RETURN", "args": [0]}]}]
        })).unwrap();
        Machine::new(world).unwrap()
    }

    #[test]
    fn a_wide_read_does_not_imply_a_separate_write_target() {
        use crate::heap_regions::Regions;
        let m = machine();
        let mut arena = m.expressions.borrow_mut();
        let fields = Regions::writable_array(Types::OPTIONAL_BYTES);
        let wide = Regions::shared_scalar_array();
        let mixed = fields.join(&wide);
        assert_eq!(mixed.whole.values(Types::ARRAY), wide.whole.values(Types::ARRAY));
        assert_eq!(mixed.whole.writes(Types::ARRAY), Types::OPTIONAL_BYTES);
        let binary = arena.encoded(Value::text("x"), Encoding::Binary, Types::BYTES);
        let mut parameter = |region| {
            let param = arena.fresh(Expr::Parameter {
                encoding: None, valid: false, pair: None, private_pair: false,
            }, Types::ARRAY);
            arena.set_heap_regions(&param, region);
            param
        };
        let separate = parameter(wide);
        let possible_alias = parameter(mixed);
        drop(arena);
        store(&m, Slot::Array, &Value::text("猫"));
        append(&m, &separate, &binary);
        assert_eq!(m.heap_strings.borrow().domains()[&Slot::StoredArray].singleton(), Some(Encoding::Utf8));
        append(&m, &possible_alias, &binary);
        assert_eq!(m.heap_strings.borrow().domains()[&Slot::StoredArray].singleton(), None);
    }

    #[test]
    fn independent_array_initializers_do_not_hide_writes_through_aliases() {
        let m = machine();
        store(&m, Slot::Array, &Value::text("猫"));
        store_unfrozen(&m, Slot::Array, Some(Encoding::Ascii));
        let domains = m.heap_strings.borrow().domains();
        assert_eq!(domains[&Slot::Array], Modes::TEXT);
        assert_eq!(domains[&Slot::StoredArray], Modes::one(Encoding::Utf8));

        // Destructuring the capture of a UTF-8 subject gives the
        // element a narrower encoding than the general collection.
        let mut arena = m.expressions.borrow_mut();
        let capture = arena.fresh(Expr::HandlerValue {
            event: 0, field: 0, shared_heap_read: true, non_ascii: None, joined_string: false,
            encoding: Some(Encoding::Utf8), modes: None, element: None,
        }, Types::BYTES);
        annotate(&mut arena, &capture, Slot::Array);
        drop(arena);
        store(&m, Slot::Array, &capture);
        assert_eq!(m.heap_strings.borrow().domains()[&Slot::StoredArray], Modes::one(Encoding::Utf8));

        // A reader of an arbitrary Array can store its element into
        // the field. This real transfer must widen the field again.
        let mut arena = m.expressions.borrow_mut();
        let element = arena.fresh(Expr::HashReadSlot {
            event: 1, types: Types::BYTES, encoding: None, owned_string: false, environment_string: false,
        }, Types::BYTES);
        annotate(&mut arena, &element, Slot::Array);
        drop(arena);
        store(&m, Slot::Array, &element);
        assert_eq!(m.heap_strings.borrow().domains()[&Slot::StoredArray], Modes::TEXT);
    }

    #[test]
    fn a_reduction_rechecks_the_contributing_array_stores() {
        let m = machine();
        let mut arena = m.expressions.borrow_mut();
        let array = arena.fresh(Expr::CollectionSlot {
            event: 0, values: Some(Types::BYTES),
        }, Types::ARRAY);
        annotate(&mut arena, &array, Slot::StoredArray);
        drop(arena);
        append_strings(&m, &array, Some(Encoding::Utf8));
        // A separate bulk result must not widen the selected element.
        store_unfrozen(&m, Slot::Array, Some(Encoding::Ascii));
        assert_eq!(element_mode(&m, &array), Some(Encoding::Utf8));
        m.heap_strings.borrow().validate().unwrap();
        // A subsequent concat into this collector invalidates the proof.
        append_strings(&m, &array, Some(Encoding::Binary));
        assert_eq!(element_mode(&m, &array), None);
        assert!(m.heap_strings.borrow().validate().is_err());
    }

    #[test]
    fn array_callback_preserves_the_header_store_domain_for_projected_scanners() {
        let m = machine();
        store(&m, Slot::Array, &Value::text("猫"));
        store_unfrozen(&m, Slot::Array, Some(Encoding::Ascii));
        let mut arena = m.expressions.borrow_mut();
        let event = arena.nodes.len() as u32;
        let array = arena.fresh(Expr::CollectionSlot {
            event, values: Some(Types::OPTIONAL_BYTES),
        }, Types::ARRAY);
        annotate(&mut arena, &array, Slot::StoredArray);
        let item = arena.fresh(Expr::Parameter {
            encoding: None, valid: false, pair: None, private_pair: false,
        }, Types::BYTES);
        annotate_element(&mut arena, &array, &item);
        drop(arena);
        assert_eq!(crate::string_scanner::string_result(&m, &item, Types::BYTES).unwrap(), Some(Encoding::Utf8));
        m.heap_strings.borrow().validate().unwrap();
        // A write through an unknown alias still widens the same contract.
        store_unfrozen(&m, Slot::StoredArray, Some(Encoding::Binary));
        assert_eq!(replacement_mode(&m, &item).unwrap(), None);
        assert!(m.heap_strings.borrow().validate().is_err());
    }

    #[test]
    fn swapping_definition_numbers_preserves_heap_flow() {
        let image = |a, b| crate::world::World::new(serde_json::json!({
            "classes": {}, "objects": [], "methods": {"A#a":a, "B#b":b},
            "ireps":[{"id":1}, {"id":2}]
        })).unwrap();
        let links = crate::load_hints::links::Definitions::capture(&image(1, 2)).link(&image(2, 1));
        let mut facts = Facts::default();
        facts.written.insert(Slot::Argument(1, 0), Modes::one(Encoding::Utf8));
        facts.written.insert(Slot::Argument(2, 0), Modes::one(Encoding::Binary));
        facts.edges.insert((Slot::Argument(1, 0), Slot::Return(2)));
        facts.relink(&links).unwrap();
        assert_eq!(facts.domains()[&Slot::Return(1)], Modes::one(Encoding::Utf8));
        assert_eq!(facts.domains()[&Slot::Argument(1, 0)], Modes::one(Encoding::Binary));
    }

    #[test]
    fn replay_keeps_idempotent_observations_and_checks_their_bounds() {
        let mut input = crate::load_hints::inputs::Inputs::default();
        input.observed_bounds.insert(Slot::Hash);
        let mut before = Facts::default();
        before.observed.insert(Slot::Hash);
        before.bounds.insert(Slot::Hash, Modes::TEXT);
        let mut current = before.clone();
        current.observed.clear();
        current.written.insert(Slot::Array, Modes::ALL);
        assert!(current.replay_bounded(&before, &before, &input));
        assert!(current.observed.contains(&Slot::Hash));
        assert_eq!(current.written.get(&Slot::Array), Some(&Modes::ALL));
        current.bounds.insert(Slot::Hash, Modes::ALL);
        assert!(!current.replay_bounded(&before, &before, &input));
    }

    #[test]
    fn rollback_pins_even_an_idempotent_child_transfer() {
        use crate::load_hints::inputs;
        let mut before = Facts::default();
        let write = Write::Flow(Slot::Hash, Slot::Array);
        write.apply(&mut before);
        inputs::start(1, 0);
        inputs::start(2, 1);
        write.record(&mut before.clone());
        inputs::heap_rollback();
        let child = inputs::finish();
        let parent = inputs::finish();
        for input in [child, parent] {
            let mut current = Facts::default();
            assert!(input.heap_writes.contains(&write));
            assert!(!current.replay_bounded(&before, &before, &input));
            assert!(current.edges.is_empty());
        }
    }

    #[test]
    fn only_this_solutions_contributions_move_to_the_new_pass() {
        let mut input = crate::load_hints::inputs::Inputs::default();
        let slot = Slot::Return(7);
        let store = Write::Store(slot, Modes::TEXT, true);
        let flow = Write::Flow(Slot::Array, slot);
        input.heap_writes.extend([store, flow]);
        let mut before = Facts::default();
        before.written.insert(slot, Modes::ALL);
        before.edges.insert((Slot::Hash, slot));
        store.apply(&mut before);
        flow.apply(&mut before);
        let mut current = Facts::default();
        assert!(current.replay_bounded(&before, &before, &input));
        assert_eq!(current.written[&slot], Modes::TEXT);
        assert_eq!(current.edges, BTreeSet::from([(Slot::Array, slot)]));
        assert!(current.may_be_mutable.contains(&slot));
        // An abandoned write must not become a new fact on replay.
        let empty = Facts::default();
        assert!(!current.replay_bounded(&empty, &empty, &input));
        input.heap_read = true;
        assert!(!current.replay_bounded(&before, &before, &input));
    }

    #[test]
    fn a_write_only_round_preserves_other_callers_and_their_edges() {
        let target = Slot::Argument(7, 0);
        let unrelated = Slot::Return(12);
        let mut before = Facts::default();
        before.written.insert(Slot::Return(5), Modes::ALL);
        let mut after = before.clone();
        after.written.insert(target, Modes::ALL);
        after.may_be_mutable.insert(target);
        after.edges.insert((Slot::Array, target));
        let mut current = Facts::default();
        current.written.insert(unrelated, Modes::default());
        current.edges.insert((Slot::Hash, unrelated));
        let mut expected = current.clone();
        expected.written.insert(target, Modes::ALL);
        expected.may_be_mutable.insert(target);
        expected.edges.insert((Slot::Array, target));
        assert!(current.replay_stores(&before, &after, &BTreeSet::from([target])));
        assert_eq!(current, expected);
    }

    #[test]
    fn replay_joins_new_writes_with_a_wider_destination() {
        let target = Slot::Return(7);
        let mut before = Facts::default();
        before.written.insert(target, Modes::one(Encoding::Utf8));
        before.edges.insert((Slot::Hash, target));
        let mut after = before.clone();
        *after.written.get_mut(&target).unwrap() = Modes::TEXT;
        after.edges.insert((Slot::Array, target));
        let mut current = before.clone();
        *current.written.get_mut(&target).unwrap() = Modes::one(Encoding::Utf8).union(Modes::one(Encoding::Binary));
        current.may_be_mutable.insert(target);
        current.edges.insert((Slot::Params, target));
        let writes = BTreeSet::from([target]);
        let mut missing = current.clone();
        missing.edges.clear();
        assert!(!missing.replay_stores(&before, &after, &writes));
        assert!(current.replay_stores(&before, &after, &writes));
        assert_eq!(current.written[&target], Modes::ALL);
        assert!(current.may_be_mutable.contains(&target));
        assert_eq!(current.edges.len(), 3);
        assert!(current.replay_stores(&before, &after, &writes));
    }

    #[test]
    fn an_idempotent_store_still_checks_the_destination_before_any_update() {
        let mut before = Facts::default();
        before.written.insert(Slot::Array, Modes::ALL);
        let mut after = before.clone();
        after.written.insert(Slot::Hash, Modes::ALL);
        let mut current = Facts::default();
        let writes = BTreeSet::from([Slot::Hash, Slot::Array]);
        assert!(!current.replay_stores(&before, &after, &writes));
        assert_eq!(current, Facts::default());
    }
}
