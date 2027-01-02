//! Stage a closed expression interval against the new formals. Preparation
//! is read-only. A rejected candidate must leave even the intern table alone.
use super::*;

pub(crate) struct Tail {
    nodes: Vec<Expr>,
    scopes: Vec<(ExprId, ExprId)>,
    end: ArenaCheckpoint,
}

impl Tail {
    pub(crate) fn install(self, arena: &mut Expressions) {
        let start = arena.nodes.len();
        arena.nodes.extend(self.nodes);
        arena.scopes.extend(self.scopes);
        arena.restore_index_and_facts(start, &self.end);
    }
}

impl PrefixFacts {
    // Replace only the suffix belonging to the activation. Do not import
    // observations about the interrupted caller or overwrite a new caller's.
    fn graft(&mut self, source: &Self, from: ExprId, to: ExprId) -> Option<()> {
        let shift = |id: ExprId| ExprId(id.0 - from.0 + to.0);
        macro_rules! sets {
            ($($set:ident),*) => {$(
                self.$set.retain(|&id| id < to);
                self.$set.extend(source.$set.iter().copied().filter(|&id| id >= from).map(shift));
            )*};
        }
        macro_rules! maps {
            ($($map:ident),*) => {$(
                self.$map.retain(|&(id, _)| id < to);
                self.$map.extend(source.$map.iter().filter(|(id, _)| *id >= from)
                    .map(|(id, item)| (shift(*id), item.clone())));
            )*};
        }
        sets!(escaped, frozen, saved, backtraces, source_frames, return_choices);
        maps!(strings, regions, hash_copy_sites, row_shapes);
        if source.array_child_hash_origins.iter().any(|&(id, _)| id >= from)
            || self.array_child_hash_origins.iter().any(|&(id, _)| id >= to) { return None; }
        self.array_copy_sources.retain(|&(id, _)| id < to);
        for &(id, origin) in &source.array_copy_sources {
            if id >= from {
                if origin < from { return None; }
                self.array_copy_sources.push((shift(id), shift(origin)));
            }
        }
        Some(())
    }
}

impl Expressions {
    pub(crate) fn bind_tail(
        &self, old: &Self, entry: &ArenaCheckpoint, end: &ArenaCheckpoint,
        from: ExprId, to: ExprId, slot: impl Fn(ExprId) -> Option<ExprId>,
        translate: impl Fn(&mut Expr) -> Option<()>,
    ) -> Result<Tail, &'static str> {
        let start = self.nodes.len();
        let len = start + (end.len - entry.len);
        if slot(ExprId(entry.len as u32)) != Some(ExprId(start as u32))
            || self.shared_string_writes != old.shared_string_writes
            || self.shared_string_retags != old.shared_string_retags
            || self.pin_string_copies != old.pin_string_copies
            || self.shared_collection_freeze != old.shared_collection_freeze
            || self.row_encodings != old.row_encodings
        { return Err("arena_mode"); }
        let limit = ExprId(end.len as u32);
        if old.object_rows.range(from..limit).next().is_some()
            || old.instance_refs.range(from..limit).next().is_some()
            || old.record_children.range(from..limit).next().is_some()
        { return Err("arena_layout"); }

        // The solve may change formal metadata, but never a caller fact.
        let mut before = entry.facts.clone();
        before.graft(&end.facts, from, from).ok_or("arena_origin")?;
        if before != end.facts { return Err("caller_write"); }
        let mut output = self.checkpoint();
        output.facts.graft(&entry.facts, from, to).ok_or("formal_origin")?;
        if output.facts != self.prefix_facts(ExprId(start as u32)) { return Err("formal_facts"); }
        output.facts.graft(&end.facts, from, to).ok_or("arena_origin")?;
        output.len = len;
        output.runtime_branch_seen |= end.runtime_branch_seen;
        let mut nodes = Vec::new();
        let mut scopes = Vec::new();
        for offset in from.0 as usize..end.len {
            let id = ExprId(offset as u32);
            let target = slot(id).ok_or("arena_slot")?;
            let index = target.0 as usize;
            let mut node = old.nodes[offset].clone();
            translate(&mut node).ok_or("expression_dependency")?;
            let scope = match old.scopes.get(&id) {
                Some(&s) => Some(slot(s).ok_or("outer_scope")?),
                None => None,
            };
            let interned = end.interned.get(offset).copied().unwrap_or(false);
            if offset < entry.len {
                if self.nodes.get(index) != Some(&node) || self.scopes.get(&target).copied() != scope
                    || self.index.interned.get(index).copied().unwrap_or(false) != interned
                { return Err("formal_expression"); }
            } else {
                if interned {
                    let hash = self.index.hash_builder.hash_one(&node);
                    if self.index.entries.find(hash, |e| self.nodes[e.1.0 as usize] == node).is_some() {
                        return Err("interned_alias");
                    }
                    output.interned.resize(index, false);
                    output.interned.push(true);
                }
                if let Some(s) = scope { scopes.push((target, s)); }
                nodes.push(node);
            }
        }
        Ok(Tail { nodes, scopes, end: output })
    }
}

// Imports must be interned in both arenas. Fresh parameters and effect
// results have identity even when their expression nodes compare equal.
impl ArenaCheckpoint {
    pub(crate) fn relink(&mut self, links: &crate::load_hints::links::Links) -> Result<(), &'static str> {
        for (_, slot) in &mut self.facts.strings { *slot = slot.relink(links)?; }
        for (_, site) in &mut self.facts.hash_copy_sites { *site = site.relink(links)?; }
        Ok(())
    }

    pub(crate) fn imports(&self, id: ExprId) -> bool {
        self.interned.get(id.0 as usize).copied().unwrap_or(false)
    }

    pub(crate) fn resolve_import(&self, id: ExprId, node: &Expr, new: &Expressions, limit: ExprId) -> Option<ExprId> {
        let hash = new.index.hash_builder.hash_one(node);
        let &(_, target) = new.index.entries.find(hash, |e| &new.nodes[e.1.0 as usize] == node)?;
        if target >= limit || new.scopes.contains_key(&target) { return None; }
        let f = &self.facts;
        macro_rules! same {
            ($($set:ident),*) => { $(f.$set.binary_search(&id).is_ok() == new.$set.contains(&target))&&* };
        }
        if !same!(backtraces, source_frames)
            || f.escaped.binary_search(&id).is_ok() != new.escaped_strings.contains(&target)
            || f.frozen.binary_search(&id).is_ok() != new.frozen_strings.contains(&target)
            || f.saved.binary_search(&id).is_ok() != new.saved_strings.contains(&target)
            || f.strings.binary_search_by_key(&id, |s| s.0).is_ok() || new.heap_strings.contains_key(&target)
            || f.regions.binary_search_by_key(&id, |s| s.0).ok().map(|i| &f.regions[i].1) != new.heap_regions.get(&target)
            || new.return_choices.contains(&target) || new.row_shapes.contains_key(&target)
        { return None; }
        Some(target)
    }
}
