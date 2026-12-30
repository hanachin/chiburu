//! An isolated native body may read the initialization snapshot only for
//! objects its caller has not changed. Track the *permission checks* rather
//! than looking for loads in the emitted body: a read may have folded away.
use crate::value::Value;
use std::{cell::RefCell, collections::HashSet, rc::Rc};

/// All paths through a body contribute to one monotonically growing set.
/// None requires the original, conservative exclusion contract.
#[derive(Clone, Debug)]
pub(crate) struct Reads(Rc<RefCell<Option<HashSet<u64>>>>);

impl Default for Reads {
    fn default() -> Self {
        Self(Rc::new(RefCell::new(Some(HashSet::new()))))
    }
}

impl Reads {
    pub(crate) fn permits(&self, excluded: &im_rc::HashSet<Value>, actual: &im_rc::HashSet<Value>) -> bool {
        let reads = self.0.borrow();
        let Some(ids) = reads.as_ref() else { return false };
        actual.iter().all(|owner| excluded.contains(owner)
            || matches!(owner, Value::Saved(id) if !ids.contains(id)))
    }

    pub(crate) fn include(&self, callee: Option<&Self>) {
        if callee.is_some_and(|other| Rc::ptr_eq(&self.0, &other.0)) { return; }
        let mut reads = self.0.borrow_mut();
        let Some(ids) = reads.as_mut() else { return };
        let other = callee.map(|log| log.0.borrow());
        if let Some(Some(inherited)) = other.as_deref() {
            ids.extend(inherited.iter().copied());
        } else {
            *reads = None;
        }
    }
}

/// The log is shared by clones, but is not part of the Ruby execution state.
#[derive(Clone, Debug, Default)]
pub(crate) struct Exclusions {
    objects: im_rc::HashSet<Value>,
    reads: Option<Reads>,
}

impl PartialEq for Exclusions {
    fn eq(&self, other: &Self) -> bool { self.objects == other.objects }
}
impl Eq for Exclusions {}

impl Exclusions {
    pub(crate) fn tracking(objects: im_rc::HashSet<Value>, reads: Reads) -> Self {
        Self { objects, reads: Some(reads) }
    }

    // Keep the whole-object exclusion for operations which observe the
    // class itself. Direct ivar reads can consult the precise overlay.
    // Markers are part of the call contract: Reads::permits never silently
    // accepts a newly excluded class field, even if the read folded away.
    fn class_field(owner: &Value, field: &str) -> Value {
        Value::Record("excluded-class-ivar".into(), Rc::new(vec![owner.clone(), Value::text(field)]))
    }

    pub(crate) fn exclude_overlay<'a>(
        objects: &mut im_rc::HashSet<Value>, owner: &Value, fields: impl Iterator<Item = &'a String>,
    ) {
        objects.insert(owner.clone());
        if matches!(owner, Value::Class(_)) {
            objects.insert(Self::class_field(owner, ""));
            objects.extend(fields.map(|name| Self::class_field(owner, name)));
        }
    }

    pub(crate) fn forbids_ivar(&self, owner: &Value, field: &str) -> bool {
        self.contains(owner) && (!matches!(owner, Value::Class(_))
            || !self.objects.contains(&Self::class_field(owner, ""))
            || self.objects.contains(&Self::class_field(owner, field)))
    }

    pub(crate) fn contains(&self, owner: &Value) -> bool {
        if self.objects.contains(owner) { return true; }
        if let (Some(reads), Value::Saved(id)) = (&self.reads, owner) {
            if let Some(ids) = reads.0.borrow_mut().as_mut() { ids.insert(*id); }
        }
        false
    }

    pub(crate) fn include_callee(&self, reads: Option<&Reads>) {
        if let Some(log) = &self.reads { log.include(reads); }
    }

    pub(crate) fn insert(&mut self, owner: Value) {
        self.objects.insert(owner);
    }

    pub(crate) fn iter(&self) -> impl Iterator<Item = &Value> {
        self.objects.iter()
    }

    pub(crate) fn rename(&mut self, rename: impl FnMut(Value) -> Value) {
        if self.objects.is_empty() { return; }
        let next = self.objects.iter().cloned().map(rename).collect();
        if self.objects != next { self.objects = next; }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn class_overlay_excludes_the_changed_slot_and_guards_reuse() {
        let class = Value::Class("Registry".into());
        let mut excluded = im_rc::HashSet::new();
        Exclusions::exclude_overlay(&mut excluded, &class, ["@cache".into()].iter());
        let reads = Reads::default();
        let contract = Exclusions::tracking(excluded.clone(), reads.clone());
        assert!(contract.contains(&class));
        assert!(contract.forbids_ivar(&class, "@cache"));
        assert!(!contract.forbids_ivar(&class, "@entries"));
        let mut changed = excluded.clone();
        Exclusions::exclude_overlay(&mut changed, &class, ["@entries".into()].iter());
        assert!(!reads.permits(&excluded, &changed));
        let unknown = Exclusions::tracking(im_rc::hashset![class.clone()], reads);
        assert!(unknown.forbids_ivar(&class, "@entries"));
    }

    #[test]
    fn folded_checks_on_either_branch_reach_transitive_callers() {
        let child = Reads::default();
        let branches = Exclusions::tracking(Default::default(), child.clone());
        let left = branches.clone();
        assert!(!left.contains(&Value::Saved(7)));
        assert!(!branches.contains(&Value::Saved(9)));
        let parent = Reads::default();
        parent.include(Some(&child));
        let outer = Reads::default();
        outer.include(Some(&parent));
        let excluded = im_rc::hashset![Value::Saved(3)];
        let mut changed = im_rc::hashset![Value::Saved(3), Value::Saved(8)];
        assert!(outer.permits(&excluded, &changed));
        for owner in [Value::Saved(7), Value::Saved(9), Value::Class("User".into())] {
            changed.insert(owner.clone());
            assert!(!outer.permits(&excluded, &changed));
            changed.remove(&owner);
        }
    }

    #[test]
    fn an_unfinished_call_propagates_the_strict_contract() {
        let child = Reads::default();
        child.include(None);
        let parent = Reads::default();
        parent.include(Some(&child));
        assert!(!parent.permits(&Default::default(), &im_rc::hashset![Value::Saved(1)]));
    }
}
