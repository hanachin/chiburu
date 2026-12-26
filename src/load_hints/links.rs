//! Correspondence of definitions across a link. A correspondence names
//! the rows to compare. It never proves that their contents are unchanged.
use crate::world::World;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub(crate) struct Definitions {
    entries: Vec<(&'static str, String, u64)>,
    children: BTreeMap<u64, Vec<u64>>,
}

fn children(world: &World, id: u64) -> Vec<u64> {
    world.records.get(&id).and_then(|r| r["children"].as_array()).into_iter()
        .flatten().filter_map(|v| v.as_u64()).collect()
}

impl Definitions {
    pub(crate) fn capture(world: &World) -> Self {
        let mut result = Self::default();
        for table in ["methods", "core_methods"] {
            for (entry, rid) in world.snapshot[table].as_object().into_iter().flatten() {
                if let Some(id) = rid.as_u64() { result.entries.push((table, entry.clone(), id)); }
            }
        }
        for (name, definition) in world.snapshot["core_fixed_definitions"].as_object().into_iter().flatten() {
            if let Some(id) = definition["id"].as_u64() {
                result.entries.push(("core_fixed_definitions", name.clone(), id));
            }
        }
        for (&id, row) in &world.records {
            if row["children"].as_array().is_some_and(|v| !v.is_empty()) {
                result.children.insert(id, children(world, id));
            }
        }
        result
    }

    pub(crate) fn link(self, world: &World) -> Links {
        let mut links = Links::default();
        let mut pending = self.entries.iter().filter_map(|(table, name, old)| {
            let entry = &world.snapshot[*table][name];
            let id = if *table == "core_fixed_definitions" { &entry["id"] } else { entry };
            Some((*old, id.as_u64()?))
        }).collect::<Vec<_>>();
        let mut seen = BTreeSet::new();
        while let Some((old, new)) = pending.pop() {
            if !seen.insert((old, new)) { continue; }
            links.renumbered |= old != new;
            if let Some(prior) = links.ids.insert(old, new) {
                links.invalid.extend([old]);
                links.ambiguous.extend([prior, new]);
            }
            if let Some(prior) = links.reverse.insert(new, old) {
                links.invalid.extend([old, prior]);
                links.ambiguous.insert(new);
            }
            if let Some(before) = self.children.get(&old) {
                let after = children(world, new);
                if before.len() == after.len() {
                    pending.extend(before.iter().copied().zip(after));
                }
            }
        }
        links
    }
}

#[derive(Default, Debug)]
pub(crate) struct Links {
    renumbered: bool,
    ids: BTreeMap<u64, u64>,
    reverse: BTreeMap<u64, u64>,
    invalid: BTreeSet<u64>,
    ambiguous: BTreeSet<u64>,
}

impl Links {
    pub(crate) fn moved(&self) -> bool { self.renumbered || !self.invalid.is_empty() }

    pub(crate) fn current(&self, old: u64) -> Result<u64, &'static str> {
        let new = self.ids.get(&old).copied().unwrap_or(old);
        if self.invalid.contains(&old) || self.ambiguous.contains(&new)
            || self.reverse.get(&new).is_some_and(|id| *id != old)
        { return Err("ambiguous_definition"); }
        Ok(new)
    }

    pub(crate) fn original(&self, new: u64) -> Result<u64, &'static str> {
        let old = self.reverse.get(&new).copied().unwrap_or(new);
        if self.current(old)? != new { return Err("new_definition"); }
        Ok(old)
    }
}

// Move all keys together. Sequential removal/insertion would lose a fact
// when a later definition now occupies an earlier definition's old slot.
pub(crate) fn rekey<V>(rows: &mut BTreeMap<u64, V>, ids: &BTreeMap<u64, u64>) {
    *rows = std::mem::take(rows).into_iter()
        .filter_map(|(id, v)| Some((*ids.get(&id)?, v))).collect();
}
