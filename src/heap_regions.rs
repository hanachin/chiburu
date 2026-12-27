//! Collection shapes and bounded allocation provenance for shared heap values.
use crate::{expr::Types, value::Value};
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

pub(crate) const INDEX_LIMIT: usize = 16;

/// A bounded summary of allocation edges. Keep the exact prefix separately
/// so reads through different child allocations do not share one schema.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Regions {
    pub(crate) whole: Domains,
    prefix: Option<Rc<[Indexed]>>,
    keys: Option<Rc<BTreeMap<Vec<u8>, Indexed>>>,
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

    pub(crate) fn shared_scalar_array() -> Self {
        Self::writable_array(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL))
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
        Self { whole: self.whole.union(other.whole), prefix, keys }
    }

    pub(crate) fn wide(whole: Domains) -> Self {
        Self { whole, prefix: None, keys: None }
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

    pub(crate) fn collected_pairs(fields: Types) -> Self {
        let mut whole = Domains::default();
        whole.levels[0].arrays = Types::ARRAY.0;
        whole.levels[1].arrays = fields.0;
        Self::wide(whole)
    }

    pub(crate) fn hash_values(&self) -> Self {
        let mut whole = self.whole;
        whole.levels[0] = Layer { arrays: whole.levels[0].hashes, ..Layer::default() };
        Self::wide(whole)
    }

    pub(crate) fn tail(&self) -> Self {
        Self::wide(self.whole.next())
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

    pub(crate) fn key(&self, key: &[u8]) -> Option<(Types, Self)> {
        let entry = self.keys.as_ref()?.get(key)?;
        Some((entry.types.union(Types::NIL), entry.children.clone()))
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
            let mut seen = HashSet::new();
            for depth in 0..TRACKED_DEPTH {
                let mut next = HashSet::new();
                for value in current {
                    if let Some(site) = sites.get(&value) {
                        result.levels[depth] = result.levels[depth].union(site.layer);
                        result.deeper = result.deeper.union(site.layer);
                        seen.insert(value);
                        next.extend(site.edges.iter().cloned());
                    } else {
                        let mut domain = inherited(&value).map_or(Domains::UNKNOWN, |region| region.whole);
                        result.deeper = result.deeper.union(domain.deeper);
                        for index in depth..TRACKED_DEPTH {
                            result.levels[index] = result.levels[index].union(domain.levels[0]);
                            result.deeper = result.deeper.union(domain.levels[0]);
                            domain = domain.next();
                        }
                    }
                }
                current = next;
            }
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
                    let types = crate::expr::types(item).expect("represented collection value");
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
