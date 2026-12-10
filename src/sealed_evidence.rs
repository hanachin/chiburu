//! Shared, ordered proof data. Types used here contain no loop bindings.
use serde::Serialize;
use std::{ops::Deref, rc::Rc};

#[derive(Clone, Debug, Default, Serialize)]
#[serde(transparent)]
pub(crate) struct Snapshot<T>(Rc<T>);

impl<T> From<T> for Snapshot<T> {
    fn from(value: T) -> Self { Self(Rc::new(value)) }
}

impl<T> Deref for Snapshot<T> {
    type Target = T;
    fn deref(&self) -> &T { &self.0 }
}

impl<T: PartialEq> PartialEq for Snapshot<T> {
    fn eq(&self, other: &Self) -> bool {
        Rc::ptr_eq(&self.0, &other.0) || self.0 == other.0
    }
}

impl<T: Clone> Snapshot<T> {
    pub(crate) fn edit(&mut self) -> &mut T { Rc::make_mut(&mut self.0) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn replay_shares_evidence_and_export_detaches_repeated_rows() {
        let row = json!({"irep": 3, "detail": ["argument", 7]});
        let source = Snapshot::from(vec![row.clone(), row.clone()]);
        let mut replay = source.clone();
        assert!(Rc::ptr_eq(&source.0, &replay.0));
        let mut exported = serde_json::to_value(&replay).unwrap();
        exported[0]["irep"] = json!(8);
        assert_eq!(exported[1], row);
        assert_eq!(source[0], row);
        replay.edit().push(json!({"irep": 2}));
        assert_eq!(source.len(), 2);
        assert_eq!(replay.len(), 3);
        println!("sealed-observation {}", json!({"evidence_rows": source.len()}));
    }
}
