//! One runtime tag can represent one additional nominal Hash class per
//! program. Ruby delegation determines which class receives that tag.
//! Dispatch, including key and value conversion, stays in Ruby.
use crate::{expr::{self, Types}, flow::Record, value::Value, world::World};
use std::rc::Rc;

#[derive(Clone, Debug, Default)]
pub(crate) struct RuntimeClasses(Option<Rc<str>>);

impl RuntimeClasses {
    pub(crate) fn discover(world: &World, records: &im_rc::HashMap<u64, Rc<Record>>) -> Self {
        let Some(hash) = world.classes.get("Hash").and_then(|class| class["id"].as_u64())
            else { return Self::default() };
        let mut candidates = vec![];
        for (name, class) in world.classes.iter() {
            if class["super"].as_u64() != Some(hash) || name == crate::runtime_hashes::PARAMS_CLASS {
                continue;
            }
            let method = |key: &str| {
                let entry = format!("{name}#{key}");
                let rid = world.snapshot["methods"][&entry].as_u64()?;
                records.get(&rid).map(Rc::as_ref)
            };
            // Prefer a common read/write conversion. For a class that
            // overrides just one operation, its ordinary super send also
            // identifies the need to keep the subclass on promoted Hashes.
            let paired = method("[]").zip(method("[]=")).is_some_and(|(read, write)|
                crate::hash_delegate_prefix::paired(read, write));
            if paired || ["[]", "[]=", "key?", "delete", "fetch"].iter().any(|key| {
                method(key).is_some_and(|r| r.instructions.iter().any(|i| i.op == crate::opcode::Opcode::Super))
            }) {
                candidates.push((paired, name));
            }
        }
        // Never conflate two nominal classes in a tag. If equally suitable
        // candidates compete, leave them on their ordinary source paths.
        let paired = candidates.iter().any(|(paired, _)| *paired);
        let mut names = candidates.into_iter().filter_map(|(matched, name)| (matched == paired).then_some(name));
        match (names.next(), names.next()) {
            (Some(name), None) => Self(Some(name.as_str().into())),
            _ => Self::default(),
        }
    }

    pub(crate) fn hash_subclass(&self) -> Option<&str> { self.0.as_deref() }

    pub(crate) fn is_subclass(&self, class: &str) -> bool { self.hash_subclass() == Some(class) }

    pub(crate) fn represented_hash(&self, class: &str) -> bool {
        class == crate::runtime_hashes::PARAMS_CLASS || self.is_subclass(class)
    }

    pub(crate) fn class<'a>(&'a self, value: &'a Value) -> &'a str {
        if matches!(value, Value::Dynamic { types: Types::INDIFFERENT_HASH, .. }) {
            if let Some(class) = self.hash_subclass() { return class; }
        }
        value.class()
    }

    // Copy just the name handle before dispatch, so the caller can still
    // record method dependencies in the World during iteration.
    pub(crate) fn iter(&self) -> impl Iterator<Item = (Types, u16, &str)> {
        expr::CLASS_DOMAINS.into_iter().map(|(kind, tag, class)| {
            let name = if kind == Types::INDIFFERENT_HASH { self.hash_subclass().unwrap_or(class) } else { class };
            (kind, tag, name)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn classes(first: &str, second: Option<&str>) -> RuntimeClasses {
        let mut snapshot = json!({
            "objects":[], "classes":{"Hash":{"id":1}}, "methods":{},
            "ireps":[{"id":7,"nregs":6,"ilen":10,"instructions":[
                {"pc":0,"op":"ENTER","args":[262144]},
                {"pc":4,"op":"SUPER","args":[3,1]}, {"pc":7,"op":"RETURN","args":[3]}
            ]}]
        });
        for (index, name) in std::iter::once(first).chain(second).enumerate() {
            snapshot["classes"][name] = json!({"id":index + 2,"super":1});
            snapshot["methods"][format!("{name}#fetch")] = json!(7);
        }
        let world = World::new(snapshot).unwrap();
        crate::machine::Machine::new(world).unwrap().world.runtime_classes
    }

    #[test]
    fn promoted_hash_identity_is_local_to_the_program() {
        let a = classes("Catalog", None);
        let b = classes("Index", None);
        assert!(a.is_subclass("Catalog"));
        assert!(!a.is_subclass("Index"));
        assert!(b.is_subclass("Index"));
        let mut domains = a.iter();
        assert_eq!(domains.find(|(kind, ..)| *kind == Types::INDIFFERENT_HASH).unwrap().2, "Catalog");
        assert_eq!(classes("Index", Some("Catalog")).hash_subclass(), None);
    }
}
