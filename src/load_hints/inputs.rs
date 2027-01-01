//! Source inputs of an isolated native solve. Keep failed lookups as well:
//! an extension can provide a previously absent constant or method.
use super::*;
use crate::world::World;
use serde_json::Value as Json;
use std::ops::{Deref, DerefMut, Index, IndexMut};

type Rows<K> = indexmap::IndexMap<K, Json>;

/// Indexing an individual row records even a negative dependency. Iteration
/// and whole-table consumers require fresh execution after a relink.
#[derive(Clone, Debug, Serialize)]
#[serde(transparent)]
pub struct Table<K: Eq + std::hash::Hash>(pub(crate) Rows<K>);

impl<K: Eq + std::hash::Hash> Deref for Table<K> {
    type Target = Rows<K>;
    fn deref(&self) -> &Rows<K> {
        opaque();
        &self.0
    }
}

impl<K: Eq + std::hash::Hash> DerefMut for Table<K> {
    fn deref_mut(&mut self) -> &mut Rows<K> {
        opaque();
        &mut self.0
    }
}

macro_rules! indexed {
    ($key:ty, $query:ty, $field:ident) => {
        impl Table<$key> {
            pub fn get(&self, key: &$query) -> Option<&Json> {
                note(|inputs| {
                    if !inputs.$field.contains(key) { inputs.$field.insert(key.to_owned()); }
                });
                self.0.get(key)
            }
            pub fn contains_key(&self, key: &$query) -> bool { self.get(key).is_some() }
        }
        impl<Q: std::borrow::Borrow<$query> + ?Sized> Index<&Q> for Table<$key> {
            type Output = Json;
            fn index(&self, key: &Q) -> &Json { self.get(key.borrow()).expect("missing snapshot row") }
        }
        impl<Q: std::borrow::Borrow<$query> + ?Sized> IndexMut<&Q> for Table<$key> {
            fn index_mut(&mut self, key: &Q) -> &mut Json {
                self.deref_mut().get_mut(key.borrow()).unwrap()
            }
        }
    };
}

indexed!(u64, u64, objects);
indexed!(String, str, classes);

#[derive(Default, Debug, Clone)]
pub(crate) struct Inputs {
    first: usize,
    pub(crate) external: BTreeMap<usize, std::rc::Weak<crate::plan::Plan>>,
    pub(crate) pending: BTreeMap<usize, u64>,
    pub(crate) records: BTreeSet<u64>,
    pub(crate) environments: BTreeSet<u64>,
    pub(crate) header_plans: BTreeSet<(u64, Rc<str>, bool)>,
    pub(crate) forwarding: BTreeSet<(u64, u64)>,
    pub(crate) objects: BTreeSet<u64>,
    pub(crate) representations: crate::symbolic::join::Dependencies,
    sites: BTreeSet<(u64, u64)>,
    constant_names: BTreeSet<String>,
    features: BTreeSet<String>,
    pub(crate) regexps: crate::regexp_constant_host::Definitions,
    core_contracts: BTreeSet<String>,
    classes: BTreeSet<String>,
    presence: BTreeSet<(String, String)>,
    methods: BTreeSet<(String, String, bool, bool, bool, Option<Vec<String>>)>,
    constants: BTreeSet<(u64, String, Option<String>)>,
    qualified: BTreeSet<(String, String, bool)>,
    ancestry: BTreeSet<String>,
    variable_ancestry: BTreeSet<String>,
    pub(crate) projections: crate::recursive_methods::restart::ProjectionReads,
    pub(crate) heap_read: bool,
    pub(crate) observed_bounds: BTreeSet<crate::heap_strings::Slot>,
    pub(crate) heap_writes: BTreeSet<crate::heap_strings::Write>,
    pub(crate) binding_tags: u64,
    pub(crate) throw_targets: bool,
    pub(crate) inline_policy: bool,
    pub(crate) opaque: bool,
}

thread_local! {
    static STACK: RefCell<Vec<Inputs>> = const { RefCell::new(Vec::new()) };
}

pub(crate) fn start(record: u64, first: usize) {
    STACK.with_borrow_mut(|stack| stack.push(Inputs { first, ..Default::default() }));
    body(record);
}

pub(crate) fn finish() -> Inputs {
    STACK.with_borrow_mut(|stack| {
        let inputs = stack.pop().unwrap();
        // Even a rejected child can have folded a read into the caller.
        // Its own publication boundary may have made it opaque halfway
        // through. Earlier reads still have to reach the live ancestor.
        if let Some(parent) = live(stack) { inputs.merge_into(parent); }
        inputs
    })
}

fn live(stack: &mut [Inputs]) -> Option<&mut Inputs> {
    stack.iter_mut().rev().find(|inputs| !inputs.opaque)
}

// Deduplicate ordinary reads at the innermost solve, then propagate just
// its distinct inputs on return. Only scope-dependent facts (publication
// slots, host definitions and invalidation) need all the boundaries now.
fn note(f: impl FnOnce(&mut Inputs)) {
    STACK.with_borrow_mut(|stack| {
        if let Some(inputs) = live(stack) { f(inputs); }
    });
}

fn note_all(mut f: impl FnMut(&mut Inputs)) {
    STACK.with_borrow_mut(|stack| stack.iter_mut().filter(|inputs| !inputs.opaque).for_each(&mut f));
}

// A sibling may have a signature but no body yet. Only the untouched
// initial result can be named by its contract. Pin its incarnation until
// the enclosing solve closes, even when the call itself folds away.
pub(crate) fn pending(id: usize, incarnation: u64, record: u64) {
    note_all(|inputs| {
        if id >= inputs.first { return; }
        inputs.opaque |= inputs.first == usize::MAX || inputs.external.contains_key(&id)
            || *inputs.pending.entry(id).or_insert(incarnation) != incarnation;
        inputs.records.insert(record);
    });
}

// Even a folded call depends on the exact publication it read. An
// intermediate fixed-point result cannot stand in for a publication.
pub(crate) fn native(id: usize, body: Option<&Rc<crate::plan::Plan>>) {
    note_all(|inputs| {
        if id >= inputs.first { return; }
        if let Some(body) = body.filter(|_| inputs.first != usize::MAX) {
            inputs.opaque |= inputs.pending.contains_key(&id);
            let publication = Rc::downgrade(body);
            if let Some(previous) = inputs.external.insert(id, publication.clone()) {
                inputs.opaque |= !previous.ptr_eq(&publication);
            }
        } else {
            inputs.opaque = true;
        }
    });
}

pub(crate) fn active() -> bool { STACK.with_borrow(|stack| !stack.is_empty()) }

pub(crate) fn current() -> Option<Inputs> { STACK.with_borrow(|stack| stack.last().cloned()) }

pub(crate) fn inherit(inputs: Option<&Inputs>) {
    if let Some(deps) = inputs.filter(|deps| !deps.opaque) {
        deps.forward();
    } else {
        opaque();
    }
}

fn record_name(names: &mut BTreeSet<String>, name: &str) {
    if !names.contains(name) { names.insert(name.to_owned()); }
}

// Intrinsic checks read the code named by a core entry. The linked
// record number is not an operand of the intrinsic. An actual activation
// still records body(id) independently and validates the linked definition.
pub(crate) fn core_contract(entry: &str) {
    note(|inputs| record_name(&mut inputs.core_contracts, entry));
}
pub(crate) fn projection(key: &crate::recursive_methods::RejectedProjection) {
    note(|inputs| inputs.projections.note(key));
}
pub(crate) fn heap_read(query: crate::heap_strings::Query) {
    note(|inputs| match query {
        crate::heap_strings::Query::Bound(slot) => { inputs.observed_bounds.insert(slot); }
        _ => inputs.heap_read = true,
    });
}
pub(crate) fn heap_write(write: crate::heap_strings::Write) {
    note(|inputs| { inputs.heap_writes.insert(write); });
}
/// A discarded transfer can look identical to a committed transfer when
/// its stores were already present. Require an exact heap input for this
/// solve and its dependents, even if the output check would have passed.
pub(crate) fn heap_rollback() { note(|inputs| inputs.heap_read = true); }

pub(crate) fn throw_targets() { note(|inputs| inputs.throw_targets = true); }
pub(crate) fn inline_policy() { note(|inputs| inputs.inline_policy = true); }
pub(crate) fn binding_tags(mask: u64) { note(|inputs| inputs.binding_tags |= mask); }
pub(crate) fn opaque() { note_all(|inputs| inputs.opaque = true); }
pub(crate) fn hash_copy(site: crate::runtime_hashes::CopySite) {
    note(|inputs| { inputs.representations.copies.insert(site); });
}
pub(crate) fn array_policy() {
    note(|inputs| inputs.representations.array_policy = true);
}
pub(crate) fn object(id: u64) { note(|inputs| { inputs.objects.insert(id); }); }
pub(crate) fn objects(ids: &BTreeSet<u64>) {
    note(|inputs| inputs.objects.extend(ids));
}
pub(crate) fn body(id: u64) { note(|inputs| { inputs.records.insert(id); }); }
pub(crate) fn environment(id: u64) { note(|inputs| { inputs.environments.insert(id); }); }
pub(crate) fn header_plan(id: u64, key: &Rc<str>, runtime: bool) {
    note(|inputs| { inputs.header_plans.insert((id, key.clone(), runtime)); });
}
pub(crate) fn forward_environment(owner: u64, callee: u64) {
    note(|inputs| { inputs.forwarding.insert((owner, callee)); });
}

pub(crate) fn feature(name: &str) {
    note(|inputs| record_name(&mut inputs.features, name));
}

pub(crate) fn constant_name(name: &str) {
    note(|inputs| record_name(&mut inputs.constant_names, name));
}

pub(crate) fn regexp(key: &(Vec<u8>, i64), metadata: Option<&crate::regexp_constant_host::Metadata>) {
    note_all(|inputs| {
        // A source-only proof cannot install host definitions. Failures
        // may depend on the availability of the host translator.
        if let Some(value) = metadata.filter(|_| inputs.first != usize::MAX) {
            inputs.regexps.entry(key.clone()).or_insert_with(|| value.clone());
        } else {
            inputs.opaque = true;
        }
    });
}

pub(crate) fn site(id: u64, pc: u64) {
    note(|inputs| {
        inputs.sites.insert((id, pc));
        inputs.records.insert(id);
    });
}
pub(crate) fn presence(owner: &str, name: &str) {
    note(|inputs| { inputs.presence.insert((owner.to_owned(), name.to_owned())); });
}
pub(crate) fn variable_ancestors(owner: &str) { note(|inputs| record_name(&mut inputs.variable_ancestry, owner)); }
pub(crate) fn ancestors(owner: &str) { note(|inputs| record_name(&mut inputs.ancestry, owner)); }
pub(crate) fn lookup(owner: &str, selector: &str, implicit: bool, optional: bool, internal: bool, chain: Option<&[String]>) {
    note(|inputs| {
        inputs.methods.insert((owner.into(), selector.into(), implicit, optional, internal, chain.map(<[_]>::to_vec)));
    });
}
pub(crate) fn constant(owner: &str, name: &str, qualified: bool) {
    note(|inputs| { inputs.qualified.insert((owner.into(), name.into(), qualified)); });
}
pub(crate) fn resolve(rid: u64, name: &str, owner: Option<&str>) {
    note(|inputs| { inputs.constants.insert((rid, name.into(), owner.map(Into::into))); });
}

// position is the offset in the concatenated RITE file. Local PCs,
// operands, child records and handlers must still match exactly.
pub(crate) fn body_key(row: &Json) -> Vec<u8> {
    let fields: Vec<_> = row.as_object().expect("validated record").iter()
        .filter(|(key, _)| *key != "position" && *key != "id").collect();
    serde_json::to_vec(&fields).expect("JSON record")
}

type Bytes = Rc<[u8]>;

fn encode(value: impl Serialize) -> Result<Bytes, &'static str> {
    serde_json::to_vec(&value).map(Into::into).map_err(|_| "unrepresentable_input")
}

struct SourceRow {
    targets: Vec<u64>,
    body: Bytes,
    scope: Bytes,
}

// A batch borrows exactly one immutable image and its correspondence.
// Evidence can outlive the batch, but cannot keep the old World alive.
// Reuse the ordered bytes themselves, never a digest as proof of equality.
pub(crate) struct Observations<'a> {
    world: &'a World,
    links: &'a links::Links,
    globals: Option<Bytes>,
    sources: BTreeMap<u64, SourceRow>,
    objects: BTreeMap<u64, (Option<u64>, Bytes)>,
    classes: BTreeMap<String, Bytes>,
}

impl<'a> Observations<'a> {
    pub(crate) fn new(world: &'a World, links: &'a links::Links) -> Self {
        Self {
            world, links, globals: None, sources: BTreeMap::new(), objects: BTreeMap::new(),
            classes: BTreeMap::new(),
        }
    }

    fn globals(&mut self) -> Result<Bytes, &'static str> {
        if let Some(bytes) = &self.globals { return Ok(bytes.clone()); }
        let keys = ["global_variables", "scalar_constants", "main_object_id", "extension_adapters",
            "extension_methods", "request_field_names", "required_request_fields", "optional_request_fields", "request_fields_utf8"];
        let bytes = encode(keys.map(|key| &self.world.snapshot[key]))?;
        self.globals = Some(bytes.clone());
        Ok(bytes)
    }

    fn object(&mut self, id: u64) -> Result<(Option<u64>, Bytes), &'static str> {
        if let Some(row) = self.objects.get(&id) { return Ok(row.clone()); }
        let object = self.world.objects.0.get(&id);
        let capture = self.world.capture_entries.get(&id);
        let row = if let Some(obj) = object.filter(|row| row["method_value"]["irep"].is_u64()) {
            // Method equality uses the body and closure, independently
            // of the definition counter assigned by the Box.
            let mut normalized = obj.clone();
            let method = &mut normalized["method_value"];
            let rid = self.links.original(method["irep"].as_u64().unwrap())?;
            method["irep"] = rid.into();
            method.as_object_mut().unwrap().remove("definition_token");
            (Some(rid), encode((normalized, capture))?)
        } else {
            (None, encode((object, capture))?)
        };
        self.objects.insert(id, row.clone());
        Ok(row)
    }

    // Validate fixed calls before translating their targets. Save the
    // edges too: a cache hit must still visit every lexical descendant
    // and inlined callee in the requesting group's own dependency set.
    fn source(&mut self, rid: u64) -> Result<&SourceRow, &'static str> {
        use std::collections::btree_map::Entry;
        let entry = match self.sources.entry(rid) {
            Entry::Occupied(row) => return Ok(row.into_mut()),
            Entry::Vacant(row) => row,
        };
        let actual = self.links.current(rid)?;
        let source = self.world.records.get(&actual).ok_or("unknown_source")?;
        let mut linked = source.clone();
        let mut targets = Vec::new();
        for (i, child) in source["children"].as_array().into_iter().flatten().enumerate() {
            let id = child.as_u64().ok_or("invalid_child")?;
            let prior = self.links.original(id)?;
            targets.push(prior);
            if prior != id { Rc::make_mut(&mut linked)["children"][i] = prior.into(); }
        }
        for (i, op) in source["instructions"].as_array().into_iter().flatten().enumerate() {
            let Some(fixed) = op.get("core_fixed").filter(|v| !v.is_null()) else { continue };
            let name = fixed["name"].as_str().ok_or("invalid_fixed")?;
            if fixed != &self.world.snapshot["core_fixed_definitions"][name] { return Err("fixed"); }
            let id = fixed["id"].as_u64().ok_or("invalid_fixed")?;
            let prior = self.links.original(id)?;
            targets.push(prior);
            if prior != id { Rc::make_mut(&mut linked)["instructions"][i]["core_fixed"]["id"] = prior.into(); }
        }
        let key = actual.to_string();
        let scope = encode(["irep_nesting", "irep_owners", "source_record_paths"].map(|table| &self.world.snapshot[table][&key]))?;
        Ok(entry.insert(SourceRow { targets, body: body_key(&linked).into(), scope }))
    }
}

impl Inputs {
    pub(crate) fn forward(&self) {
        note(|outer| self.merge_into(outer));
        if !self.regexps.is_empty() {
            note_all(|outer| {
                if outer.first == usize::MAX { outer.opaque = true; }
                else { outer.regexps.extend(self.regexps.clone()); }
            });
        }
    }

    fn merge_into(&self, outer: &mut Self) {
        outer.sites.extend(&self.sites);
        outer.constant_names.extend(self.constant_names.iter().cloned());
        outer.features.extend(self.features.iter().cloned());
        outer.core_contracts.extend(self.core_contracts.iter().cloned());
        outer.projections.include(&self.projections);
        outer.heap_read |= self.heap_read;
        outer.observed_bounds.extend(&self.observed_bounds);
        outer.heap_writes.extend(&self.heap_writes);
        outer.binding_tags |= self.binding_tags;
        outer.throw_targets |= self.throw_targets;
        outer.inline_policy |= self.inline_policy;
        outer.records.extend(&self.records);
        outer.environments.extend(&self.environments);
        outer.header_plans.extend(self.header_plans.iter().cloned());
        outer.forwarding.extend(&self.forwarding);
        outer.objects.extend(&self.objects);
        outer.representations.include(&self.representations);
        outer.classes.extend(self.classes.iter().cloned());
        outer.presence.extend(self.presence.iter().cloned());
        outer.methods.extend(self.methods.iter().cloned());
        outer.constants.extend(self.constants.iter().cloned());
        outer.qualified.extend(self.qualified.iter().cloned());
        outer.variable_ancestry.extend(self.variable_ancestry.iter().cloned());
        outer.ancestry.extend(self.ancestry.iter().cloned());
    }

    // Keep just the answers, not the captured heap, dispatch caches or IR.
    // This is also used to validate a new image. Constant queries here are
    // non-loading probes, even for a formerly absent constant.
    pub(crate) fn observe(&self, world: &World) -> Result<Evidence, &'static str> {
        self.observe_in(&mut Observations::new(world, &links::Links::default()))
    }

    pub(crate) fn translate(&mut self, links: &links::Links) -> Result<(), &'static str> {
        self.projections.relink(links)?;
        self.representations.relink(links)?;
        self.observed_bounds = self.observed_bounds.iter().map(|s| s.relink(links)).collect::<Result<_, _>>()?;
        self.heap_writes = self.heap_writes.iter().map(|s| s.relink(links)).collect::<Result<_, _>>()?;
        self.records = self.records.iter().map(|&id| links.current(id)).collect::<Result<_, _>>()?;
        self.environments = self.environments.iter().map(|&rid| links.current(rid)).collect::<Result<_, _>>()?;
        self.header_plans = self.header_plans.iter().map(|(rid, key, runtime)| {
            Ok((links.current(*rid)?, key.clone(), *runtime))
        }).collect::<Result<_, &'static str>>()?;
        self.forwarding = self.forwarding.iter().map(|&(a,b)| {
            Ok((links.current(a)?, links.current(b)?))
        }).collect::<Result<_, &'static str>>()?;
        self.sites = self.sites.iter().map(|&(rid, pc)| Ok((links.current(rid)?, pc))).collect::<Result<_, _>>()?;
        self.constants = self.constants.iter().map(|(rid, name, owner)| {
            Ok((links.current(*rid)?, name.clone(), owner.clone()))
        }).collect::<Result<_, _>>()?;
        Ok(())
    }

    // Compare answers in the previous image's coordinates. In particular
    // a newly linked method occupying the old ID cannot stand in for it.
    #[cfg(test)]
    fn observe_linked(&self, world: &World, links: &links::Links) -> Result<Evidence, &'static str> {
        self.observe_in(&mut Observations::new(world, links))
    }

    pub(crate) fn observe_in(&self, batch: &mut Observations<'_>) -> Result<Evidence, &'static str> {
        if self.opaque { return Err("opaque_dependency"); }
        let mut world = batch.world.clone();
        let links = batch.links;
        let mut rows = vec![("global", batch.globals()?)];
        macro_rules! row {
            ($kind:literal, $value:expr) => { rows.push(($kind, encode(&$value)?)) };
        }
        let mut records = self.records.clone();
        for &id in &self.objects {
            let (method, row) = batch.object(id)?;
            records.extend(method);
            rows.push(("object", row));
        }
        for name in &self.classes {
            let row = match batch.classes.get(name) {
                Some(bytes) => bytes.clone(),
                None => {
                    let bytes = encode(world.classes.0.get(name))?;
                    batch.classes.insert(name.clone(), bytes.clone());
                    bytes
                }
            };
            rows.push(("class", row));
        }
        for (owner, selector) in &self.presence {
            row!("method_presence", world.method_presence(owner, selector));
        }
        for owner in &self.variable_ancestry {
            row!("variable_ancestor", world.variable_ancestors(owner));
        }
        for owner in &self.ancestry {
            row!("ancestor", world.ancestor_chain(owner));
        }
        for feature in &self.features {
            row!("loaded_feature", world.snapshot["loaded_features"][feature] == true);
        }
        for name in &self.constant_names {
            row!("constant_presence", world.has_constant_named(name));
        }
        for &(rid, pc) in &self.sites {
            let actual = links.current(rid)?;
            let record = world.records.get(&actual).ok_or("missing_site")?;
            if record["generated_sites"].is_array() { continue; }
            let site = world.source_query_site(actual, pc)?;
            // Keep all operands checked by queries.rs. The enclosing
            // file's checksum also covers unrelated definitions.
            row!("query_site", (rid, pc, [
                &site["kind"], &site["synthetic_name"], &site["token"], &site["source_path"],
                &site["constant"], &site["method"], &site["instance_variable"], &site["receiver_kind"],
                &site["start_offset"], &site["encoding"], &site["options"], &site["interpolated"],
            ]));
        }
        let mut contracts = self.core_contracts.clone();
        for (owner, name, implicit, optional, internal, chain) in &self.methods {
            let result = world.lookup(owner, name, *implicit, *optional, *internal, chain.as_deref());
            if let Ok(Some((rid, closure, entry))) = &result {
                if !closure.is_null() {
                    // A cached lookup may not have read the environment
                    // through Table. Validate the full chain even on a hit.
                    let (id, object) = world.closure(closure, *rid).map_err(|_| "closure")?;
                    row!("closure", (id, object));
                    let mut parent = if object["env"].is_null() { None }
                        else { Some(object["env"]["ref"].as_u64().ok_or("closure")?) };
                    let mut seen = BTreeSet::new();
                    while let Some(id) = parent {
                        if !seen.insert(id) { return Err("cyclic_environment"); }
                        let env = world.saved_environment(id).map_err(|_| "closure")?;
                        row!("environment", (world.objects.0.get(&id), env.locals, world.capture_entries.get(&id)));
                        for (_, cell) in env.cells {
                            row!("cell", world.objects.0.get(&cell));
                        }
                        parent = env.parent;
                    }
                }
                if world.snapshot["core_methods"][entry].as_u64() == Some(*rid) {
                    row!("core_method", entry);
                    contracts.insert(entry.clone());
                } else {
                    let original = links.original(*rid)?;
                    row!("method", (original, closure, entry));
                    records.insert(original);
                    row!("core_definition", world.snapshot["core_methods"][entry]);
                }
                for key in ["method_definition_names", "method_visibility", "method_native_aliases"] {
                    row!("definition", world.snapshot[key][entry]);
                }
            } else {
                row!("method", result);
            }
        }
        // An unexecuted child can change its parent's captured slots.
        let mut pending: Vec<_> = records.iter().copied().collect();
        let mut named = Vec::new();
        for entry in contracts {
            let rid = world.snapshot["core_methods"][&entry].as_u64().ok_or("missing_core")?;
            let rid = links.original(rid)?;
            pending.push(rid);
            named.push((Some(entry), rid));
        }
        while let Some(rid) = pending.pop() {
            for &target in &batch.source(rid)?.targets {
                if records.insert(target) { pending.push(target); }
            }
        }
        for (entry, rid) in named.into_iter().chain(records.into_iter().map(|rid| (None, rid))) {
            match entry {
                Some(name) => row!("core_contract", name),
                None => row!("source_id", rid),
            }
            let source = batch.source(rid)?;
            rows.push(("source", source.body.clone()));
            rows.push(("lexical_scope", source.scope.clone()));
        }
        let constants = self.constants.iter().map(|(rid, name, owner)| {
            Ok(world.resolve_constant(links.current(*rid)?, name, owner.as_deref()))
        }).collect::<Result<_, &'static str>>()?;
        for (owner, name, qualified) in &self.qualified {
            row!("qualified_constant", world.constant(owner, name, *qualified));
        }
        Ok(Evidence {
            classes: world.runtime_classes, headers: world.repeated_header_fields, fiber: world.current_fiber,
            exceptions: world.native_exception_codes, symbols: world.symbols, rows, constants,
        })
    }

    #[cfg(test)]
    fn check(&self, old: &World, new: &World) -> Result<(), &'static str> {
        self.observe(old)?.check(&self.observe(new)?)
    }
}

#[derive(Debug)]
pub(crate) struct Evidence {
    classes: crate::runtime_classes::RuntimeClasses,
    headers: bool,
    fiber: Result<Option<u64>, ()>,
    exceptions: Rc<std::collections::HashMap<String, u32>>,
    symbols: Rc<std::collections::HashMap<u64, Rc<str>>>,
    rows: Vec<(&'static str, Bytes)>,
    constants: Vec<Result<crate::value::Value, String>>,
}

impl Evidence {
    pub(crate) fn check(&self, next: &Self) -> Result<(), &'static str> {
        if self.classes != next.classes || self.headers != next.headers || self.fiber != next.fiber
            || self.exceptions != next.exceptions
            || self.symbols.iter().any(|(id, name)| next.symbols.get(id) != Some(name))
        { return Err("layout"); }
        for (old, new) in self.rows.iter().zip(&next.rows) {
            if old != new { return Err(old.0); }
        }
        if self.rows.len() != next.rows.len() { return Err("source"); }
        if self.constants != next.constants { return Err("constant"); }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn image() -> World {
        let mut world = World::new(json!({
            "classes": {"Object":{"id":1}, "A":{"id":2,"super":1,"constants":{"Limit":3}}},
            "objects": [{"id":1,"ivars":{"@n":1}}, {"id":2,"ivars":{"@n":2}}],
            "ireps": [{"id":3},{"id":4}],
            "methods": {"Object#helper":4}
        })).unwrap();
        world.cache_analysis();
        world
    }

    #[test]
    fn replay_checks_only_the_features_queried_by_require() {
        let old = image();
        start(3, 0);
        feature("parser");
        let inputs = finish();
        let mut changed = image();
        Rc::make_mut(&mut changed.snapshot)["loaded_features"] = json!({"other": true});
        assert!(inputs.check(&old, &changed).is_ok());
        Rc::make_mut(&mut changed.snapshot)["loaded_features"]["parser"] = json!(true);
        assert!(inputs.check(&old, &changed).is_err());
    }

    #[test]
    fn validates_cached_lookups_and_negative_queries_across_a_relink() {
        let mut old = image();
        // Prime the dispatch cache before entering the body.
        old.lookup("A", "helper", false, true, false, None).unwrap();
        start(3, 0);
        old.lookup("A", "helper", false, true, false, None).unwrap();
        assert!(!old.method_presence("A", "later").unwrap().0);
        assert_eq!(old.constant("A", "Limit", false).unwrap(), Some(json!(3)));
        let _ = old.objects.get(&1);
        let inputs = finish();
        let mut changed = image();
        Rc::make_mut(&mut changed.objects)[&2]["ivars"]["@n"] = json!(9);
        assert!(inputs.check(&old, &changed).is_ok());
        Rc::make_mut(&mut changed.objects)[&1]["ivars"]["@n"] = json!(9);
        assert!(inputs.check(&old, &changed).is_err());
        let mut changed = image();
        Rc::make_mut(&mut changed.snapshot)["methods"]["A#later"] = json!(3);
        assert!(inputs.check(&old, &changed).is_err());
        let mut changed = image();
        Rc::make_mut(&mut changed.snapshot)["methods"]["A#helper"] = json!(3);
        assert!(inputs.check(&old, &changed).is_err());
        let mut changed = image();
        Rc::make_mut(&mut changed.classes)["A"]["constants"]["Limit"] = json!(4);
        assert!(inputs.check(&old, &changed).is_err());
    }

    #[test]
    fn intrinsic_contracts_follow_the_entry_but_still_compare_code_and_scope() {
        let mut old = image();
        Rc::make_mut(&mut old.snapshot)["core_methods"] = json!({"String#empty?": 4});
        let mut next = old.clone();
        Rc::make_mut(&mut next.snapshot)["core_methods"]["String#empty?"] = json!(8);
        next.records.remove(&4);
        next.records.insert(8, Rc::new(json!({"id":8,"position":40})));
        start(3, 0);
        core_contract("String#empty?");
        let inputs = finish();
        inputs.check(&old, &next).unwrap();
        let mut direct = inputs.clone();
        direct.records.insert(4);
        assert!(direct.check(&old, &next).is_err());
        let mut changed = next.clone();
        Rc::make_mut(&mut changed.snapshot)["irep_owners"] = json!({"8":"Other"});
        assert_eq!(inputs.check(&old, &changed), Err("lexical_scope"));
        next.records.insert(8, Rc::new(json!({"id":8,"nregs":7})));
        assert_eq!(inputs.check(&old, &next), Err("source"));
    }

    fn linked_image(id: u64, literal: &str, token: &str) -> World {
        World::new(json!({
            "classes": {"Object":{"id":1}},
            "objects": [],
            "ireps": [{"id":id,"children":[id + 1]}, {"id":id + 1,"pool":[literal]}],
            "source_query_sites": [{"irep":id + 1,"pc":0,"token":token}],
            "methods": {"Object#helper":id, "Object#alias":id}
        })).unwrap()
    }

    #[test]
    fn moved_methods_require_matching_children_and_query_sites_on_every_link() {
        let mut old = linked_image(3, "abc", "ivar");
        start(3, 0);
        old.lookup("Object", "helper", false, false, false, None).unwrap().unwrap();
        site(4, 0);
        let mut inputs = finish();
        let check = |new: &World| {
            let links = links::Definitions::capture(&old).link(new);
            inputs.observe(&old)?.check(&inputs.observe_linked(new, &links)?)
        };
        let next = linked_image(4, "abc", "ivar");
        check(&next).unwrap();
        assert_eq!(check(&linked_image(4, "XYZ", "ivar")), Err("source"));
        assert_eq!(check(&linked_image(4, "abc", "other")), Err("query_site"));
        let mut divergent = next.clone();
        Rc::make_mut(&mut divergent.snapshot)["methods"]["Object#alias"] = json!(6);
        assert_eq!(check(&divergent), Err("ambiguous_definition"));
        inputs.translate(&links::Definitions::capture(&old).link(&next)).unwrap();
        let last = linked_image(8, "abc", "ivar");
        let links = links::Definitions::capture(&next).link(&last);
        inputs.observe(&next).unwrap().check(&inputs.observe_linked(&last, &links).unwrap()).unwrap();
    }

    #[test]
    fn fixed_calls_follow_their_definitions_and_reject_different_targets() {
        let image = |id, op_id, value| World::new(json!({
            "classes": {}, "objects": [],
            "core_fixed_definitions": {"helper":{"id":id, "owner":"String", "name":"helper"}},
            "ireps": [
                {"id":1, "instructions":[{"core_fixed":{"id":op_id, "owner":"String", "name":"helper"}}]},
                {"id":id, "pool":[value]}
            ]
        })).unwrap();
        let old = image(4, 4, "a");
        start(1, 0);
        let inputs = finish();
        let check = |next: &World| {
            let links = links::Definitions::capture(&old).link(next);
            inputs.observe(&old)?.check(&inputs.observe_linked(next, &links)?)
        };
        check(&image(6, 6, "a")).unwrap();
        assert_eq!(check(&image(6, 4, "a")), Err("fixed"));
        assert_eq!(check(&image(6, 6, "b")), Err("source"));
    }

    #[test]
    fn defined_checks_do_not_load_an_added_constant() {
        let old = image();
        start(3, 0);
        assert!(!old.has_constant_named("Added"));
        let inputs = finish();
        let mut next = image();
        Rc::make_mut(&mut next.snapshot)["constant_autoloads"] = json!([{"name":"Other"}]);
        inputs.check(&old, &next).unwrap();
        Rc::make_mut(&mut next.snapshot)["constant_autoloads"] = json!([{"name":"Added"}]);
        assert_eq!(inputs.check(&old, &next), Err("constant_presence"));
    }

    #[test]
    fn an_absent_throw_target_still_pins_the_surrounding_catch_context() {
        let m = crate::machine::Machine::new(World::new(json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap()).unwrap();
        start(3, 0);
        start(4, 1);
        assert!(!crate::native_transfers::has_target(&m, "escape"));
        assert!(finish().throw_targets);
        assert!(finish().throw_targets);
        start(3, 0);
        let _ = crate::native_transfers::targets(&m);
        assert!(finish().throw_targets);
    }

    #[test]
    fn a_fresh_sibling_is_external_only_to_the_inner_solve() {
        start(3, 0);
        start(4, 2);
        pending(1, 7, 5);
        pending(1, 7, 5);
        environment(9);
        let child = finish();
        let parent = finish();
        assert!(!child.opaque && !parent.opaque);
        assert_eq!(child.pending, BTreeMap::from([(1, 7)]));
        assert!(parent.pending.is_empty());
        assert!(parent.records.contains(&5));
        assert_eq!(parent.environments, BTreeSet::from([9]));
    }

    #[test]
    fn a_pending_callee_cannot_change_incarnation_or_publication() {
        let published = Rc::new(crate::plan::Plan::default());
        start(4, 2);
        pending(1, 7, 5);
        pending(1, 8, 5);
        assert!(finish().opaque);
        start(4, 2);
        pending(1, 7, 5);
        native(1, Some(&published));
        assert!(finish().opaque);
        start(4, 2);
        native(1, Some(&published));
        pending(1, 7, 5);
        assert!(finish().opaque);
        start(4, usize::MAX);
        pending(1, 7, 5);
        assert!(finish().opaque);
    }

    #[test]
    fn repeated_calls_to_the_same_slot_require_the_same_publication() {
        let prior = Rc::new(crate::plan::Plan::default());
        let replacement = Rc::new(crate::plan::Plan::default());
        start(4, 1);
        native(0, Some(&prior));
        native(0, Some(&prior));
        let group = finish();
        assert!(!group.opaque);
        assert!(group.external[&0].ptr_eq(&Rc::downgrade(&prior)));
        start(4, 1);
        native(0, Some(&prior));
        native(0, Some(&replacement));
        assert!(finish().opaque);
    }

    #[test]
    fn a_saved_method_tracks_the_body_instead_of_the_box_counter() {
        let method = |id, token, literal| World::new(json!({
            "classes": {}, "methods":{"A#run":id},
            "objects":[{"id":1, "kind":"Instance", "class":"UnboundMethod",
                "method_value":{"irep":id, "definition_token":token, "selector":"run"}}],
            "ireps":[{"id":1}, {"id":id,"pool":[literal]}]
        })).unwrap();
        let old = method(3, 20, "one");
        start(1, 0);
        object(1);
        let inputs = finish();
        let check = |next: &World| {
            let links = links::Definitions::capture(&old).link(next);
            inputs.observe(&old)?.check(&inputs.observe_linked(next, &links)?)
        };
        check(&method(5, 22, "one")).unwrap();
        assert_eq!(check(&method(5, 22, "two")), Err("source"));
    }

    #[test]
    fn failed_child_and_cache_hit_keep_reads_on_both_sides_of_invalidation() {
        let world = image();
        start(4, 1);
        let _ = world.objects.get(&1);
        let cached = finish();
        start(3, 0);
        start(4, 1);
        start(4, 2);
        inherit(Some(&cached));
        // This publication lies outside both descendants, but inside
        // their enclosing solve. Neither child can publish on its own.
        native(0, None);
        let _ = world.objects.get(&2);
        assert!(finish().opaque);
        assert!(finish().opaque);
        let root = finish();
        assert!(!root.opaque);
        assert_eq!(root.objects, BTreeSet::from([1, 2]));
        assert_eq!(root.records, BTreeSet::from([3, 4]));
    }

    #[test]
    fn a_batch_shares_source_bytes_but_validates_children_for_every_root() {
        let old = linked_image(3, "first", "ivar");
        let links = links::Links::default();
        let mut batch = Observations::new(&old, &links);
        start(3, 0);
        let inputs = finish();
        let first = inputs.observe_in(&mut batch).unwrap();
        let second = inputs.observe_in(&mut batch).unwrap();
        let sources = |e: &Evidence| e.rows.iter().filter(|r| r.0 == "source")
            .map(|r| r.1.clone()).collect::<Vec<_>>();
        assert_eq!(batch.sources.len(), 2);
        assert_eq!(sources(&second).len(), 2);
        assert!(sources(&first).iter().zip(sources(&second)).all(|(a, b)| Rc::ptr_eq(a, &b)));
        let new = linked_image(3, "second", "ivar");
        assert_eq!(second.check(&inputs.observe(&new).unwrap()), Err("source"));
    }

    #[test]
    fn duplicate_query_sites_are_ambiguous_only_for_their_own_address() {
        let mut world = linked_image(3, "first", "ivar");
        Rc::make_mut(&mut world.snapshot)["source_query_sites"] = json!([
            {"irep":4, "pc":0}, {"irep":4, "pc":1}, {"irep":4, "pc":0},
        ]);
        world.cache_analysis();
        assert!(world.source_query_site(4, 1).is_ok());
        assert_eq!(world.source_query_site(4, 0), Err("ambiguous_site"));
        assert_eq!(world.source_query_site(3, 0), Err("missing_site"));
        let mut new = world.clone();
        Rc::make_mut(&mut new.snapshot)["source_query_sites"] = json!([{"irep":4, "pc":0}]);
        assert!(new.source_query_site(4, 0).is_ok());
        assert_eq!(new.source_query_site(4, 1), Err("missing_site"));
    }

    #[test]
    fn nested_groups_propagate_even_reads_that_fold_to_constants() {
        let old = image();
        start(3, 0);
        start(4, 1);
        let _ = &old.objects[&2];
        native(0, None);
        let inner = finish();
        let outer = finish();
        assert!(inner.opaque);
        assert!(!outer.opaque);
        let mut changed = image();
        Rc::make_mut(&mut changed.objects)[&2]["ivars"]["@n"] = json!(5);
        assert!(outer.check(&old, &changed).is_err());
    }
}
