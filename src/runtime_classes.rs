//! Two storage layouts can each represent one nominal Hash subclass per
//! program. Source methods are hints for choosing a layout, not proofs
//! about the values in a particular instance.
//! Dispatch, including key and value conversion, stays in Ruby.
use crate::{expr::{self, Types}, flow::Record, value::Value, world::World};
use std::rc::Rc;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct RuntimeClasses {
    delegated: Option<Rc<str>>,
    nested: Option<Rc<str>>,
}

/// A nominal wrapper can expose the accumulator without copying it.
/// This is a layout hint only. The accessor still executes normally.
fn identity_reader(record: &Record) -> bool {
    let [enter, ret] = record.instructions.as_slice() else { return false };
    enter.op == crate::opcode::Opcode::Enter && enter.args.as_ref() == [0]
        && ret.op == crate::opcode::Opcode::ReturnSelf && record.catch_handlers.is_empty()
        && record.instructions.iter().all(|row| row.aot_jump_target.is_none()
            && row.core_fixed.is_none() && row.core_operation.is_none())
}

fn unique<'a>(mut names: impl Iterator<Item = &'a str>) -> Option<Rc<str>> {
    let first = names.next()?;
    names.next().is_none().then(|| first.into())
}

impl RuntimeClasses {
    pub(crate) fn discover(world: &World, records: &im_rc::HashMap<u64, Rc<Record>>) -> Self {
        let Some(hash) = world.classes.get("Hash").and_then(|class| class["id"].as_u64())
            else { return Self::default() };
        let mut candidates = vec![];
        let mut wrappers = vec![];
        for (name, class) in world.classes.iter() {
            if class["super"].as_u64() != Some(hash) {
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
            } else {
                // Only an otherwise plain direct subclass is a candidate for
                // nested storage. Promotion still checks contents and writes.
                let prefix = format!("{name}#");
                let mut methods = world.snapshot["methods"].as_object().into_iter()
                    .flat_map(|table| table.iter()).filter(|(key, _)| key.starts_with(&prefix)).peekable();
                if methods.peek().is_some() && methods.all(|(key, rid)| {
                    let selector = &key[prefix.len()..];
                    world.snapshot["core_methods"][format!("Hash#{selector}")].is_null()
                        && rid.as_u64().and_then(|id| records.get(&id)).is_some_and(|r| identity_reader(r))
                }) {
                    wrappers.push(name.as_str());
                }
            }
        }
        // Never conflate two nominal classes in a tag. If equally suitable
        // candidates compete, leave them on their ordinary source paths.
        let paired = candidates.iter().any(|(paired, _)| *paired);
        let names = candidates.into_iter().filter_map(|(matched, name)| (matched == paired).then_some(name.as_str()));
        Self { delegated: unique(names), nested: unique(wrappers.into_iter()) }
    }

    pub(crate) fn hash_subclass(&self) -> Option<&str> { self.delegated.as_deref() }

    pub(crate) fn nested_hash(&self) -> Option<&str> { self.nested.as_deref() }

    pub(crate) fn is_nested(&self, class: &str) -> bool { self.nested_hash() == Some(class) }

    pub(crate) fn is_subclass(&self, class: &str) -> bool { self.hash_subclass() == Some(class) }

    pub(crate) fn represented_hash(&self, class: &str) -> bool {
        self.is_nested(class) || self.is_subclass(class)
    }

    pub(crate) fn class<'a>(&'a self, value: &'a Value) -> &'a str {
        if matches!(value, Value::Dynamic { types: Types::INDIFFERENT_HASH, .. }) {
            if let Some(class) = self.hash_subclass() { return class; }
        }
        if matches!(value, Value::Dynamic { types: Types::QUERY_PARAMS, .. }) {
            if let Some(class) = self.nested_hash() { return class; }
        }
        value.class()
    }

    // Copy just the name handle before dispatch, so the caller can still
    // record method dependencies in the World during iteration.
    pub(crate) fn iter(&self) -> impl Iterator<Item = (Types, u16, &str)> {
        expr::CLASS_DOMAINS.into_iter().map(|(kind, tag, class)| {
            let name = match kind {
                Types::INDIFFERENT_HASH => self.hash_subclass().unwrap_or(class),
                Types::QUERY_PARAMS => self.nested_hash().unwrap_or(class),
                _ => class,
            };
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
    fn nested_hash_tag_requires_one_unambiguous_wrapper() {
        let mut snapshot = json!({
            "objects": [], "classes": {"Hash":{"id":1},"Catalog":{"id":2,"super":1}},
            "methods": {"Catalog#as_index":5},
            "ireps":[{"id":5,"nregs":2,"ilen":5,"instructions":[
                {"pc":0,"op":"ENTER","args":[0]}, {"pc":4,"op":"RETSELF","args":[]}
            ]}]
        });
        let discover = |input| {
            let world = World::new(input).unwrap();
            crate::machine::Machine::new(world).unwrap().world.runtime_classes
        };
        let one = discover(snapshot.clone());
        assert_eq!(one.nested_hash(), Some("Catalog"));
        assert_eq!(one.hash_subclass(), None);
        assert_eq!(one.iter().find(|(kind, ..)| *kind == Types::QUERY_PARAMS).unwrap().2, "Catalog");
        snapshot["classes"]["Lookup"] = json!({"id":3,"super":1});
        snapshot["methods"]["Lookup#as_index"] = json!(5);
        assert_eq!(discover(snapshot.clone()).nested_hash(), None);
        snapshot["ireps"][0]["instructions"][0]["args"] = json!([262144]);
        assert_eq!(discover(snapshot).nested_hash(), None);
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
