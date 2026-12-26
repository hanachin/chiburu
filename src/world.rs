use indexmap::{IndexMap, IndexSet};
use serde_json::Value as J;
use std::{
    cell::RefCell,
    collections::{HashMap, HashSet},
    rc::Rc,
};

/// Only the command-line build driver can resume the captured Box. The
/// library and standalone compilation of a prepared image stay closed.
pub static LOAD_REQUEST: std::sync::OnceLock<fn(&J)> = std::sync::OnceLock::new();

type LookupFlags = (bool, bool, bool);
type MethodLookup = Result<Option<(u64, J, String)>, String>;
type MethodCache = HashMap<String, HashMap<String, HashMap<LookupFlags, MethodLookup>>>;
type ConstantLookup = Result<crate::value::Value, String>;
type ConstantCache<K> = HashMap<K, HashMap<String, ConstantLookup>>;
type AncestorChain = Rc<[String]>;

#[derive(Clone, Debug)]
struct DispatchScope {
    snapshot: Rc<J>,
    objects: Rc<crate::load_hints::inputs::Table<u64>>,
    records: im_rc::HashMap<u64, Rc<J>>,
}

pub(crate) struct SavedMethod<'a> {
    pub rid: u64,
    pub owner: &'a str,
    pub selector: &'a str,
    pub closure: &'a J,
}

pub(crate) struct SavedEnvironment {
    pub locals: usize,
    pub parent: Option<u64>,
    pub cells: Vec<(usize, u64)>,
}

#[derive(Debug, Default)]
struct AnalysisCaches {
    delegate_reads: HashMap<u64, (Rc<crate::flow::Record>, Option<Rc<crate::middleware_reads::Summary>>)>,
    call_operands: HashMap<(u64, usize), (Rc<crate::flow::Record>, Option<Rc<crate::call_operands::Setup>>)>,
    methods: MethodCache,
    delegation: crate::host_delegation::Cache,
    presence: HashMap<String, HashMap<String, (bool, String)>>,
    lexical_constants: ConstantCache<u64>,
    qualified_constants: ConstantCache<String>,
    ancestry: HashMap<String, AncestorChain>,
    query_sites: Option<HashMap<(u64, u64), Option<usize>>>,
}

#[derive(Clone, Debug)]
pub struct World {
    pub snapshot: Rc<J>,
    pub(crate) runtime_classes: crate::runtime_classes::RuntimeClasses,
    pub(crate) repeated_header_fields: bool,
    pub(crate) request_method_owners: im_rc::HashMap<String, String>,
    pub(crate) request_classes: im_rc::HashSet<String>,
    pub(crate) request_dispatch_changed: bool,
    pub(crate) request_constants_changed: bool,
    pub(crate) request_lexical: im_rc::HashMap<u64, Vec<String>>,
    pub(crate) request_singletons: im_rc::HashMap<String, crate::value::Value>,
    pub(crate) request_closures: im_rc::HashMap<u64, (crate::value::Value, String)>,
    pub objects: Rc<crate::load_hints::inputs::Table<u64>>,
    pub(crate) capture_entries: Rc<HashMap<u64, Rc<str>>>,
    pub(crate) current_fiber: Result<Option<u64>, ()>,
    pub records: im_rc::HashMap<u64, Rc<J>>,
    pub classes: Rc<crate::load_hints::inputs::Table<String>>,
    pub names: Rc<IndexMap<u64, String>>,
    pub(crate) native_exception_codes: Rc<HashMap<String, u32>>,
    pub(crate) symbols: Rc<HashMap<u64, Rc<str>>>,
    lexical_parents: Rc<HashMap<u64, Option<u64>>>,
    pub facts: im_rc::Vector<Rc<J>>,
    pub(crate) cursor_patterns: Rc<RefCell<crate::regexp_cursor_pattern::Cache>>,
    pub(crate) literal_regexp: Rc<RefCell<crate::regexp_constant_host::Cache>>,
    analysis_caches: Option<Rc<RefCell<AnalysisCaches>>>,
    dispatch_scope: Option<DispatchScope>,
    ancestry_scope: Option<(Rc<crate::load_hints::inputs::Table<String>>, Rc<IndexMap<u64, String>>)>,
}
impl World {
    pub fn new(snapshot: J) -> Result<Self, String> {
        let mut snapshot = crate::input::program_input(snapshot)?;
        if snapshot["method_closures"].as_object().is_some_and(|rows|
            rows.values().any(|row| row.get("request_closure").is_some()))
        {
            return Err("captured method closure uses a request-only field".into());
        }
        let mut index = |name: &str| -> Result<IndexMap<u64, J>, String> {
            let J::Array(rows) = snapshot[name].take() else {
                return Err(format!("missing {name}"));
            };
            let mut by_id = IndexMap::with_capacity(rows.len());
            for row in rows {
                let id = row["id"].as_u64().ok_or("missing object id")?;
                if by_id.insert(id, row).is_some() {
                    return Err(format!("duplicate {name} ID: {id}"));
                }
            }
            Ok(by_id)
        };
        let objects = index("objects")?;
        let records = index("ireps")?;
        // A lexical environment shared by closures has one stable method owner
        // only when every referring closure records the same entry.
        let mut entries: HashMap<u64, Option<&str>> = HashMap::new();
        for closure in objects.values().filter(|object| object["kind"] == "Closure") {
            let Some(id) = closure["env"]["ref"].as_u64() else { continue };
            let entry = closure["defined_super_method_entry"].as_str();
            entries.entry(id).and_modify(|prior| {
                if *prior != entry { *prior = None; }
            }).or_insert(entry);
        }
        let capture_entries = Rc::new(entries.into_iter().filter_map(|(id, name)| {
            let name = name?;
            let (owner, _) = name.split_once('#')?;
            snapshot["classes"].get(owner)?;
            Some((id, Rc::from(name)))
        }).collect());
        let current_fiber = {
            let mut fibers = objects.iter().filter(|(_, row)| row["guest_fiber_current"] == true);
            match fibers.next() {
                None => Ok(None),
                Some((&id, row)) if fibers.next().is_none() && row["class"] == "Fiber"
                    && row["kind"] == "Instance" && row["singleton_class"].is_null() => Ok(Some(id)),
                _ => Err(()),
            }
        };
        let J::Object(classes) = snapshot["classes"].take() else {
            return Err("missing classes".into());
        };
        let classes: IndexMap<String, J> = classes.into_iter().collect();
        let mut symbols = HashMap::new();
        if let J::Array(rows) = snapshot["symbols"].take() {
            symbols.reserve(rows.len());
            for row in rows {
                let id = row["id"].as_u64().ok_or("invalid saved symbol ID")?;
                let name = row["name"].as_str().ok_or("invalid saved symbol name")?;
                if symbols.insert(id, Rc::from(name)).is_some() {
                    return Err(format!("duplicate symbol ID: {id}"));
                }
            }
        }
        let names: IndexMap<_, _> = classes
            .iter()
            .filter_map(|(n, c)| c["id"].as_u64().map(|id| (id, n.clone())))
            .collect();
        let mut exception_classes: Vec<_> = names.iter().filter(|&(id, _)| {
            let mut current = Some(*id);
            let mut seen = HashSet::new();
            while let Some(id) = current.filter(|id| seen.insert(*id)) {
                let Some(name) = names.get(&id) else { break };
                if name == "Exception" {
                    return true;
                }
                current = classes[name]["super"].as_u64();
            }
            false
        }).collect();
        exception_classes.sort_unstable_by_key(|&(&id, _)| id);
        let native_exception_codes = exception_classes.into_iter().enumerate()
            .map(|(index, (_, name))| (name.clone(), index as u32 + 1)).collect();
        let mut lexical_parents = HashMap::new();
        for (&id, record) in &records {
            if record["children"].as_array().is_none_or(Vec::is_empty) {
                continue;
            }
            for ins in record["instructions"].as_array().into_iter().flatten() {
                let operand = match ins["op"].as_str() {
                    Some("BLOCK" | "LAMBDA" | "EXEC") => 1,
                    Some("TDEF" | "SDEF") => 2,
                    _ => continue,
                };
                let index = ins["args"][operand]
                    .as_u64()
                    .ok_or("invalid lexical child index")? as usize;
                let child = record["children"][index]
                    .as_u64()
                    .ok_or("invalid lexical child record")?;
                lexical_parents
                    .entry(child)
                    .and_modify(|parent| {
                        if *parent != Some(id) {
                            *parent = None;
                        }
                    })
                    .or_insert(Some(id));
            }
        }
        Ok(Self {
            snapshot: Rc::new(snapshot),
            runtime_classes: Default::default(),
            repeated_header_fields: false,
            request_method_owners: Default::default(),
            request_classes: Default::default(),
            request_dispatch_changed: false,
            request_constants_changed: false,
            request_lexical: Default::default(),
            request_singletons: Default::default(),
            request_closures: Default::default(),
            objects: Rc::new(crate::load_hints::inputs::Table(objects)),
            capture_entries,
            current_fiber,
            records: records
                .into_iter()
                .map(|(id, r)| (id, Rc::new(r)))
                .collect(),
            classes: Rc::new(crate::load_hints::inputs::Table(classes)),
            names: Rc::new(names),
            native_exception_codes: Rc::new(native_exception_codes),
            symbols: Rc::new(symbols),
            lexical_parents: Rc::new(lexical_parents),
            facts: Default::default(),
            cursor_patterns: Default::default(),
            literal_regexp: Default::default(),
            analysis_caches: None,
            dispatch_scope: None,
            ancestry_scope: None,
        })
    }
    pub(crate) fn cache_analysis(&mut self) {
        // The admitted application shares an immutable dispatch world across
        // branches. The application retains its admission facts separately.
        self.analysis_caches = Some(Default::default());
        self.dispatch_scope = Some(DispatchScope {
            snapshot: self.snapshot.clone(),
            objects: self.objects.clone(),
            records: self.records.clone(),
        });
        self.ancestry_scope = Some((self.classes.clone(), self.names.clone()));
    }
    pub(crate) fn delegation_cache(&self) -> Option<std::cell::RefMut<'_, crate::host_delegation::Cache>> {
        let cache = self.analysis_caches.as_ref().filter(|_| self.dispatch_unchanged())?;
        Some(std::cell::RefMut::map(cache.borrow_mut(), |cache| &mut cache.delegation))
    }

    // The same structural site is checked by the live interpreter and
    // by the relinker. An ambiguous address must never pick a winner.
    pub(crate) fn source_query_site(&self, id: u64, pc: u64) -> Result<&J, &'static str> {
        let sites = self.snapshot["source_query_sites"].as_array().ok_or("missing_table")?;
        let address = |site: &J| Some((site["irep"].as_u64()?, site["pc"].as_u64()?));
        if let Some(cache) = self.analysis_caches.as_ref().filter(|_| {
            self.dispatch_scope.as_ref().is_some_and(|scope| Rc::ptr_eq(&scope.snapshot, &self.snapshot))
        }) {
            let mut cache = cache.borrow_mut();
            let index = cache.query_sites.get_or_insert_with(|| {
                let mut index = HashMap::new();
                for (i, site) in sites.iter().enumerate() {
                    if let Some(key) = address(site) {
                        index.entry(key).and_modify(|row| *row = None).or_insert(Some(i));
                    }
                }
                index
            });
            let row = index.get(&(id, pc)).ok_or("missing_site")?.ok_or("ambiguous_site")?;
            return Ok(&sites[row]);
        }
        let mut matches = sites.iter().filter(|site| address(site) == Some((id, pc)));
        let row = matches.next().ok_or("missing_site")?;
        if matches.next().is_some() { return Err("ambiguous_site"); }
        Ok(row)
    }

    pub fn ancestors(&self, owner: &str) -> Result<Vec<String>, String> {
        self.ancestor_chain(owner).map(|chain| chain.to_vec())
    }
    pub(crate) fn ancestor_chain(&self, owner: &str) -> Result<AncestorChain, String> {
        crate::load_hints::inputs::ancestors(owner);
        let cache = self.analysis_caches.as_ref().filter(|_| self.ancestry_unchanged());
        if let Some(chain) = cache.and_then(|cache| cache.borrow().ancestry.get(owner).cloned()) {
            return Ok(chain);
        }
        let chain: AncestorChain = self.walk(owner, &mut IndexSet::new(), &mut IndexSet::new(), false)?.into();
        if let Some(cache) = cache {
            cache.borrow_mut().ancestry.insert(owner.to_owned(), chain.clone());
        }
        Ok(chain)
    }
    pub(crate) fn variable_ancestors(&self, owner: &str) -> Result<Vec<String>, String> {
        crate::load_hints::inputs::variable_ancestors(owner);
        self.walk(owner, &mut IndexSet::new(), &mut IndexSet::new(), true)
    }
    fn ancestry_unchanged(&self) -> bool {
        self.ancestry_scope.as_ref().is_some_and(|(classes, names)| {
            Rc::ptr_eq(classes, &self.classes) && Rc::ptr_eq(names, &self.names)
        })
    }
    pub(crate) fn initialized_program_sha256(&self) -> Result<String, String> {
        use sha2::{Digest, Sha256};
        use std::io::{self, Write};

        #[derive(Default)]
        struct HashWriter(Sha256);

        impl Write for HashWriter {
            fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
                self.0.update(bytes);
                Ok(bytes.len())
            }

            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        let mut records: Vec<_> = self.records.iter().collect();
        records.sort_by_key(|(&id, _)| id);
        let mut hash = HashWriter::default();
        // Feed the digest in blocks instead of updating it once per JSON token.
        let mut writer = io::BufWriter::new(&mut hash);
        serde_json::to_writer(&mut writer, &(&self.snapshot, &self.objects, &self.classes, records))
            .map_err(|error| error.to_string())?;
        writer.into_inner().map_err(|error| error.to_string())?;
        Ok(format!("{:x}", hash.0.finalize()))
    }

    pub(crate) fn collect_probe_facts(&mut self) {
        self.analysis_caches = None;
        self.facts.clear();
    }

    pub(crate) fn dispatch_unchanged(&self) -> bool {
        self.ancestry_unchanged() && self.dispatch_scope.as_ref().is_some_and(|scope| {
            Rc::ptr_eq(&scope.snapshot, &self.snapshot)
                && Rc::ptr_eq(&scope.objects, &self.objects)
                && scope.records.ptr_eq(&self.records)
        })
    }
    fn walk(
        &self,
        owner: &str,
        active: &mut IndexSet<String>,
        local: &mut IndexSet<String>,
        variables: bool,
    ) -> Result<Vec<String>, String> {
        if active.contains(owner) {
            return Err("ancestor cycle".into());
        }
        if !local.insert(owner.into()) {
            return Ok(vec![]);
        }
        let c = self.classes.0.get(owner)
            .ok_or(format!("missing class: {owner}"))?;
        active.insert(owner.into());
        let mut result = vec![];
        if variables && c["prepends"].as_array().is_some_and(|modules| !modules.is_empty()) {
            // mruby keeps the class header's variable table in front of the
            // prepends, and visits the shared origin table again afterwards.
            result.push(owner.into());
        }
        for key in ["prepends", "self", "includes"] {
            if key == "self" {
                result.push(owner.into());
                continue;
            }
            if let Some(v) = c[key].as_array() {
                for item in v {
                    result.extend(self.walk(
                        item.as_str().ok_or("invalid ancestor")?,
                        active,
                        local,
                        variables,
                    )?);
                }
            }
        }
        if let Some(parent) = c["super"].as_u64().and_then(|id| self.names.get(&id)) {
            result.extend(self.walk(parent, active, &mut IndexSet::new(), variables)?)
        }
        active.shift_remove(owner);
        Ok(result)
    }
    pub(crate) fn method_presence(&self, owner: &str, name: &str) -> Result<(bool, String), String> {
        crate::load_hints::inputs::presence(owner, name);
        let cache = self.analysis_caches.as_ref().filter(|_| self.request_classes.is_empty() && self.dispatch_unchanged());
        if let Some(result) = cache.and_then(|cache| cache.borrow().presence.get(owner)?.get(name).cloned()) {
            return Ok(result);
        }
        let result = crate::reflection::presence_in(self, &self.ancestor_chain(owner)?, name)?;
        if let Some(cache) = cache {
            cache.borrow_mut().presence.entry(owner.to_owned()).or_default().insert(name.to_owned(), result.clone());
        }
        Ok(result)
    }

    pub fn lookup(
        &mut self,
        owner: &str,
        selector: &str,
        implicit: bool,
        optional: bool,
        internal: bool,
        chain: Option<&[String]>,
    ) -> MethodLookup {
        crate::load_hints::inputs::lookup(owner, selector, implicit, optional, internal, chain);
        if let Some(cache) = self.analysis_caches.clone().filter(|_| chain.is_none() && self.dispatch_unchanged()) {
            let flags = (implicit, optional, internal);
            if let Some(found) = cache
                .borrow()
                .methods
                .get(owner)
                .and_then(|methods| methods.get(selector))
                .and_then(|results| results.get(&flags))
                .cloned()
            {
                return found;
            }
            let found = self.lookup_uncached(owner, selector, implicit, optional, internal, None);
            cache
                .borrow_mut()
                .methods
                .entry(owner.to_owned())
                .or_default()
                .entry(selector.to_owned())
                .or_default()
                .insert(flags, found.clone());
            return found;
        }
        self.lookup_uncached(owner, selector, implicit, optional, internal, chain)
    }

    fn lookup_uncached(
        &mut self,
        owner: &str,
        selector: &str,
        implicit: bool,
        optional: bool,
        internal: bool,
        chain: Option<&[String]>,
    ) -> MethodLookup {
        let owned;
        let chain = match chain {
            Some(chain) => chain,
            None => {
                owned = self.ancestor_chain(owner)?;
                &owned
            }
        };
        let mut visibility: Option<String> = None;
        for candidate in chain {
            let c = &self.classes.0[candidate];
            let key = format!("{candidate}#{selector}");
            if visibility.is_none() {
                visibility = self.snapshot["method_visibility"][&key]
                    .as_str()
                    .map(str::to_owned)
            }
            for field in ["undefined_methods", "removed_native_methods"] {
                if c[field]
                    .as_array()
                    .is_some_and(|v| v.iter().any(|x| x.as_str() == Some(selector)))
                {
                    return Err(format!("{field}: {key}"));
                }
            }
            let alias = &self.snapshot["method_native_aliases"][&key];
            let rid = self.snapshot["methods"][&key].as_u64();
            // The native collection constructors precede inherited Class#[].
            let bracket_constructor = selector == "[]"
                && matches!(candidate.as_str(), "SingletonClass:Array" | "SingletonClass:Hash")
                && c["singleton_of"].as_str().is_some_and(|name|
                    candidate.strip_prefix("SingletonClass:") == Some(name));
            let native_scanner = candidate == "StringScanner" && crate::string_scanner::native_method(c, selector);
            if alias.is_null() && rid.is_none() && !bracket_constructor && !native_scanner {
                continue;
            }
            let v = visibility.as_deref().unwrap_or("public");
            if !internal && v != "public" && !(implicit && (v == "private" || v == "protected")) {
                return Err("method visibility".into());
            }
            if !alias.is_null() {
                return Err(format!("native alias: {key}"));
            }
            if (bracket_constructor || native_scanner) && rid.is_none() {
                return Ok(None);
            }
            let Some(rid) = rid else { unreachable!("selected Ruby method") };
            if !self.records.contains_key(&rid) {
                return Err("missing method body".into());
            }
            let closure = self.snapshot["method_closures"][&key].clone();
            if !closure.is_null() && !closure["request_closure"].as_u64()
                .is_some_and(|id| self.request_closures.contains_key(&id))
            {
                self.closure(&closure, rid)?;
            }
            if self.analysis_caches.is_none() {
                self.facts.push_back(
                    Rc::new(serde_json::json!({"kind":"method","entry":key,"irep":rid,"closure":closure})),
                );
            }
            return Ok(Some((rid, closure, key)));
        }
        if !internal
            && visibility.as_deref().is_some_and(|v| {
                v != "public" && !(implicit && (v == "private" || v == "protected"))
            })
        {
            return Err("native visibility".into());
        }
        if optional {
            Ok(None)
        } else {
            Err(format!("method missing: {owner}#{selector}"))
        }
    }

    pub(crate) fn saved_reference(&self, value: &J) -> Result<(u64, &J), String> {
        let id = value.as_object().filter(|fields| fields.len() == 1)
            .and_then(|fields| fields.get("ref")).and_then(J::as_u64)
            .ok_or("invalid saved reference")?;
        Ok((id, self.objects.get(&id).ok_or("invalid saved reference")?))
    }

    pub(crate) fn saved_method(&self, id: u64, bound: bool) -> Result<SavedMethod<'_>, String> {
        let object = self.objects.get(&id).ok_or("saved Method missing")?;
        let value = &object["method_value"];
        let class = if bound { "Method" } else { "UnboundMethod" };
        if object["kind"] != "Instance"
            || object["class"] != class
            || !object["singleton_class"].is_null()
            || value["bound"].as_bool() != Some(bound)
            || ["native", "native_target", "missing_proxy", "ruby2_keywords"]
                .iter().any(|key| !matches!(value[*key], J::Null | J::Bool(false)))
        {
            return Err("saved Method must own a plain Ruby body".into());
        }
        let rid = value["irep"].as_u64().filter(|rid| self.records.contains_key(rid))
            .ok_or("saved Method body missing")?;
        let owner = value["owner"].as_str().filter(|owner| self.classes.contains_key(*owner))
            .ok_or("saved Method owner")?;
        let selector = value["selector"].as_str().ok_or("saved Method selector")?;
        let closure = if value["body"].is_null() {
            &self.snapshot["method_closures"][format!("{owner}#{selector}")]
        } else {
            &value["body"]
        };
        if !closure.is_null() {
            self.closure(closure, rid)?;
        }
        Ok(SavedMethod { rid, owner, selector, closure })
    }

    pub(crate) fn closure(&self, value: &J, rid: u64) -> Result<(u64, &J), String> {
        let (id, object) = self.saved_reference(value)?;
        if object["kind"] != "Closure" || object["irep"].as_u64() != Some(rid) {
            return Err("saved closure method body mismatch".into());
        }
        Ok((id, object))
    }

    pub(crate) fn saved_environment(&self, id: u64) -> Result<SavedEnvironment, String> {
        let object = self.objects.get(&id).ok_or("captured environment missing")?;
        if object["kind"] != "Env" || object["closed"] != true {
            return Err("captured environment must be closed".into());
        }
        let locals = object["scope_irep"].as_u64().and_then(|scope| self.records.get(&scope))
            .and_then(|record| record["nlocals"].as_u64())
            .filter(|locals| *locals <= 65536)
            .ok_or("capture lexical scope missing or invalid")? as usize;
        let parent = if object["parent"].is_null() {
            None
        } else {
            Some(self.saved_reference(&object["parent"])?.0)
        };
        let rows = object["cells"].as_array().ok_or("captured environment cells")?;
        let mut slots = HashSet::with_capacity(rows.len());
        let cells = rows.iter().map(|row| {
            let Some([slot, reference]) = row.as_array().map(Vec::as_slice) else {
                return Err("invalid captured cell row".into());
            };
            let slot = slot.as_u64().filter(|slot| *slot > 0 && *slot < locals as u64)
                .ok_or("capture slot outside lexical scope")? as usize;
            let (cell, object) = self.saved_reference(reference)?;
            if object["kind"] != "Cell" || object.get("value").is_none() {
                return Err("captured cell kind or value".into());
            }
            if !slots.insert(slot) {
                return Err("duplicate captured slot".into());
            }
            Ok((slot, cell))
        }).collect::<Result<_, String>>()?;
        Ok(SavedEnvironment { locals, parent, cells })
    }

    pub(crate) fn saved_capture(&self, closure: &J, slot: u64, depth: u64) -> Result<Option<&J>, String> {
        if slot == 0 {
            return Err("capture coordinates".into());
        }
        let mut parent = if closure["env"].is_null() {
            None
        } else {
            Some(self.saved_reference(&closure["env"])?.0)
        };
        let mut seen = HashSet::new();
        for level in 0..=depth {
            let Some(id) = parent else { return Ok(None) };
            if !seen.insert(id) {
                return Err("captured environment cycle".into());
            }
            let environment = self.saved_environment(id)?;
            if level == depth {
                if slot >= environment.locals as u64 {
                    return Ok(None);
                }
                let (_, cell) = environment.cells.into_iter().find(|(index, _)| *index as u64 == slot)
                    .ok_or("missing captured Cell")?;
                return Ok(Some(&self.objects[&cell]["value"]));
            }
            parent = environment.parent;
        }
        Ok(None)
    }

    pub(crate) fn bind_owner(&self, kind: &str, class: &str, owner: &str) -> Result<(), String> {
        if kind != "Instance" || !self.ancestor_chain(class)?.iter().any(|name| name == owner) {
            return Err("UnboundMethod receiver/owner mismatch".into());
        }
        Ok(())
    }

    /// Describe the captured Ruby targets of an initialized wrapper.
    /// These observations confer no permission to elide its body.
    pub fn saved_wrapper_targets(&self, closure: u64, receiver: u64) -> Result<Vec<J>, String> {
        let object = self.objects.get(&closure).filter(|object| object["kind"] == "Closure")
            .ok_or("wrapper is not Closure")?;
        let rid = object["irep"].as_u64().ok_or("wrapper record id")?;
        let record = self.records.get(&rid).ok_or("wrapper record missing")?;
        let receiver_object = self.objects.get(&receiver).ok_or("wrapper receiver missing")?;
        let instructions = record["instructions"].as_array().ok_or("wrapper instructions")?;
        let mut targets = Vec::new();
        for instruction in instructions.iter().filter(|row| row["op"] == "GETUPVAR") {
            let args = &instruction["args"];
            let slot = args[1].as_u64().ok_or("capture coordinates")?;
            let depth = args[2].as_u64().ok_or("capture coordinates")?;
            let Some(value) = self.saved_capture(object, slot, depth)? else { continue };
            if value.get("ref").is_none() {
                continue;
            }
            let (id, saved) = self.saved_reference(value)?;
            if saved["method_value"]["bound"] != false {
                continue;
            }
            let method = self.saved_method(id, false)?;
            self.bind_owner(
                receiver_object["kind"].as_str().ok_or("bind receiver kind")?,
                receiver_object["class"].as_str().ok_or("bind receiver class")?,
                method.owner,
            )?;
            targets.push(serde_json::json!({
                "wrapper_irep": rid, "capture_pc": instruction["pc"], "method_value": id,
                "selector": method.selector, "target_irep": method.rid, "body": method.closure,
            }));
        }
        Ok(targets)
    }
    pub(crate) fn read_constant(&mut self, owner: &str, name: &str, qualified: bool) -> Result<Option<J>, String> {
        let result = self.constant(owner, name, qualified);
        if result.is_err() {
            if let Some(request) = LOAD_REQUEST.get() {
                if let Some(row) = self.snapshot["constant_autoloads"].as_array().into_iter().flatten()
                    .find(|r| r["owner"] == owner && r["name"] == name && r["resolution"] == "ruby"
                        && r["feature_state"] != "loaded")
                {
                    request(&serde_json::json!({"owner": owner, "name": name, "feature": row["feature"]}));
                }
            }
        }
        result
    }

    // A negative defined? can depend on an autoload registration without
    // triggering it. The answer is independent of unrelated class rows.
    pub(crate) fn has_constant_named(&self, name: &str) -> bool {
        crate::load_hints::inputs::constant_name(name);
        self.classes.0.values().any(|c| c["constants"].get(name).is_some())
            || self.snapshot["scalar_constants"].get(name).is_some()
            || self.snapshot["constant_autoloads"].as_array().into_iter().flatten()
                .any(|row| row["name"] == name)
    }

    pub fn constant(
        &mut self,
        owner: &str,
        name: &str,
        qualified: bool,
    ) -> Result<Option<J>, String> {
        crate::load_hints::inputs::constant(owner, name, qualified);
        let c = self.classes.0.get(owner)
            .ok_or("constant namespace missing")?;
        let mut initialized_autoload = false;
        if let Some(rows) = self.snapshot["constant_autoloads"].as_array() {
            for x in rows {
                if x["owner"] == owner && x["name"] == name {
                    if x["resolution"] != "ruby"
                        || x["feature_state"] != "loaded"
                        || c["constants"].get(name).is_none()
                    {
                        let mut reason = format!("constant may require autoload: {owner}::{name}");
                        if let Some(feature) = x["feature"].as_str() {
                            reason.push_str(&format!(" ({feature})"));
                        }
                        return Err(reason);
                    }
                    initialized_autoload = true;
                }
            }
        }
        if initialized_autoload && self.analysis_caches.is_none() {
            self.facts.push_back(Rc::new(serde_json::json!({"kind":"initialized_autoload","owner":owner,"name":name,"feature_state":"loaded"})));
        }
        if let Some(v) = c["constants"].get(name) {
            if qualified
                && c["private_constants"]
                    .as_array()
                    .is_some_and(|xs| xs.iter().any(|x| x == name))
            {
                return Err("private qualified constant".into());
            }
            let v = v.clone();
            if self.analysis_caches.is_none() {
                self.facts.push_back(Rc::new(serde_json::json!({"kind":"constant","owner":owner,"name":name,"qualified":qualified,"value":v})));
            }
            return Ok(Some(v));
        }
        Ok(None)
    }

    pub(crate) fn link_generated(&mut self, body: &crate::flow::Record, row: Rc<J>) {
        crate::load_hints::inputs::opaque();
        for &child in &body.children {
            Rc::make_mut(&mut self.lexical_parents).insert(child, Some(body.id));
        }
        self.records.insert(body.id, row);
    }

    pub(crate) fn lexical_scope(&mut self, mut rid: u64) -> Result<(Vec<String>, String), String> {
        if !self.request_lexical.is_empty() {
            let mut current = Some(rid);
            let mut seen = HashSet::new();
            while let Some(record) = current {
                if !seen.insert(record) { return Err("constant lexical parent cycle".into()); }
                if let Some(nesting) = self.request_lexical.get(&record) {
                    return Ok((nesting.clone(), nesting.first().ok_or("empty request lexical scope")?.clone()));
                }
                current = self.lexical_parents.get(&record).copied().flatten();
            }
        }
        let mut visited = HashSet::new();
        loop {
            let key = rid.to_string();
            if let (Some(nesting), Some(owner)) = (
                self.snapshot["irep_nesting"][&key].as_array(),
                self.snapshot["irep_owners"][&key].as_str(),
            ) {
                let nesting = nesting
                    .iter()
                    .map(|v| v.as_str().map(str::to_owned).ok_or("invalid lexical scope"))
                    .collect::<Result<Vec<_>, _>>()?;
                return Ok((nesting, owner.to_owned()));
            }
            if !visited.insert(rid) {
                return Err("constant lexical parent cycle".into());
            }
            let parent = self
                .lexical_parents
                .get(&rid)
                .copied()
                .flatten()
                .ok_or("constant lexical context missing")?;
            if self.analysis_caches.is_none() {
                self.facts.push_back(
                    Rc::new(serde_json::json!({"kind":"block_lexical_parent","irep":rid,"parent":parent})),
                );
            }
            rid = parent;
        }
    }

    pub(crate) fn lexical_locals(&self, mut rid: u64) -> Result<Vec<crate::value::Value>, String> {
        let mut locals = IndexSet::new();
        let mut seen = HashSet::new();
        while seen.insert(rid) {
            let record = self.records.get(&rid).ok_or("local variable record missing")?;
            if let Some(names) = record["local_names"].as_array() {
                locals.extend(names.iter().filter_map(J::as_str)
                    .filter(|name| !name.starts_with(['*', '&']))
                    .map(|name| crate::value::Value::Symbol(name.into())));
            } else if record["nlocals"].as_u64().is_some_and(|count| count > 1) {
                return Err("local variables need named local slots".into());
            }
            let Some(parent) = self.lexical_parents.get(&rid).copied().flatten() else { break };
            let outer = self.records.get(&parent).ok_or("local variable parent missing")?;
            let block = outer["instructions"].as_array().is_some_and(|instructions| instructions.iter().any(|ins| {
                matches!(ins["op"].as_str(), Some("BLOCK" | "LAMBDA"))
                    && ins["args"][1].as_u64().and_then(|n| outer["children"][n as usize].as_u64()) == Some(rid)
            }));
            if !block { break; }
            rid = parent;
        }
        Ok(locals.into_iter().collect())
    }

    pub(crate) fn delegate_reads(&self, record: &Rc<crate::flow::Record>) -> Option<Rc<crate::middleware_reads::Summary>> {
        let cache = self.analysis_caches.as_ref()?;
        if let Some((source, result)) = cache.borrow().delegate_reads.get(&record.id) {
            if Rc::ptr_eq(source, record) { return result.clone(); }
        }
        let result = crate::middleware_reads::decode(record).map(Rc::new);
        cache.borrow_mut().delegate_reads.insert(record.id, (record.clone(), result.clone()));
        result
    }

    pub(crate) fn constant_call_setup(
        &mut self, record: &Rc<crate::flow::Record>, flow: &crate::flow::Flow, pc: usize,
    ) -> Option<Rc<crate::call_operands::Setup>> {
        let cache = self.analysis_caches.clone()?;
        if self.request_constants_changed || !self.request_lexical.is_empty() || !self.request_classes.is_empty()
            || !self.dispatch_unchanged() { return None; }
        let key = (record.id, pc);
        if let Some((source, result)) = cache.borrow().call_operands.get(&key) {
            if Rc::ptr_eq(source, record) { return result.clone(); }
        }
        let result = crate::call_operands::Setup::decode(self, record, flow, pc).map(Rc::new);
        cache.borrow_mut().call_operands.insert(key, (record.clone(), result.clone()));
        result
    }

    pub(crate) fn resolve_constant(
        &mut self,
        rid: u64,
        name: &str,
        qualified: Option<&str>,
    ) -> ConstantLookup {
        crate::load_hints::inputs::resolve(rid, name, qualified);
        let Some(cache) = self.analysis_caches.clone().filter(|_| self.dispatch_unchanged()) else {
            return self.resolve_constant_uncached(rid, name, qualified, false);
        };
        {
            let cache = cache.borrow();
            let found = match qualified {
                Some(owner) => cache.qualified_constants.get(owner),
                None => cache.lexical_constants.get(&rid),
            };
            if let Some(value) = found.and_then(|scope| scope.get(name)) {
                return value.clone();
            }
        }
        let result = self.resolve_constant_uncached(rid, name, qualified, false);
        let mut cache = cache.borrow_mut();
        let scope = match qualified {
            Some(owner) => cache
                .qualified_constants
                .entry(owner.to_owned())
                .or_default(),
            None => cache.lexical_constants.entry(rid).or_default(),
        };
        scope.insert(name.to_owned(), result.clone());
        result
    }

    /// Probe a captured constant without adding dependencies to a source proof.
    pub(crate) fn cached_initialized_constant(
        &mut self, rid: u64, name: &str, qualified: Option<&str>,
    ) -> Option<crate::value::Value> {
        if self.analysis_caches.is_none() || !self.dispatch_unchanged()
            || self.request_constants_changed || !self.request_lexical.is_empty()
            || !self.request_classes.is_empty()
        {
            return None;
        }
        self.resolve_constant(rid, name, qualified).ok()
    }

    // Optimizer probes are allowed to fail. Only an executed constant read
    // may request a load, even if a probe cached the miss earlier.
    pub(crate) fn read_initialized_constant(
        &mut self, rid: u64, name: &str, qualified: Option<&str>,
    ) -> ConstantLookup {
        let result = self.resolve_constant(rid, name, qualified);
        if result.is_err() && LOAD_REQUEST.get().is_some() {
            return self.resolve_constant_uncached(rid, name, qualified, true);
        }
        result
    }

    fn resolve_constant_uncached(
        &mut self,
        rid: u64,
        name: &str,
        qualified: Option<&str>,
        demand: bool,
    ) -> ConstantLookup {
        let scopes = if let Some(owner) = qualified {
            let mut scopes = vec![owner.to_owned()];
            scopes.extend(self.ancestors(owner)?);
            scopes
        } else {
            let (mut nesting, owner) = self.lexical_scope(rid)?;
            nesting.extend(self.ancestors(nesting.first().map_or(&owner, String::as_str))?);
            nesting.push("Object".into());
            nesting
        };
        let mut seen = HashSet::new();
        for scope in scopes {
            if seen.insert(scope.clone()) {
                let binding = if demand { self.read_constant(&scope, name, qualified.is_some()) }
                              else { self.constant(&scope, name, qualified.is_some()) };
                if let Some(value) = binding? {
                    return self.decode(&value);
                }
            }
        }
        if let Some(value) = self.snapshot["scalar_constants"]
            .get(name)
            .filter(|_| qualified.is_none())
        {
            if self.analysis_caches.is_none() {
                self.facts.push_back(
                    Rc::new(serde_json::json!({"kind":"scalar_constant","name":name,"value":value})),
                );
            }
            return self.decode(value);
        }
        Err(format!("missing constant may invoke const_missing: {name}"))
    }

    pub fn decode(&self, value: &J) -> Result<crate::value::Value, String> {
        use crate::value::Value;
        if value.get("ref").is_some() {
            let (id, object) = self.saved_reference(value)?;
            if let Some(class) = object["opaque_extension_class"].as_str() {
                return Err(format!("request needs native state for {class}, no portable representation registered"));
            }
            if object["kind"] == "ClassRef" {
                return Ok(Value::Class(
                    object["name"].as_str().ok_or("invalid class name")?.into(),
                ));
            }
            if object["kind"] == "Float" {
                return Ok(Value::Float(object["bits"].as_u64().ok_or("invalid saved Float bits")?));
            }
            return Ok(Value::Saved(id));
        }
        if let Some(id) = value.get("symbol").and_then(J::as_u64) {
            return Ok(Value::Symbol(
                self.symbols.get(&id).ok_or("missing saved symbol")?.clone(),
            ));
        }
        Value::from_json(value)
    }
    pub(crate) fn is_main(&self, value: &crate::value::Value) -> bool {
        matches!(value, crate::value::Value::Saved(id) if self.snapshot["main_object_id"].as_u64() == Some(*id))
    }

    pub(crate) fn class_dispatch_owner(&self, name: &str) -> Result<String, String> {
        let c = self
            .classes
            .get(name)
            .ok_or("class receiver missing")?;
        let module = c["module"] == true;
        let mut parent = name.to_string();
        let mut seen = std::collections::HashSet::new();
        loop {
            if !seen.insert(parent.clone()) {
                return Err("class dispatch ancestry cycle".into());
            }
            let c = &self.classes[&parent];
            if let Some(owner) = c["singleton_class"].as_str() {
                if self.classes.get(owner).and_then(|class| class["singleton_of"].as_str()) != Some(parent.as_str()) {
                    return Err("singleton owner mismatch".into());
                }
                crate::admission::validate_singleton(self, owner)?;
                return Ok(owner.into());
            }
            let Some(next) = c["super"].as_u64().and_then(|id| self.names.get(&id)) else {
                break;
            };
            parent = next.clone();
        }
        Ok(if module { "Module" } else { "Class" }.into())
    }

    pub fn owner(
        &self,
        value: &crate::value::Value,
        state: &crate::state::State,
    ) -> Result<String, String> {
        use crate::value::Value;
        match value {
            Value::Local(id) => {
                let object = state.heap.get(id).ok_or("unknown request object")?;
                Ok(match object.site.get(crate::class_objects::SINGLETON_SLOT) {
                    Some(Value::Class(owner)) if self.request_classes.contains(owner.as_ref()) =>
                        owner.to_string(),
                    _ => object.class.clone(),
                })
            }
            Value::Dynamic { types: crate::expr::Types::BYTES, .. } => {
                Ok(match state.world_ivars.get(value)
                    .and_then(|fields| fields.get(crate::class_objects::SINGLETON_SLOT)) {
                    Some(Value::Class(owner)) if self.request_singletons.contains_key(owner.as_ref()) => owner.to_string(),
                    _ => "String".into(),
                })
            }
            Value::Block { copy: Some(id), .. } => {
                let object = state.heap.get(id).ok_or("Proc identity missing")?;
                if object.kind != "ProcIdentity" {
                    return Err("invalid Proc identity".into());
                }
                Ok(object.class.clone())
            }
            Value::Saved(id) => {
                let o = self.objects.get(id).ok_or("invalid saved receiver")?;
                if o["kind"] == "ClassRef" {
                    return self.owner(
                        &Value::Class(o["name"].as_str().ok_or("saved class name")?.into()),
                        state,
                    );
                }
                o.get("singleton_class")
                    .and_then(J::as_str)
                    .or_else(|| o.get("class").and_then(J::as_str))
                    .or_else(|| (o["kind"] == "Closure").then_some("Proc"))
                    .or_else(|| {
                        o["kind"].as_str().filter(|k| {
                            matches!(*k, "String" | "Array" | "Hash" | "Range" | "Proc")
                        })
                    })
                    .map(str::to_owned)
                    .ok_or("unsupported saved receiver".into())
            }
            Value::Class(name) => self.class_dispatch_owner(name),
            _ => Ok(self.runtime_classes.class(value).into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::World;
    use crate::value::Value;
    use serde_json::json;
    use std::rc::Rc;

    fn constant_world() -> World {
        World::new(json!({
            "objects":[], "methods":{},
            "classes":{
                "Object":{"id":1,"constants":{"Choice":4}},
                "Parent":{"id":2,"super":1,"constants":{"Choice":2}},
                "Outer":{"id":3,"super":1,"constants":{"Choice":3}},
                "Child":{"id":4,"super":2,"constants":{"Secret":5,"Ready":6,"Late":7},"private_constants":["Secret"]}
            },
            "ireps":[{"id":10,"children":[11],"instructions":[{"op":"BLOCK","args":[2,0]}]},
                     {"id":11},{"id":12}],
            "irep_nesting":{"10":["Child","Outer"],"12":["Child"]},
            "irep_owners":{"10":"Child","12":"Child"},
            "scalar_constants":{"Fallback":9},
            "constant_autoloads":[
                {"owner":"Child","name":"Ready","resolution":"ruby","feature_state":"loaded"},
                {"owner":"Child","name":"Late","feature":"child/late","resolution":"ruby","feature_state":"pending"}
            ]
        })).unwrap()
    }

    #[test]
    fn ancestry_cache_keeps_a_shared_chain_and_checks_its_source() {
        let mut world = constant_world();
        world.cache_analysis();
        let first = world.ancestor_chain("Child").unwrap();
        assert!(Rc::ptr_eq(&first, &world.clone().ancestor_chain("Child").unwrap()));
        assert_eq!(first.as_ref(), ["Child", "Parent", "Object"]);
        Rc::make_mut(&mut world.classes)["Child"]["super"] = json!(3);
        assert_eq!(world.ancestors("Child").unwrap(), ["Child", "Outer", "Object"]);
        assert_eq!(first.as_ref(), ["Child", "Parent", "Object"]);
    }

    #[test]
    fn method_presence_cache_observes_redefinition_and_visibility() {
        let mut world = constant_world();
        world.cache_analysis();
        assert_eq!(world.method_presence("Child", "choose").unwrap(), (false, "public".into()));
        let mut changed = world.clone();
        Rc::make_mut(&mut changed.snapshot)["methods"]["Parent#choose"] = json!(10);
        Rc::make_mut(&mut changed.snapshot)["method_visibility"]["Parent#choose"] = json!("private");
        assert_eq!(changed.method_presence("Child", "choose").unwrap(), (true, "private".into()));
        changed.cache_analysis();
        assert!(changed.method_presence("Child", "choose").unwrap().0);
        Rc::make_mut(&mut changed.classes)["Child"]["undefined_methods"] = json!(["choose"]);
        assert!(!changed.method_presence("Child", "choose").unwrap().0);
        assert!(!world.method_presence("Child", "choose").unwrap().0);
    }

    #[test]
    fn changed_world_refuses_stale_resolution() {
        let mut world = constant_world();
        Rc::make_mut(&mut world.snapshot)["methods"]["Parent#choose"] = json!(10);
        Rc::make_mut(&mut world.snapshot)["methods"]["Outer#choose"] = json!(12);
        world.cache_analysis();
        let original = world.clone();
        assert_eq!(world.lookup("Child", "choose", false, true, false, None).unwrap().unwrap().0, 10);
        assert_eq!(world.resolve_constant(12, "Choice", None).unwrap(), Value::int(2));
        Rc::make_mut(&mut world.classes)["Child"]["super"] = json!(3);
        assert_eq!(world.lookup("Child", "choose", false, true, false, None).unwrap().unwrap().0, 12);
        assert_eq!(world.resolve_constant(12, "Choice", None).unwrap(), Value::int(3));
        Rc::make_mut(&mut world.snapshot)["method_visibility"]["Outer#choose"] = json!("private");
        assert!(world.lookup("Child", "choose", false, true, false, None).is_err());
        assert_eq!(world.lookup("Child", "choose", true, true, false, None).unwrap().unwrap().0, 12);
        world.records.remove(&12);
        assert_eq!(world.lookup("Child", "choose", true, true, false, None).unwrap_err(), "missing method body");
        assert_eq!(original.clone().lookup("Child", "choose", false, true, false, None).unwrap().unwrap().0, 10);
    }

    #[test]
    fn wrapper_observes_captured_method_and_parent_cell() {
        let world = World::new(json!({
            "classes":{"Object":{"id":1},"Owner":{"id":2,"super":1},"Child":{"id":3,"super":2}},
            "methods":{"Owner#selected":4},
            "ireps":[{"id":1,"nlocals":3,"instructions":[
                {"pc":7,"op":"GETUPVAR","args":[2,1,1]},
                {"pc":8,"op":"GETUPVAR","args":[2,3,1]},
                {"pc":9,"op":"GETUPVAR","args":[2,1,2]}
            ]},{"id":2,"nlocals":2},{"id":3},{"id":4}],
            "objects":[
                {"id":10,"kind":"Closure","irep":1,"env":{"ref":11}},
                {"id":11,"kind":"Env","closed":true,"scope_irep":2,"parent":{"ref":12},"cells":[]},
                {"id":12,"kind":"Env","closed":true,"scope_irep":1,"cells":[[1,{"ref":13}]]},
                {"id":13,"kind":"Cell","value":{"ref":14}},
                {"id":14,"kind":"Instance","class":"UnboundMethod","method_value":{
                    "owner":"Owner","selector":"selected","irep":3,"bound":false,"body":{"ref":15}}},
                {"id":15,"kind":"Closure","irep":3},
                {"id":16,"kind":"Instance","class":"Child"},
                {"id":17,"kind":"Instance","class":"Object"}
            ]
        })).unwrap();
        assert_eq!(world.saved_wrapper_targets(10, 16).unwrap(), vec![json!({
            "wrapper_irep":1,"capture_pc":7,"method_value":14,"selector":"selected",
            "target_irep":3,"body":{"ref":15}
        })]);
        assert!(world.saved_wrapper_targets(10, 17).is_err());
        let mut changed = world.clone();
        Rc::make_mut(&mut changed.objects)[&12]["cells"][0][1]["extra"] = json!(true);
        assert!(changed.saved_wrapper_targets(10, 16).is_err());
        let mut changed = world.clone();
        Rc::make_mut(&mut changed.objects)[&15]["irep"] = json!(4);
        assert!(changed.saved_wrapper_targets(10, 16).is_err());
    }

    #[test]
    fn cached_constants_keep_lexical_and_qualified_scopes_separate() {
        let mut world = constant_world();
        world.cache_analysis();
        assert_eq!(
            world.resolve_constant(10, "Choice", None).unwrap(),
            Value::int(3)
        );
        assert_eq!(
            world.resolve_constant(11, "Choice", None).unwrap(),
            Value::int(3)
        );
        assert_eq!(
            world.resolve_constant(12, "Choice", None).unwrap(),
            Value::int(2)
        );
        assert_eq!(
            world.resolve_constant(10, "Choice", Some("Child")).unwrap(),
            Value::int(2)
        );
        assert_eq!(
            world.resolve_constant(10, "Secret", None).unwrap(),
            Value::int(5)
        );
        assert!(world.resolve_constant(10, "Secret", Some("Child")).is_err());
        assert_eq!(
            world.resolve_constant(10, "Fallback", None).unwrap(),
            Value::int(9)
        );
        assert!(world
            .resolve_constant(10, "Fallback", Some("Child"))
            .is_err());
        assert_eq!(
            world.clone().resolve_constant(10, "Choice", None).unwrap(),
            Value::int(3)
        );
    }

    #[test]
    fn initialized_autoload_records_its_fact_and_pending_autoload_refuses() {
        let mut world = constant_world();
        assert_eq!(
            world.resolve_constant(10, "Ready", None).unwrap(),
            Value::int(6)
        );
        assert_eq!(
            *world.facts[0],
            json!({"kind":"initialized_autoload","owner":"Child","name":"Ready","feature_state":"loaded"})
        );
        assert_eq!(world.facts[1]["kind"], "constant");
        assert_eq!(world.resolve_constant(10, "Late", None).unwrap_err(),
            "constant may require autoload: Child::Late (child/late)");
        assert_eq!(world.facts.len(), 2);
    }
}
