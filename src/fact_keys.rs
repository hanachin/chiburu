//! An immutable structural key for a set of interned analysis facts.
use crate::ids::NameId;
use std::{collections::BTreeSet, rc::Rc};

#[derive(Clone, Debug, Default)]
pub struct FactSet(Rc<BTreeSet<NameId>>);

impl FactSet {
    pub fn iter(&self) -> impl Iterator<Item = &NameId> {
        self.0.iter()
    }

    pub(crate) fn contains(&self, name: &NameId) -> bool {
        self.0.contains(name)
    }

    pub(crate) fn includes(&self, required: &BTreeSet<NameId>) -> bool {
        required.is_subset(&self.0)
    }

    pub(crate) fn len(&self) -> usize {
        self.0.len()
    }

    pub(crate) fn publish(&mut self, members: &BTreeSet<NameId>) {
        if !self.includes(members) {
            Rc::make_mut(&mut self.0).extend(members);
        }
    }
}

impl From<BTreeSet<NameId>> for FactSet {
    fn from(values: BTreeSet<NameId>) -> Self {
        Self(Rc::new(values))
    }
}

impl PartialEq for FactSet {
    fn eq(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.0, &other.0) || self.0 == other.0
    }
}

impl Eq for FactSet {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn observations_share_storage_and_keep_the_old_value_after_publication() {
        let mut live = FactSet::from(BTreeSet::from([NameId(1)]));
        let observed = live.clone();
        live.publish(&BTreeSet::from([NameId(1)]));
        assert!(Rc::ptr_eq(&live.0, &observed.0));
        live.publish(&BTreeSet::from([NameId(2)]));
        assert!(!Rc::ptr_eq(&live.0, &observed.0));
        assert_eq!(observed, FactSet::from(BTreeSet::from([NameId(1)])));
        assert_ne!(live, observed);
    }
}
