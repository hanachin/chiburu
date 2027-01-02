//! Collection shapes and bounded allocation provenance for shared heap values.
use crate::{expr::Types, ids::ExprId, value::Value};
use std::{collections::{BTreeMap, HashMap, HashSet}, rc::Rc};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Layer {
    pub(crate) arrays: u16,
    pub(crate) hashes: u16,
    pub(crate) hash_keys: u16,
    pub(crate) array_writes: u16,
    pub(crate) hash_writes: u16,
}

impl Layer {
    const UNKNOWN: Self = Self {
        arrays: u8::MAX as u16, hashes: u8::MAX as u16, hash_keys: Types::OPTIONAL_BYTES.0,
        array_writes: Types::NIL.0, hash_writes: Types::NIL.0,
    };

    pub(crate) fn hash_key_types(self) -> Types {
        if self.hash_keys == 0 && self.hashes != 0 { Types::OPTIONAL_BYTES } else { Types(self.hash_keys) }
    }

    fn union(self, other: Self) -> Self {
        fn writes(left: u16, right: u16, left_present: u16, right_present: u16) -> u16 {
            match (left_present, right_present) {
                (0, _) => right,
                (_, 0) => left,
                _ => left & right,
            }
        }
        Self {
            arrays: self.arrays | other.arrays,
            hashes: self.hashes | other.hashes,
            hash_keys: self.hash_key_types().0 | other.hash_key_types().0,
            array_writes: writes(self.array_writes, other.array_writes, self.arrays, other.arrays),
            hash_writes: writes(self.hash_writes, other.hash_writes, self.hashes, other.hashes),
        }
    }
}

pub(crate) const TRACKED_DEPTH: usize = 8;

/// At each depth, collect the element types of the reachable Arrays and
/// Hashes. Keep a separate bound for deeper reads, including cycles.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Domains {
    pub(crate) levels: [Layer; TRACKED_DEPTH],
    pub(crate) deeper: Layer,
}

impl Domains {
    const UNKNOWN: Self = Self { levels: [Layer::UNKNOWN; TRACKED_DEPTH], deeper: Layer::UNKNOWN };

    pub(crate) fn union(self, other: Self) -> Self {
        Self {
            levels: std::array::from_fn(|index| self.levels[index].union(other.levels[index])),
            deeper: self.deeper.union(other.deeper),
        }
    }

    // Union readable values. A key permitted by only one incoming
    // dictionary is not safe to insert through the loop parameter.
    pub(crate) fn carried(self, other: Self) -> Self {
        let mut result = self.union(other);
        for (layer, (left, right)) in result.levels.iter_mut().chain([&mut result.deeper])
            .zip(self.levels.into_iter().chain([self.deeper]).zip(other.levels.into_iter().chain([other.deeper])))
        {
            if left.hashes != 0 && right.hashes != 0 && left.hash_key_types() != right.hash_key_types() {
                layer.hash_writes = 0;
            }
        }
        result
    }

    pub(crate) fn scalar_array(self) -> bool {
        let root = self.levels[0];
        root.arrays != 0 && !Types(root.arrays).contains(COLLECTIONS.union(Types::INSTANCE))
            && root.hashes == 0 && root.hash_keys == 0 && root.hash_writes == 0
            && self.next() == Self::default()
    }

    // Two dictionaries can contain the same values but permit different
    // keys (for example one may have converted its keys to Symbols).
    // Reads must include either key set. A store through this merged
    // reference must not add a new key type to an existing alias.
    fn join_hash_keys(mut self, mut other: Self) -> Option<Self> {
        if self == other { return Some(self); }
        let a = &mut self.levels[0];
        let b = &mut other.levels[0];
        if a.hashes == 0 || b.hashes == 0 { return None; }
        let keys = a.hash_key_types().union(b.hash_key_types());
        for root in [a, b] {
            root.hash_keys = keys.0;
            root.hash_writes = 0;
        }
        (self == other).then_some(self)
    }

    pub(crate) fn next(mut self) -> Self {
        self.levels.rotate_left(1);
        self.levels[TRACKED_DEPTH - 1] = self.deeper;
        self
    }

    pub(crate) fn values(self, types: Types) -> Option<Types> {
        let root = self.levels[0];
        let values = if types == Types::ARRAY { root.arrays } else if types == Types::HASH { root.hashes } else { 0 };
        (values != 0).then_some(Types(values))
    }

    pub(crate) fn writes(self, types: Types) -> Types {
        let root = self.levels[0];
        if types == Types::ARRAY { Types(root.array_writes) } else { Types(root.hash_writes) }
    }
}

pub(crate) const COLLECTIONS: Types = Types(
    Types::ARRAY.0 | Types::HASH.0 | Types::QUERY_PARAMS.0 | Types::INDIFFERENT_HASH.0,
);

const CHILD_KINDS: [Types; 2] = [Types::ARRAY, Types(COLLECTIONS.0 & !Types::ARRAY.0)];

pub(crate) const INDEX_LIMIT: usize = 16;

/// Obligations for one nested dictionary. String keys hold text. Symbol
/// keys may retain Arrays allocated on different paths. Their headers
/// remain independent, so a read through the dictionary must see the
/// union of the elements and can only write what *all* headers allow.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Partition {
    symbols: Types,
    elements: Layer,
}

impl Partition {
    pub(crate) fn strings() -> Self {
        Self { symbols: Types::ARRAY.union(Types::NIL),
            elements: Regions::writable_array(Types::OPTIONAL_BYTES).whole.levels[0] }
    }

    pub(crate) fn array(child: &Regions) -> Option<Self> {
        (child.whole.scalar_array() && *child == Regions::wide(child.whole)).then(||
            Self { elements: child.whole.levels[0], ..Self::strings() })
    }

    pub(crate) fn include_value(mut self, ty: Types) -> Option<Self> {
        if !ty.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL).union(Types::SYMBOL)) {
            return None;
        }
        self.symbols = self.symbols.union(ty);
        Some(self)
    }

    pub(crate) fn merge(&mut self, other: Self) {
        self.symbols = self.symbols.union(other.symbols);
        self.elements = self.elements.union(other.elements);
    }

    pub(crate) fn admits(self, child: Self) -> bool {
        self.elements.union(child.elements) == self.elements
    }

    fn child(self, types: Types) -> Regions {
        if types.contains(Types::ARRAY) && !types.contains(Types::HASH) {
            let mut domain = Domains::default();
            domain.levels[0] = self.elements;
            Regions::wide(domain)
        } else { self.region() }
    }

    fn region(self) -> Regions {
        let mut region = Regions::scalar_array_hash();
        region.whole.levels[0].hash_keys = Types::SYMBOL.union(Types::OPTIONAL_BYTES).0;
        region.whole.levels[0].hashes = self.symbols.union(Types::OPTIONAL_BYTES).0;
        region.whole.levels[0].hash_writes = Types::NIL.0;
        region.whole.levels[1] = self.elements;
        region.key_kinds = Some((0, self.symbols, Types::OPTIONAL_BYTES));
        region
    }
}

/// A bounded summary of allocation edges. Keep the exact prefix separately
/// so reads through different child allocations do not share one schema.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Regions {
    pub(crate) whole: Domains,
    prefix: Option<Rc<[Indexed]>>,
    // A String-key table can retain the same positional proof for
    // every Array it contains. Dropping the proof also closes writes.
    columns: Option<Rc<[u16]>>,
    keys: Option<Rc<BTreeMap<Vec<u8>, Indexed>>>,
    // Disjoint read domains for Symbol and String/nil keys. The whole
    // layer allows only nil stores if this refinement is lost on a join.
    // The depth is relative to this reference, including when a
    // partitioned child is stored under a runtime key in another Hash.
    key_kinds: Option<(u8, Types, Types)>,
    // Capture strings share the subject's encoding. At depth one this
    // describes a list of rows, at depth zero the destructured row.
    string_elements: Option<(u8, crate::expr::Encoding)>,
    // An outer row collector accepts only CaptureList allocations from
    // this point on. Losing the bound at a join closes it to row pushes.
    capture_floor: Option<ExprId>,
    // For a mixed collector, keep the exact write requirements of
    // directly stored Arrays and Hashes. Unknown reads use the union.
    variants: Option<Rc<[Domains; 2]>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Indexed {
    types: Types,
    children: Regions,
}

impl Indexed {
    fn join(&self, other: &Self) -> Self {
        let children = match (self.types.contains(COLLECTIONS), other.types.contains(COLLECTIONS)) {
            (true, true) => self.children.join(&other.children),
            (true, false) => self.children.clone(),
            _ => other.children.clone(),
        };
        Self { types: self.types.union(other.types), children }
    }

    fn permits(&self, types: Types, children: Option<&Regions>) -> bool {
        types.subset(self.types.union(Types::NIL))
            && (!types.contains(COLLECTIONS) || children == Some(&self.children))
    }
}

#[derive(Debug)]
pub(crate) struct Site {
    pub(crate) layer: Layer,
    pub(crate) edges: Vec<Value>,
    pub(crate) items: Option<Vec<Value>>,
    pub(crate) pairs: Option<Vec<(Vec<u8>, Value)>>,
}

impl Regions {
    pub(crate) fn shared(array_values: Types, hash_values: Types) -> Self {
        let mut domains = Domains::UNKNOWN;
        domains.levels[0] = Layer {
            arrays: array_values.0,
            hashes: hash_values.0,
            array_writes: 0,
            hash_writes: 0,
            hash_keys: 0,
        };
        Self::wide(domains)
    }

    pub(crate) fn decoded_tree(values: Types, keys: Types) -> Self {
        // The same closed value set applies to every Array and Hash in a wire tree.
        // A decoded Hash is fresh. Scalar stores stay inside the recursive
        // wire domain and cannot introduce back edges or change key types.
        let layer = Layer { arrays: values.0, hashes: values.0, hash_keys: keys.0,
            hash_writes: values.0 & !COLLECTIONS.0, ..Layer::default() };
        Self::wide(Domains { levels: [layer; TRACKED_DEPTH], deeper: layer })
    }

    // The host transfers a fresh value tree. Appending any scalar from
    // the wire domain preserves the shape at every depth. Appending
    // another container could introduce a cycle or a foreign alias.
    pub(crate) fn wire_tree(keys: Types) -> Self {
        let mut tree = Self::decoded_tree(crate::json_host::VALUES, keys);
        for layer in tree.whole.levels.iter_mut().chain([&mut tree.whole.deeper]) {
            layer.array_writes = layer.hash_writes;
        }
        tree
    }

    // A fresh target may have no entries until the callback runs. Keep
    // the contract of the stored reference intact, including child writes.
    // Reject an input whose shape cannot survive the bounded depth.
    pub(crate) fn collector(keys: Types, values: Types, children: Option<&Self>) -> Option<Self> {
        let mut result = Self::writable_hash(values.union(Types::NIL));
        result.whole.levels[0].hash_keys = keys.0;
        if values.contains(COLLECTIONS) {
            let child = children?;
            result.whole.levels[1..].copy_from_slice(&child.whole.levels[..TRACKED_DEPTH - 1]);
            result.whole.deeper = child.whole.deeper;
            if result.tail() != *child { return None; }
        }
        Some(result)
    }

    // Combine obligations before publishing the allocation. Direct Array
    // and Hash children retain separate contracts. Descendant aliases
    // must keep every established bound on writes.
    pub(crate) fn combine_collectors(&self, other: &Self) -> Option<Self> {
        let keys = self.whole.levels[0].hash_key_types();
        if keys != Types::SYMBOL || keys != other.whole.levels[0].hash_key_types() { return None; }
        if [self, other].iter().any(|r| r.keys.is_some() || r.key_kinds.is_some()
            || r.prefix.is_some() || r.columns.is_some() || r.string_elements.is_some() || r.capture_floor.is_some())
        {
            return None;
        }
        let left = self.whole.values(Types::HASH)?;
        let right = other.whole.values(Types::HASH)?;
        if left != self.whole.writes(Types::HASH) || right != other.whole.writes(Types::HASH) {
            return None;
        }
        let values = left.union(right);
        // A nested Array in a stored Hash is one level deeper than a
        // directly stored Array. Compare only like root tags here.
        let mut variants = [Domains::default(); 2];
        let mut child = None;
        for (index, kind) in CHILD_KINDS.into_iter().enumerate() {
            if !values.contains(kind) { continue; }
            let mut layout: Option<Domains> = None;
            for (region, tags) in [(self, left), (other, right)] {
                if !tags.contains(kind) { continue; }
                let shape = region.variants.as_ref().map_or_else(|| region.whole.next(), |v| v[index]);
                layout = Some(match layout {
                    // Array elements may differ across keys. Reads see all
                    // possible tags, writes must be safe for every alias.
                    Some(prior) if kind == Types::ARRAY && prior.scalar_array() && shape.scalar_array() =>
                        prior.union(shape),
                    Some(prior) if kind != Types::ARRAY && values.0 & kind.0 == Types::HASH.0 =>
                        prior.join_hash_keys(shape)?,
                    Some(prior) if prior != shape => return None,
                    _ => shape,
                });
            }
            let shape = layout?;
            variants[index] = shape;
            child = Some(child.map_or(shape, |prior: Domains| prior.union(shape)));
        }
        let mut combined = Self::collector(keys, values, child.map(Self::wide).as_ref())?;
        if CHILD_KINDS.into_iter().all(|kind| values.contains(kind)) && variants[0] != variants[1] {
            // At the first child level the tag selects the exact region.
            // Deeper reads still need the union of both graphs.
            let first = &mut combined.whole.levels[1];
            first.arrays = variants[0].levels[0].arrays;
            first.array_writes = variants[0].levels[0].array_writes;
            first.hashes = variants[1].levels[0].hashes;
            first.hash_writes = variants[1].levels[0].hash_writes;
            first.hash_keys = variants[1].levels[0].hash_keys;
            combined.variants = Some(Rc::new(variants));
        }
        Some(combined)
    }

    // Only a self-contained Symbol collector can be rebound in another
    // activation. In particular, no expression or capture id can escape.
    pub(crate) fn symbol_collector(&self) -> bool {
        self.combine_collectors(self).as_ref() == Some(self)
    }

    pub(crate) fn widens_collector(&self, prior: &Self) -> bool {
        prior != self && prior.combine_collectors(self).as_ref() == Some(self)
    }

    pub(crate) fn shared_scalar_array() -> Self {
        Self::writable_array(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL))
    }

    pub(crate) fn writable_hash(items: Types) -> Self {
        let mut domains = Domains::default();
        domains.levels[0] = Layer { hashes: items.0, hash_writes: items.0, ..Layer::default() };
        Self::wide(domains)
    }

    pub(crate) fn writable_array(items: Types) -> Self {
        let mut domains = Domains::default();
        domains.levels[0] = Layer { arrays: items.0, array_writes: items.0, ..Layer::default() };
        Self::wide(domains)
    }

    pub(crate) fn join(&self, other: &Self) -> Self {
        let prefix = self.prefix.as_ref().zip(other.prefix.as_ref()).map(|(left, right)| {
            (0..left.len().max(right.len())).map(|index| match (left.get(index), right.get(index)) {
                (Some(left), Some(right)) => left.join(right),
                (Some(entry), None) | (None, Some(entry)) => entry.clone(),
                (None, None) => unreachable!(),
            }).collect::<Vec<_>>().into()
        });
        let keys = self.keys.as_ref().zip(other.keys.as_ref()).map(|(left, right)| {
            let mut keys = left.as_ref().clone();
            for (key, entry) in right.iter() {
                keys.entry(key.clone()).and_modify(|old| *old = old.join(entry))
                    .or_insert_with(|| entry.clone());
            }
            Rc::new(keys)
        });
        let key_kinds = self.key_kinds.filter(|_| self.key_kinds == other.key_kinds);
        let string_elements = self.string_elements.filter(|_| self.string_elements == other.string_elements);
        let capture_floor = self.capture_floor.filter(|_| self.capture_floor == other.capture_floor);
        let columns = self.columns.clone().filter(|_| self.columns == other.columns);
        let mut whole = self.whole.union(other.whole);
        let variants = if self.variants == other.variants {
            self.variants.clone()
        } else {
            whole.levels[0].hash_writes &= !COLLECTIONS.0;
            None
        };
        Self { whole, prefix, columns, keys, key_kinds, string_elements, capture_floor, variants }
    }

    pub(crate) fn wide(whole: Domains) -> Self {
        Self { whole, prefix: None, columns: None, keys: None, key_kinds: None, string_elements: None, capture_floor: None, variants: None }
    }

    // Each store into the outer table publishes a new, independently
    // mutable Hash. A lookup carries the same write bounds as the original
    // reference, even if the outer key is later replaced.
    pub(crate) fn dictionary() -> Self {
        Self::record_table(Types::OPTIONAL_BYTES)
    }

    pub(crate) fn object_dictionary() -> Self {
        Self::record_table(Types::INSTANCE.union(Types::NIL))
    }

    pub(crate) fn row_table(columns: Rc<[u16]>) -> Self {
        let mut table = Self::writable_hash(Types::NIL);
        table.whole.levels[0].hashes = Types::ARRAY.union(Types::NIL).0;
        table.whole.levels[1].arrays = columns.iter().fold(Types::NIL.0, |all, t| all | t);
        table.columns = Some(columns);
        table
    }

    pub(crate) fn columns(&self) -> Option<&[u16]> {
        self.columns.as_deref()
    }

    pub(crate) fn partitioned_dictionary() -> Self {
        let child = Self::partitioned_collector();
        let mut table = Self::dictionary();
        table.whole.levels[1..].copy_from_slice(&child.whole.levels[..TRACKED_DEPTH - 1]);
        table.key_kinds = child.key_kinds.map(|(depth, a, b)| (depth + 1, a, b));
        table
    }

    pub(crate) fn is_dictionary(&self) -> bool {
        self.whole.levels[0].hashes == Types::HASH.union(Types::NIL).0
            && (*self == Self::dictionary() || *self == Self::object_dictionary()
                || *self == Self::partitioned_dictionary())
    }

    fn record_table(values: Types) -> Self {
        let mut table = Self::writable_hash(Types::HASH.union(Types::NIL));
        table.whole.levels[1] = Layer {
            hashes: values.0, hash_writes: values.0,
            hash_keys: Types::SYMBOL.union(Types::OPTIONAL_BYTES).0, ..Layer::default()
        };
        table
    }

    pub(crate) fn scalar_array_hash() -> Self {
        let mut whole = Domains::default();
        let values = Types::OPTIONAL_BYTES;
        whole.levels[0].hashes = values.union(Types::ARRAY).0;
        whole.levels[0].hash_writes = values.0;
        whole.levels[1].arrays = values.0;
        whole.levels[1].array_writes = values.0;
        Self::wide(whole)
    }

    pub(crate) fn partitioned_collector() -> Self {
        Partition::strings().region()
    }

    pub(crate) fn partition(&self) -> Option<Partition> {
        let (0, symbols, _) = self.key_kinds? else { return None };
        let p = Partition { symbols, elements: self.whole.levels[1] };
        (*self == p.region()).then_some(p)
    }

    pub(crate) fn keyed_domain(&self, keys: Types) -> Option<Types> {
        let (0, symbols, strings) = self.key_kinds? else { return None };
        Some(if keys == Types::SYMBOL { symbols }
            else if keys.subset(Types::OPTIONAL_BYTES) { strings }
            else { symbols.union(strings) })
    }

    pub(crate) fn collected_pairs(fields: Types) -> Self {
        let mut whole = Domains::default();
        whole.levels[0].arrays = Types::ARRAY.0;
        whole.levels[1].arrays = fields.0;
        Self::wide(whole)
    }

    pub(crate) fn string_rows(mode: Option<crate::expr::Encoding>, first: ExprId) -> Self {
        let mut region = Self::collected_pairs(Types::OPTIONAL_BYTES);
        region.whole.levels[0].array_writes = Types::ARRAY.0;
        region.string_elements = mode.map(|mode| (1, mode));
        region.capture_floor = Some(first);
        region
    }

    pub(crate) fn capture_floor(&self) -> Option<ExprId> { self.capture_floor }

    pub(crate) fn accepts_string_row(&self, id: ExprId, mode: Option<crate::expr::Encoding>) -> bool {
        self.capture_floor.is_some_and(|first| id >= first
            && (*self == Self::string_rows(mode, first) || *self == Self::string_rows(None, first)))
    }

    pub(crate) fn element_encoding(&self) -> Option<crate::expr::Encoding> {
        self.string_elements.and_then(|(depth, mode)| (depth == 0).then_some(mode))
    }

    pub(crate) fn hash_values(&self) -> Self {
        let mut whole = self.whole;
        whole.levels[0] = Layer { arrays: whole.levels[0].hashes, ..Layer::default() };
        Self::wide(whole)
    }

    pub(crate) fn tail(&self) -> Self {
        let mut child = Self::wide(self.whole.next());
        if let Some(columns) = &self.columns {
            child.prefix = Some(columns.iter().map(|&t| Indexed {
                types: Types(t), children: Self::wide(Domains::default()),
            }).collect::<Vec<_>>().into());
        }
        child.key_kinds = self.key_kinds.and_then(|(depth, a, b)| Some((depth.checked_sub(1)?, a, b)));
        child.string_elements = self.string_elements.and_then(|(depth, mode)| Some((depth.checked_sub(1)?, mode)));
        child
    }

    pub(crate) fn has_indexed_prefix(&self) -> bool {
        self.prefix.is_some()
    }

    pub(crate) fn after_array_shift(&self) -> Self {
        let mut shifted = self.clone();
        shifted.prefix = self.prefix.as_ref().map(|prefix| {
            Rc::from(prefix.get(1..).unwrap_or_default())
        });
        shifted
    }

    pub(crate) fn allows_compaction(&self, remaining: Types) -> bool {
        !remaining.contains(COLLECTIONS) && remaining.subset(self.whole.writes(Types::ARRAY))
    }

    pub(crate) fn position(&self, index: i64) -> Option<(Types, Self)> {
        let (types, children) = self.present_position(index)?;
        Some((types.union(Types::NIL), children))
    }

    pub(crate) fn present_position(&self, index: i64) -> Option<(Types, Self)> {
        let i = usize::try_from(index).ok().filter(|i| *i < INDEX_LIMIT)?;
        let fact = self.prefix.as_ref()?.get(i)?;
        Some((fact.types, fact.children.clone()))
    }

    pub(crate) fn index_values(&mut self, keys: &BTreeMap<Vec<u8>, Types>,
        collectors: Option<&BTreeMap<Vec<u8>, Partition>>,
    ) {
        self.keys = Some(Rc::new(keys.iter().map(|(key, types)| {
            let children = if let Some(partition) = collectors.and_then(|map| map.get(key)) {
                partition.child(*types)
            } else if types.contains(Types::ARRAY) && !types.contains(Types::HASH) {
                Self::writable_array(Types::OPTIONAL_BYTES)
            } else { self.tail() };
            (key.clone(), Indexed { types: *types, children })
        }).collect()));
        for (key, partition) in collectors.into_iter().flatten() {
            // Unknown-key reads cannot use a particular child's partition.
            // Widen the possible reads and intersect write permissions.
            let child = partition.child(keys.get(key).copied().unwrap_or(Types::HASH)).whole;
            for (layer, other) in self.whole.levels[1..].iter_mut().zip(child.levels) {
                *layer = layer.union(other);
            }
        }
    }

    pub(crate) fn indexed_types(&self) -> Option<BTreeMap<Vec<u8>, Types>> {
        Some(self.keys.as_ref()?.iter().map(|(k, v)| (k.clone(), v.types)).collect())
    }

    pub(crate) fn key(&self, key: &[u8]) -> Option<(Types, Self)> {
        let keys = self.keys.as_ref()?;
        // An indexed table rejects all non-nil stores to unlisted keys.
        // Absence and a stored nil have the same result for Hash#[].
        Some(match keys.get(key) {
            Some(entry) => (entry.types.union(Types::NIL), entry.children.clone()),
            None => (Types::NIL, self.tail()),
        })
    }

    pub(crate) fn accepts_merge(&self, source: &Self) -> bool {
        // The original reference and the copy can both write a shared child.
        // Preserve its full read and write contract through either alias.
        self.keys.as_ref().zip(source.keys.as_ref()).is_some_and(|(target, source)| {
            source.iter().all(|(key, incoming)| {
                target.get(key).map_or_else(
                    || incoming.types.subset(Types::NIL),
                    |expected| expected.permits(incoming.types, Some(&incoming.children)),
                )
            })
        })
    }

    pub(crate) fn accepts_hash_store(&self, key: Option<&[u8]>, types: Types, children: Option<&Self>) -> bool {
        if let (Some(keys), Some(key)) = (&self.keys, key) {
            return keys.get(key).map_or_else(
                || types.subset(Types::NIL),
                |entry| entry.permits(types, children),
            );
        }
        if types == Types::HASH && self.is_dictionary() || types == Types::ARRAY && self.columns.is_some() {
            return children == Some(&self.tail());
        }
        if self.keys.is_none() && types.contains(COLLECTIONS)
            && types.subset(self.whole.writes(Types::HASH))
        {
            if types == Types::ARRAY && self.whole.levels[0].hash_key_types() == Types::SYMBOL
                && self.key_kinds.is_none() && self.string_elements.is_none() && self.capture_floor.is_none()
            {
                let expected = self.variants.as_ref().map_or_else(|| self.whole.next(), |v| v[0]);
                if expected.scalar_array() && children.is_some_and(|child| child.whole.scalar_array()
                    && *child == Self::wide(child.whole) && child.whole.union(expected) == expected)
                {
                    return true;
                }
            }
            if types == Types::HASH && self.whole.levels[0].hash_key_types() == Types::SYMBOL
                && self.key_kinds.is_none() && self.string_elements.is_none() && self.capture_floor.is_none()
            {
                let expected = self.variants.as_ref().map_or_else(|| self.whole.next(), |v| v[1]);
                return children.is_some_and(|child| *child == Self::wide(child.whole)
                    && expected.join_hash_keys(child.whole) == Some(expected));
            }
            if let Some(variants) = &self.variants {
                return CHILD_KINDS.into_iter().enumerate().all(|(i, kind)|
                    !types.contains(kind) || children == Some(&Self::wide(variants[i])));
            }
            return children == Some(&self.tail());
        }
        // A write with an unknown key can add an entry absent from the key
        // schema. Preserve its completeness so shallow merge can reuse it.
        !types.contains(COLLECTIONS) && types.subset(self.whole.writes(Types::HASH))
            && (self.keys.is_none() || types.subset(Types::NIL))
    }

    pub(crate) fn accepts_array_push(&self, types: Types, children: Option<&Self>) -> bool {
        if !types.subset(self.whole.writes(Types::ARRAY)) {
            return false;
        }
        // A push after any number of pops may occupy any existing index.
        self.prefix.as_ref().map_or_else(
            || !types.contains(COLLECTIONS),
            |prefix| !prefix.is_empty() && prefix.iter().all(|entry| entry.permits(types, children)),
        )
    }

    pub(crate) fn for_allocation(
        root: &Value,
        sites: &HashMap<Value, Site>,
        inherited: impl Fn(&Value) -> Option<Self>,
    ) -> Self {
        let walk = |root: &Value| {
            let mut result = Domains::default();
            let mut current = HashSet::from([root.clone()]);
            for depth in 0..TRACKED_DEPTH {
                let mut next = HashSet::new();
                for value in current {
                    if let Some(site) = sites.get(&value) {
                        result.levels[depth] = result.levels[depth].union(site.layer);
                        next.extend(site.edges.iter().cloned());
                    } else {
                        let mut domain = inherited(&value).map_or(Domains::UNKNOWN, |region| region.whole);
                        result.deeper = result.deeper.union(domain.deeper);
                        for index in depth..TRACKED_DEPTH {
                            result.levels[index] = result.levels[index].union(domain.levels[0]);
                            domain = domain.next();
                        }
                        for layer in domain.levels {
                            result.deeper = result.deeper.union(layer);
                        }
                    }
                }
                current = next;
            }
            // The fallback describes only paths past the tracked prefix.
            // Start a fresh reachability walk at that frontier. A cycle can
            // revisit a prefix node, but a shallow leaf cannot reappear.
            let mut seen = HashSet::new();
            let mut pending: Vec<_> = current.into_iter().collect();
            while let Some(value) = pending.pop() {
                if !seen.insert(value.clone()) { continue; }
                if let Some(site) = sites.get(&value) {
                    result.deeper = result.deeper.union(site.layer);
                    pending.extend(site.edges.iter().cloned());
                } else {
                    let domain = inherited(&value).map_or(Domains::UNKNOWN, |region| region.whole);
                    result.deeper = result.deeper.union(domain.deeper);
                    for layer in domain.levels {
                        result.deeper = result.deeper.union(layer);
                    }
                }
            }
            result
        };
        let mut shapes = HashMap::new();
        fn shape(
            value: &Value, depth: usize, sites: &HashMap<Value, Site>,
            inherited: &impl Fn(&Value) -> Option<Regions>,
            walk: &impl Fn(&Value) -> Domains,
            shapes: &mut HashMap<(Value, usize), Regions>,
        ) -> Regions {
            if !sites.contains_key(value) {
                return inherited(value).unwrap_or_else(|| Regions::wide(Domains::UNKNOWN));
            }
            let key = (value.clone(), depth);
            if let Some(known) = shapes.get(&key) {
                return known.clone();
            }
            let site = &sites[value];
            let mut result = Regions::wide(walk(value));
            if depth > 0 {
                let mut indexed = |item: &Value| {
                    let types = crate::runtime_hashes::type_with_symbol(item).expect("represented collection value");
                    let children = if types.contains(COLLECTIONS) {
                        shape(item, depth - 1, sites, inherited, walk, shapes)
                    } else {
                        Regions::wide(Domains::default())
                    };
                    Indexed { types, children }
                };
                result.prefix = site.items.as_ref().map(|items| {
                    items.iter().take(INDEX_LIMIT).map(&mut indexed).collect::<Vec<_>>().into()
                });
                result.keys = site.pairs.as_ref().map(|pairs| {
                    Rc::new(pairs.iter().map(|(key, value)| (key.clone(), indexed(value))).collect())
                });
            }
            shapes.insert(key, result.clone());
            result
        }
        shape(root, TRACKED_DEPTH, sites, &inherited, &walk, &mut shapes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn capture_rows_cannot_import_earlier_aliases_even_through_a_join() {
        let a = Regions::string_rows(None, ExprId(5));
        let b = Regions::string_rows(None, ExprId(8));
        assert!(!a.accepts_string_row(ExprId(4), None));
        assert!(a.join(&a).accepts_string_row(ExprId(5), None));
        assert!(!a.join(&b).accepts_string_row(ExprId(6), None));
        assert_eq!(a.join(&b).capture_floor(), None);
        assert_eq!(a.tail().capture_floor(), None);
    }

    #[test]
    fn callback_target_preserves_the_child_write_contract() {
        let values = Types::INT.union(Types::HASH).union(Types::NIL);
        let child = Regions::decoded_tree(values, Types::BYTES);
        let mut symbolized = child.clone();
        symbolized.whole.levels[0].hash_keys |= Types::SYMBOL.0;
        let table = Regions::collector(Types::SYMBOL, Types::HASH, Some(&symbolized)).unwrap();
        assert_eq!(table.whole.levels[0].hash_key_types(), Types::SYMBOL);
        assert_eq!(table.tail(), symbolized);
        assert!(table.accepts_hash_store(None, Types::HASH, Some(&symbolized)));
        assert!(!table.accepts_hash_store(None, Types::HASH, Some(&child)));
        assert!(!table.accepts_hash_store(None, Types::HASH, None));
        assert!(!table.accepts_hash_store(None, Types::INT, None));
        assert!(Regions::collector(Types::SYMBOL, Types::ARRAY, None).is_none());
        assert!(Regions::collector(Types::SYMBOL, Types::HASH, Some(&Regions::partitioned_collector())).is_none());
    }

    #[test]
    fn only_fresh_wire_arrays_accept_scalar_appends_at_every_depth() {
        let mut tree = Regions::wire_tree(Types::BYTES);
        for _ in 0..12 {
            assert!(tree.accepts_array_push(Types::NIL, None));
            assert!(tree.accepts_array_push(Types::INT.union(Types::BYTES), None));
            assert!(!tree.accepts_array_push(Types::SYMBOL, None));
            assert!(!tree.accepts_array_push(Types::HASH, Some(&tree)));
            assert!(!tree.accepts_array_push(Types::ARRAY, Some(&tree)));
            tree = tree.tail();
        }
        assert!(!Regions::decoded_tree(crate::json_host::VALUES, Types::BYTES)
            .accepts_array_push(Types::NIL, None));
    }

    #[test]
    fn a_shared_child_read_unions_elements_and_intersects_write_permissions() {
        let text = Partition::strings();
        let number = Partition::array(&Regions::writable_array(Types::INT)).unwrap();
        assert!(!text.admits(number));
        let mut both = text;
        both.merge(number);
        assert!(both.admits(text) && both.admits(number));
        let nested = both.include_value(Types::BOOL).unwrap().region();
        assert_eq!(nested.keyed_domain(Types::BYTES), Some(Types::OPTIONAL_BYTES));
        assert_eq!(nested.keyed_domain(Types::SYMBOL), Some(Types::ARRAY.union(Types::BOOL).union(Types::NIL)));
        let child = nested.tail();
        assert_eq!(child.whole.values(Types::ARRAY), Some(Types::OPTIONAL_BYTES.union(Types::INT)));
        assert_eq!(child.whole.writes(Types::ARRAY), Types(0));
        assert!(Partition::array(&Regions::writable_array(Types::ARRAY)).is_none());
    }

    #[test]
    fn dictionary_partitions_apply_to_the_child_only() {
        let parent = Regions::partitioned_dictionary();
        let child = parent.tail();
        assert_eq!(parent.keyed_domain(Types::SYMBOL), None);
        assert_eq!(child, Regions::partitioned_collector());
        assert_eq!(child.keyed_domain(Types::SYMBOL), Some(Types::ARRAY.union(Types::NIL)));
        assert_eq!(child.keyed_domain(Types::BYTES), Some(Types::OPTIONAL_BYTES));
        assert_eq!(child.tail().keyed_domain(Types::SYMBOL), None);
        assert!(parent.accepts_hash_store(None, Types::HASH, Some(&child)));
        assert!(!parent.accepts_hash_store(None, Types::HASH, Some(&Regions::dictionary().tail())));
        assert_eq!(parent.join(&Regions::dictionary()).tail().keyed_domain(Types::SYMBOL), None);
    }

    #[test]
    fn collector_discovery_is_order_independent_and_preserves_the_child_contract() {
        let child = Regions::writable_hash(Types::BYTES);
        let table = Regions::collector(Types::SYMBOL, Types::HASH, Some(&child)).unwrap();
        let text = Regions::collector(Types::SYMBOL, Types::BYTES, None).unwrap();
        let number = Regions::collector(Types::SYMBOL, Types::INT, None).unwrap();
        let combined = text.combine_collectors(&number).unwrap().combine_collectors(&table).unwrap();
        assert_eq!(combined, table.combine_collectors(&number).unwrap().combine_collectors(&text).unwrap());
        assert!(combined.accepts_hash_store(None, Types::INT, None));
        assert!(combined.accepts_hash_store(None, Types::HASH, Some(&child)));
        let incompatible = Regions::collector(Types::SYMBOL, Types::HASH,
            Some(&Regions::writable_hash(Types::INT))).unwrap();
        assert!(combined.combine_collectors(&incompatible).is_none());
    }

    #[test]
    fn only_allocations_reachable_beyond_the_tracked_prefix_contribute_to_the_tail() {
        let root = Value::Local(1);
        let child = Value::Local(2);
        let make = |kind: Types, edges| Site {
            layer: Layer { arrays: kind.0, array_writes: kind.0, ..Layer::default() },
            edges, items: None, pairs: None,
        };
        let mut sites = HashMap::from([(root.clone(), make(Types::INT, vec![]))]);
        let leaf = Regions::for_allocation(&root, &sites, |_| None);
        assert_eq!(leaf, Regions::writable_array(Types::INT));
        assert!(Regions::collector(Types::SYMBOL, Types::ARRAY, Some(&leaf)).is_some());

        // An inherited suffix can cross the depth limit even without a cycle.
        sites.insert(root.clone(), make(Types::ARRAY, vec![child.clone()]));
        let mut inherited = Domains::default();
        inherited.levels[TRACKED_DEPTH - 1].arrays = Types::BOOL.0;
        let nested = Regions::for_allocation(&root, &sites, |_| Some(Regions::wide(inherited)));
        assert_eq!(nested.whole.deeper.arrays, Types::BOOL.0);

        sites.insert(child, make(Types::INT.union(Types::ARRAY), vec![root.clone()]));
        let cycle = Regions::for_allocation(&root, &sites, |_| None);
        assert_eq!(cycle.whole.deeper.arrays, Types::INT.union(Types::ARRAY).0);
        assert_eq!(cycle.whole.deeper.array_writes, Types::ARRAY.0);
    }

    #[test]
    fn array_collector_replays_widen_reads_without_authorizing_new_alias_writes() {
        let ints = Regions::writable_array(Types::INT);
        let names = Regions::writable_array(Types::SYMBOL);
        let a = Regions::collector(Types::SYMBOL, Types::ARRAY, Some(&ints)).unwrap();
        let b = Regions::collector(Types::SYMBOL, Types::ARRAY, Some(&names)).unwrap();
        let either = a.combine_collectors(&b).unwrap();
        assert_eq!(either, b.combine_collectors(&a).unwrap());
        assert!(either.widens_collector(&a) && either.widens_collector(&b));
        assert!(!a.widens_collector(&either) && !either.widens_collector(&either));
        for shape in [&ints, &names] {
            assert!(either.accepts_hash_store(None, Types::ARRAY, Some(shape)));
        }
        assert!(!either.accepts_hash_store(None, Types::ARRAY, Some(&Regions::writable_array(Types::BYTES))));
        assert_eq!(either.tail().whole.values(Types::ARRAY), Some(Types::INT.union(Types::SYMBOL)));
        assert_eq!(either.tail().whole.writes(Types::ARRAY), Types(0));
        assert!(!either.tail().accepts_array_push(Types::INT, None));
        assert!(!either.tail().accepts_array_push(Types::SYMBOL, None));
        assert!(!a.accepts_hash_store(None, Types::ARRAY, Some(&either.tail())));
    }

    #[test]
    fn mixed_collectors_validate_child_shapes_by_root_tag() {
        let array = Regions::writable_array(Types::SYMBOL);
        let map = Regions::decoded_tree(Types::OPTIONAL_BYTES, Types::BYTES);
        let a = Regions::collector(Types::SYMBOL, Types::ARRAY, Some(&array)).unwrap();
        let b = Regions::collector(Types::SYMBOL, Types::HASH, Some(&map)).unwrap();
        let both = a.combine_collectors(&b).unwrap();
        assert_eq!(both, b.combine_collectors(&a).unwrap());
        assert_eq!(both, both.combine_collectors(&a).unwrap());
        assert!(both.accepts_hash_store(None, Types::HASH, Some(&map)));
        assert!(both.accepts_hash_store(None, Types::ARRAY, Some(&array)));
        assert!(!both.accepts_hash_store(None, Types::ARRAY, Some(&map)));
        assert!(!both.accepts_hash_store(None, Types::HASH, Some(&array)));
        assert!(!both.accepts_hash_store(None, Types::ARRAY.union(Types::HASH), Some(&map)));
        assert_eq!(both.tail().whole.values(Types::ARRAY), Some(Types::SYMBOL));
        assert_eq!(both.tail().whole.values(Types::HASH), map.whole.values(Types::HASH));
        assert_eq!(both.tail().tail(), map.tail());
        assert!(!both.join(&b).accepts_hash_store(None, Types::HASH, Some(&map)));
    }

    #[test]
    fn child_hash_key_union_never_grants_a_write_through_an_alias() {
        let text = Regions::wire_tree(Types::BYTES);
        let mut mixed = text.clone();
        mixed.whole.levels[0].hash_keys |= Types::SYMBOL.0;
        let wrap = |child| Regions::collector(Types::SYMBOL, Types::HASH, Some(child)).unwrap();
        let combined = wrap(&text).combine_collectors(&wrap(&mixed)).unwrap();
        assert_eq!(combined, wrap(&mixed).combine_collectors(&wrap(&text)).unwrap());
        assert_eq!(combined, combined.combine_collectors(&wrap(&mixed)).unwrap());
        assert!(combined.accepts_hash_store(None, Types::HASH, Some(&text)));
        assert!(combined.accepts_hash_store(None, Types::HASH, Some(&mixed)));
        assert!(!wrap(&text).accepts_hash_store(None, Types::HASH, Some(&mixed)));
        assert_eq!(combined.tail().whole.levels[0].hash_key_types(), Types::BYTES.union(Types::SYMBOL));
        assert!(!combined.tail().accepts_hash_store(None, Types::BYTES, None));
        assert_eq!(combined.tail().tail(), text.tail());
    }

    #[test]
    fn nested_collectors_preserve_keyed_writes_without_narrowing_dynamic_reads() {
        let mut outer = Regions::decoded_tree(Types::OPTIONAL_BYTES, Types::SYMBOL.union(Types::BYTES));
        outer.whole.levels[0].hashes |= Types::HASH.0;
        let indexed = b"indexed".to_vec();
        let plain = b"plain".to_vec();
        outer.index_values(&BTreeMap::from([
            (indexed.clone(), Types::HASH), (plain.clone(), Types::HASH),
        ]), Some(&BTreeMap::from([(indexed.clone(), Partition::strings())])));
        let (_, nested) = outer.key(&indexed).unwrap();
        let (_, scalar) = outer.key(&plain).unwrap();
        assert_eq!(nested.keyed_domain(Types::SYMBOL), Some(Types::ARRAY.union(Types::NIL)));
        assert_eq!(nested.keyed_domain(Types::BYTES), Some(Types::OPTIONAL_BYTES));
        assert!(outer.accepts_hash_store(Some(&indexed), Types::HASH, Some(&nested)));
        assert!(!outer.accepts_hash_store(Some(&plain), Types::HASH, Some(&nested)));
        assert!(!outer.accepts_hash_store(Some(&indexed), Types::HASH, Some(&scalar)));
        let unknown = outer.tail();
        assert!(unknown.whole.values(Types::HASH).unwrap().contains(Types::ARRAY));
        assert!(!unknown.accepts_hash_store(None, Types::BYTES, None));
        assert!(!unknown.accepts_hash_store(None, Types::ARRAY, None));
    }
}
