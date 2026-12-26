//! Validate only intrinsic definitions that the analysis actually replaces.
use crate::world::World;
use serde_json::Value as J;
use std::borrow::Cow;
use std::{cell::{OnceCell, RefCell}, collections::{HashMap, HashSet}, rc::Rc};
/// Validate the actual attached class and singleton superclass in the snapshot.
pub(crate) fn validate_singleton(world: &World, owner: &str) -> Result<(), String> {
    if !owner.starts_with("SingletonClass:") {
        return Ok(());
    }
    let class = world.classes.get(owner).ok_or("singleton class missing")?;
    let attached = class["singleton_of"].as_str()
        .and_then(|name| world.classes.get(name))
        .filter(|attached| attached["singleton_class"] == owner)
        .ok_or("singleton owner mismatch")?;
    let parent = match attached["super"].as_u64() {
        Some(id) => world.names.get(&id)
            .and_then(|name| world.classes[name]["singleton_class"].as_str())
            .ok_or("singleton superclass missing")?,
        None => "Class",
    };
    if class["super"].as_u64().and_then(|id| world.names.get(&id)).map(String::as_str) != Some(parent) {
        return Err(format!("selected singleton ancestry differs: {owner}"));
    }
    Ok(())
}

type BodyPair = (u64, u64, bool);

#[derive(Debug)]
struct BodyComparisons {
    snapshot: Rc<J>,
    records: im_rc::HashMap<u64, Rc<J>>,
    dependencies: RefCell<HashMap<BodyPair, Box<[BodyPair]>>>,
}

#[derive(Clone, Debug)]
pub struct Contracts {
    reference: World,
    source_variants: Rc<OnceCell<Result<World, String>>>,
    checked: im_rc::HashSet<(String, String, bool)>,
    body_pairs: im_rc::HashSet<BodyPair>,
    comparisons: Option<Rc<BodyComparisons>>,
    body_records: im_rc::HashSet<u64>,
}
impl Contracts {
    pub(crate) fn baseline_class(&self, name: &str) -> bool { self.reference.classes.contains_key(name) }

    pub fn new(reference: World) -> Self {
        Self {
            reference,
            source_variants: Default::default(),
            checked: Default::default(),
            body_pairs: Default::default(),
            comparisons: None,
            body_records: Default::default(),
        }
    }
    pub(crate) fn cache_analysis(&mut self, world: &World) {
        self.reference.cache_analysis();
        self.comparisons = Some(Rc::new(BodyComparisons {
            snapshot: world.snapshot.clone(),
            records: world.records.clone(),
            dependencies: RefCell::new(HashMap::new()),
        }));
    }

    pub(crate) fn invalidate_dispatch(&mut self) {
        self.checked.clear();
    }

    // Compare the local method body by reference. Only linker-supplied
    // bindings need normalization; their targets are checked by body_from.
    fn normalized<'a>(record: &'a J, world: &World) -> Result<([&'a J; 7], Vec<Cow<'a, J>>), String> {
        let fields = ["nlocals", "nregs", "rlen", "clen", "catch_handlers", "pool", "symbols"]
            .map(|key| &record[key]);
        let code = record["instructions"].as_array().ok_or("contract instructions missing")?;
        let mut instructions = Vec::with_capacity(code.len());
        for ins in code {
            let row = ins.as_object().ok_or("invalid contract instruction")?;
            let Some(hint) = row.get("core_fixed") else {
                instructions.push(Cow::Borrowed(ins));
                continue;
            };
            if !hint.is_null() {
                let name = hint["name"].as_str().ok_or("invalid fixed binding")?;
                if world.snapshot["core_fixed_definitions"][name] != *hint {
                    return Err("contract fixed binding changed".into());
                }
            }
            let mut normalized = row.clone();
            normalized.remove("core_fixed");
            instructions.push(Cow::Owned(J::Object(normalized)));
        }
        Ok((fields, instructions))
    }
    pub fn body(&mut self, world: &World, current: u64, original: u64) -> Result<(), String> {
        crate::load_hints::inputs::body(current);
        self.body_from(world, current, original, false)
    }

    pub(crate) fn source_variant(&mut self, world: &World, rid: u64, entry: &str) -> Result<(), String> {
        if world.snapshot["core_methods"][entry].as_u64() != Some(rid) {
            return Err("core variant selector changed".into());
        }
        let original = self.variant_reference()?.snapshot["core_methods"][entry]
            .as_u64().ok_or("core variant is missing from its contract")?;
        crate::load_hints::inputs::core_contract(entry);
        self.body_from(world, rid, original, true)
    }

    // All specializations use the same bundled source. Admission of each
    // method and its transitive dependencies remains local to the branch.
    fn variant_reference(&self) -> Result<&World, String> {
        self.source_variants.get_or_init(|| {
            let pinned = serde_json::from_str(include_str!("contracts/core_source_variants.json"))
                .map_err(|e| format!("invalid core source variant contract: {e}"))?;
            World::new(pinned)
        }).as_ref().map_err(Clone::clone)
    }

    fn intrinsic_body(&mut self, world: &World, rid: u64, original: u64, entry: &str) -> Result<(), String> {
        crate::load_hints::inputs::core_contract(entry);
        match self.body_from(world, rid, original, false) {
            Err(_) if matches!(entry, "Array#insert" | "Array#values_at" | "Enumerable#to_h" | "Set#divide"
                | "String#count" | "String#tr" | "String#delete" | "String#delete!"
                | "String#__core_ruby_string_sets") =>
                self.source_variant(world, rid, entry),
            result => result,
        }
    }

    fn body_from(&mut self, world: &World, current: u64, original: u64, source_variants: bool) -> Result<(), String> {
        let reference = if source_variants { self.variant_reference()? } else { &self.reference };
        let comparisons = self.comparisons.as_deref().filter(|cache|
            Rc::ptr_eq(&cache.snapshot, &world.snapshot) && cache.records.ptr_eq(&world.records));
        let mut pending = vec![(current, original, source_variants)];
        let mut verified = HashSet::new();
        while let Some(pair) = pending.pop() {
            if self.body_pairs.contains(&pair) || !verified.insert(pair) {
                continue;
            }
            // Share the comparison of immutable records. Each branch must still
            // validate the complete dependency graph before admitting any body.
            if let Some(cache) = comparisons {
                if let Some(children) = cache.dependencies.borrow().get(&pair) {
                    pending.extend_from_slice(children);
                    continue;
                }
            }
            let a = world
                .records
                .get(&pair.0)
                .ok_or("contract method body missing")?;
            let b = reference
                .records
                .get(&pair.1)
                .ok_or("reference method body missing")?;
            if Self::normalized(a, world)? != Self::normalized(b, reference)? {
                return Err(format!("selected intrinsic body changed: {}", pair.0));
            }
            let ca = a["children"]
                .as_array()
                .ok_or("contract child records missing")?;
            let cb = b["children"]
                .as_array()
                .ok_or("reference child records missing")?;
            if ca.len() != cb.len() {
                return Err("contract child count changed".into());
            }
            let children_start = pending.len();
            for (x, y) in ca.iter().zip(cb) {
                pending.push((x.as_u64().ok_or("child id")?, y.as_u64().ok_or("child id")?, source_variants))
            }
            for (x, y) in a["instructions"]
                .as_array()
                .unwrap()
                .iter()
                .zip(b["instructions"].as_array().unwrap())
            {
                let hx = &x["core_fixed"];
                let hy = &y["core_fixed"];
                if !hx.is_null() || !hy.is_null() {
                    if hx.is_null()
                        || hy.is_null()
                        || hx["owner"] != hy["owner"]
                        || hx["name"] != hy["name"]
                    {
                        return Err("contract fixed target changed".into());
                    }
                    pending.push((
                        hx["id"].as_u64().ok_or("fixed target id")?,
                        hy["id"].as_u64().ok_or("fixed target id")?,
                        source_variants,
                    ))
                }
            }
            if let Some(cache) = comparisons {
                cache.dependencies.borrow_mut().insert(pair, pending[children_start..].into());
            }
        }
        self.body_records.extend(verified.iter().map(|pair| pair.0));
        self.body_pairs.extend(verified);
        Ok(())
    }
    pub(crate) fn linked_body(&mut self, world: &World, rid: u64, entry: Option<&str>) -> Result<(), String> {
        if self.body_records.contains(&rid) {
            return Ok(());
        }
        self.source_entry(world, rid, entry.ok_or("internal call requires a validated core source body")?)
    }

    pub(crate) fn fixed_target(&mut self, world: &World, target: &crate::flow::FixedCoreCall) -> Result<(), String> {
        let name = target.name.as_ref();
        let current = &world.snapshot["core_fixed_definitions"][name];
        if current["id"].as_u64() != Some(target.id)
            || current["owner"].as_str() != Some(target.owner.as_ref())
            || current["name"].as_str() != Some(name)
        {
            return Err("fixed core binding mismatch".into());
        }
        if let Some(Ok(reference)) = self.source_variants.get() {
            let alternate = &reference.snapshot["core_fixed_definitions"][name];
            if let Some(id) = alternate["id"].as_u64() {
                if alternate["owner"] == current["owner"] && alternate["name"] == current["name"]
                    && self.body_pairs.contains(&(target.id, id, true))
                {
                    return Ok(());
                }
            }
        }
        let original = &self.reference.snapshot["core_fixed_definitions"][name];
        if current["owner"] != original["owner"] || current["name"] != original["name"] {
            return Err("fixed core binding mismatch".into());
        }
        self.body(world, target.id, original["id"].as_u64().ok_or("fixed core baseline missing")?)
    }
    pub(crate) fn source_entry(&mut self, world: &World, rid: u64, entry: &str) -> Result<(), String> {
        for table in ["core_methods", "methods"] {
            if world.snapshot[table][entry].as_u64() != Some(rid) {
                continue;
            }
            if let Some(original) = self.reference.snapshot[table][entry].as_u64() {
                return self.body(world, rid, original);
            }
        }
        Err("internal call requires a validated core source body".into())
    }
    pub fn source_method(
        &mut self,
        world: &mut World,
        owner: &str,
        selector: &str,
    ) -> Result<(), String> {
        let (actual, closure, entry) = world
            .lookup(owner, selector, true, false, true, None)?
            .ok_or("source method missing")?;
        let (original, baseline_closure, baseline_entry) = self
            .reference
            .lookup(owner, selector, true, false, true, None)?
            .ok_or("reference source method missing")?;
        if entry != baseline_entry || !closure.is_null() || !baseline_closure.is_null() {
            return Err(format!(
                "source method dispatch changed: {owner}#{selector}"
            ));
        }
        self.body(world, actual, original)
    }
    pub fn intrinsic(
        &mut self,
        world: &mut World,
        owner: &str,
        selector: &str,
        implicit: bool,
    ) -> Result<(), String> {
        let token = (owner.to_owned(), selector.to_owned(), implicit);
        crate::load_hints::inputs::lookup(owner, selector, implicit, true, false, None);
        crate::load_hints::inputs::ancestors(owner);
        if self.checked.contains(&token) {
            return Ok(());
        }
        let actual = world.lookup(owner, selector, implicit, true, false, None)?;
        let chain = world.ancestors(owner)?;
        // The core image starts at Object. BasicObject subclasses such as
        // Delegator inherit identity comparison without inheriting Object.
        if selector == "equal?" && actual.is_none() && chain.last().is_some_and(|c| c == "BasicObject")
            && !self.baseline_class("BasicObject")
            && chain.iter().all(|class| world.snapshot["core_methods"][format!("{class}#{selector}")].is_null())
        {
            self.checked.insert(token);
            return Ok(());
        }
        let reference_owner = chain
            .iter()
            .find(|c| self.reference.classes.contains_key(*c))
            .ok_or("intrinsic owner has no native ancestor")?
            .clone();
        let expected =
            self.reference
                .lookup(&reference_owner, selector, implicit, true, false, None)?;
        if let Some((rid, closure, key)) = actual {
            let canonical = self.reference.snapshot["core_methods"][&key]
                .as_u64()
                .ok_or("selected intrinsic overridden")?;
            if !closure.is_null() || world.snapshot["core_methods"][&key].as_u64() != Some(rid) {
                return Err(format!("selected intrinsic overridden: {key}"));
            }
            let expected_key = expected.map(|v| v.2).or_else(|| {
                self.reference
                    .ancestors(&reference_owner)
                    .ok()?
                    .into_iter()
                    .map(|c| format!("{c}#{selector}"))
                    .find(|key| self.reference.snapshot["core_methods"].get(key).is_some())
            });
            if expected_key.is_some_and(|v| v != key) {
                return Err("selected intrinsic dispatch changed".into());
            }
            self.intrinsic_body(world, rid, canonical, &key)?;
        } else {
            let mut found = false;
            for candidate in chain {
                let key = format!("{candidate}#{selector}");
                let current = world.snapshot["core_methods"][&key].as_u64();
                let original = self.reference.snapshot["core_methods"][&key].as_u64();
                if current.is_some() || original.is_some() {
                    self.intrinsic_body(
                        world,
                        current.ok_or("selected core definition disappeared")?,
                        original.ok_or("selected core definition added")?,
                        &key,
                    )?;
                    found = true;
                    break;
                }
            }
            if !found && expected.is_some() {
                return Err("selected intrinsic disappeared".into());
            }
        }
        self.checked.insert(token);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn program(root: u64) -> World {
        let fixed = json!({"name":"helper", "owner":"Object", "id":root + 2});
        World::new(json!({
            "classes":{}, "objects":[], "methods":{}, "core_fixed_definitions":{"helper": fixed},
            "ireps":[
                {"id":root, "children":[root+1], "instructions":[{"op":"NOP", "core_fixed":fixed}]},
                {"id":root+1, "children":[root], "instructions":[]},
                {"id":root+2, "children":[], "instructions":[]}
            ]
        })).unwrap()
    }

    #[test]
    fn shared_comparisons_require_each_branch_to_admit_the_whole_body() {
        let world = program(10);
        let mut template = Contracts::new(program(1));
        template.cache_analysis(&world);
        template.clone().body(&world, 10, 1).unwrap();

        let mut sibling = template.clone();
        for id in 10..=12 {
            assert!(sibling.linked_body(&world, id, None).is_err());
        }
        sibling.body(&world, 10, 1).unwrap();
        for id in 10..=12 {
            sibling.linked_body(&world, id, None).unwrap();
        }
        let mut changed = world.clone();
        changed.records.remove(&11);
        assert_eq!(template.clone().body(&changed, 10, 1).unwrap_err(), "contract method body missing");
        let mut changed = world.clone();
        Rc::make_mut(&mut changed.snapshot)["core_fixed_definitions"]["helper"]["id"] = json!(42);
        assert_eq!(template.body(&changed, 10, 1).unwrap_err(), "contract fixed binding changed");
    }

    #[test]
    fn variants_share_source_comparisons_but_not_admission() {
        let world = World::new(serde_json::from_str(include_str!("contracts/core_source_variants.json")).unwrap()).unwrap();
        let entry = "String#count";
        let rid = world.snapshot["core_methods"][entry].as_u64().unwrap();
        let mut template = Contracts::new(program(1));
        template.cache_analysis(&world);
        let mut sibling = template.clone();
        template.source_variant(&world, rid, entry).unwrap();
        assert!(sibling.source_variants.get().is_some());
        assert!(sibling.linked_body(&world, rid, None).is_err());
        let mut changed = world.clone();
        changed.records.remove(&rid);
        assert!(sibling.source_variant(&changed, rid, entry).is_err());
        sibling.source_variant(&world, rid, entry).unwrap();
        sibling.linked_body(&world, rid, None).unwrap();
    }

    #[test]
    fn cached_parent_cannot_admit_a_failed_dependency() {
        let mut world = program(10);
        let mut child = world.records[&11].as_ref().clone();
        child["nregs"] = json!(7);
        world.records.insert(11, Rc::new(child));
        let mut template = Contracts::new(program(1));
        template.cache_analysis(&world);
        for mut branch in [template.clone(), template] {
            assert_eq!(branch.body(&world, 10, 1).unwrap_err(), "selected intrinsic body changed: 11");
            assert!(branch.body_records.is_empty());
            assert!(branch.body_pairs.is_empty());
        }
    }
}
