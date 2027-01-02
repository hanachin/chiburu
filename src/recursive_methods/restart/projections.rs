//! A refused specialization falls back to inlining. The registry memoizes
//! refusals across retries, including attempts in a rolled-back child.
//! Replay the decisions consulted by a body, not the entire retry history.
use super::{Links, RejectedProjection as Key};
use super::super::SOURCE_SIGNATURE_LIMIT;
use crate::value::Value;
use std::{collections::BTreeSet, rc::Rc};

#[derive(Clone, Debug, Default)]
pub(crate) struct ProjectionReads(Vec<Rc<Key>>);

impl ProjectionReads {
    pub(crate) fn note(&mut self, key: &Key) {
        if !self.contains(key) { self.0.push(Rc::new(key.clone())); }
    }

    fn contains(&self, key: &Key) -> bool {
        self.0.iter().any(|known| **known == *key)
    }

    pub(crate) fn include(&mut self, other: &Self) {
        for key in &other.0 {
            if !self.contains(key) { self.0.push(key.clone()); }
        }
    }

    pub(crate) fn relink(&mut self, links: &Links) -> Result<(), &'static str> {
        for key in &mut self.0 {
            let record = links.current(key.record)?;
            if record != key.record { Rc::make_mut(key).record = record; }
        }
        Ok(())
    }

    pub(crate) fn is_empty(&self) -> bool { self.0.is_empty() }

    pub(super) fn keys(&self) -> impl Iterator<Item = &Key> {
        self.0.iter().map(Rc::as_ref)
    }

    // The summary is valid at the same call boundary. An attempted
    // specialization which failed and fell back to inlining can already
    // be memoized on a later retry. A *successful* one must still be
    // available, and an inherited refusal must still hold.
    pub(super) fn stage(&self, before: &[Key], after: &[Key], current: &[Key]) -> Option<Vec<Key>> {
        let added = after.strip_prefix(before)?;
        let mut records = BTreeSet::new();
        for key in self.keys() {
            // A lookup in two empty rows needs no portable identity.
            if !portable(key) && after.iter().chain(current).any(|row| row.record == key.record) {
                return None;
            }
            records.insert(key.record);
            if !added.contains(key) && before.contains(key) != current.contains(key) { return None; }
        }
        let mut append = Vec::new();
        for key in added {
            if !self.contains(key) { return None; }
            if !current.contains(key) { append.push(key.clone()); }
        }
        // At saturation a previously absent key may have been inlined
        // solely because the limit was reached. Require the same history.
        for record in records {
            let same = |key: &&Key| key.record == record;
            if (after.iter().filter(same).count() >= SOURCE_SIGNATURE_LIMIT
                || current.iter().chain(&append).filter(same).count() >= SOURCE_SIGNATURE_LIMIT)
                && !before.iter().filter(same).eq(current.iter().filter(same))
            { return None; }
        }
        Some(append)
    }
}

// A failed attempt can refer to a discarded expression or local object.
// Never transfer such identities. The other operands are argument positions,
// scalar kinds and domains checked against the admission facts.
fn portable(key: &Key) -> bool {
    let stable = |v: &Value| matches!(v, Value::Saved(_) | Value::Class(_));
    key.saved_arrays.is_empty() && key.environment_receiver.as_ref().is_none_or(stable) && key.excluded_objects.iter().all(stable)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(id: u64) -> Key {
        Key {
            record: 9, saved_arrays: Default::default(), entry: None, projection: None, environment_receiver: Some(Value::Saved(1)),
            environment: false, source_arity: 0, environment_inputs: vec![], assignment: None,
            string_producer: false, value_producer: true, transfer_targets: Default::default(), arguments: vec![],
            active_exception: None, distinct_exception_roots: true, ambient_independent: true,
            excluded_objects: im_rc::hashset![Value::Saved(id)],
        }
    }

    #[test]
    fn only_consulted_signatures_constrain_replay() {
        let mut reads = ProjectionReads::default();
        reads.note(&key(1));
        let previous = [key(1), key(2)];
        assert_eq!(reads.stage(&previous, &previous, &[key(3), key(1)]), Some(vec![]));
        assert_eq!(reads.stage(&previous, &previous, &[key(2)]), None);
        assert_eq!(reads.stage(&[], &[], &[key(1)]), None);
    }

    #[test]
    fn refusals_are_staged_once_and_preserve_unrelated_decisions() {
        let mut child = ProjectionReads::default();
        child.note(&key(1));
        child.note(&key(2));
        let mut reads = ProjectionReads::default();
        reads.include(&child);
        let after = [key(1), key(2)];
        let mut current = vec![key(2), key(3)];
        let staged = reads.stage(&[], &after, &current).unwrap();
        assert_eq!(staged, vec![key(1)]);
        current.extend(staged);
        assert_eq!(reads.stage(&[], &after, &current), Some(vec![]));
        assert_eq!(reads.stage(&[], &[key(4)], &current), None);
        assert_eq!(reads.stage(&[key(3)], &after, &current), None);
    }

    #[test]
    fn capacity_and_local_identity_cannot_be_inferred_from_membership() {
        let mut reads = ProjectionReads::default();
        reads.note(&key(0));
        let full: Vec<_> = (1..=SOURCE_SIGNATURE_LIMIT as u64).map(key).collect();
        assert_eq!(reads.stage(&[], &[], &full), None);
        assert_eq!(reads.stage(&full, &full, &[]), None);
        assert_eq!(reads.stage(&full, &full, &full), Some(vec![]));
        let mut local = key(7);
        local.environment_receiver = Some(Value::Local(0));
        reads.note(&local);
        assert_eq!(reads.stage(&[], &[local], &[]), None);
    }
}
