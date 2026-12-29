//! A wire record whose entries become a fresh Ruby string-keyed Hash.
//! Field names are for the JS writer. Wasm only needs physical order,
//! active alternatives, and the per-request bit for this operation.
use crate::expr::{Encoding, Types};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RowMap {
    pub tag: Option<String>,
    pub payloads: Vec<Payload>,
    pub variants: Vec<Variant>,
    pub flag: u32,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub columns: Vec<Column>,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Payload {
    pub kind: Kind,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind { S64, String, Bytes, Bool }

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Variant { Nil, Bool(bool), Field(usize) }

/// A key and the allowed tags of its payload, in wire order. The decoder
/// verifies this contract before a projected row becomes observable.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Column {
    pub key: String,
    pub tag: u8,
    pub nullable: bool,
}

#[derive(Deserialize)]
struct Contract {
    owner: String,
    operation: String,
    field: String,
    arguments: Vec<String>,
    columns: Vec<Column>,
}

impl RowMap {
    pub(crate) fn specialize(&mut self, owner: &str, operation: &str, field: &str,
        args: &[crate::host::WireArgument]) -> Result<(), String> {
        static CONTRACTS: std::sync::OnceLock<Result<Vec<Contract>, String>> = std::sync::OnceLock::new();
        let contracts = CONTRACTS.get_or_init(|| {
            let Some(path) = std::env::var_os("CHIBURU_ROW_CONTRACTS") else { return Ok(vec![]) };
            let bytes = std::fs::read(path).map_err(|e| format!("reading row contracts: {e}"))?;
            serde_json::from_slice(&bytes).map_err(|e| format!("invalid row contracts: {e}"))
        }).as_ref().map_err(Clone::clone)?;
        for contract in contracts {
            if contract.owner != owner || contract.operation != operation || contract.field != field
                || contract.arguments.len() > args.len() || !contract.arguments.iter().zip(args).all(|(s, a)|
                    matches!(&a.value, crate::value::Value::Bytes(bytes) if bytes.as_ref() == s.as_bytes()))
            { continue; }
            let mut keys = std::collections::BTreeSet::new();
            if self.tag.is_none() || contract.columns.is_empty() || contract.columns.len() > 64
                || contract.columns.iter().any(|c| !c.key.is_ascii() || !keys.insert(&c.key)
                    || !matches!(self.variants.get(c.tag as usize), Some(Variant::Field(_)))
                    || (c.nullable && self.variants.first() != Some(&Variant::Nil)))
            { return Err("invalid Host row contract".into()); }
            self.columns.clone_from(&contract.columns);
            break;
        }
        Ok(())
    }

    pub(crate) fn column(&self, key: &[u8]) -> Option<(Types, Option<Encoding>)> {
        let column = self.columns.iter().find(|c| c.key.as_bytes() == key)?;
        let Variant::Field(i) = self.variants[column.tag as usize] else { return None };
        let (ty, encoding) = match self.payloads[i].kind {
            Kind::String => (Types::BYTES, Some(Encoding::Utf8)),
            Kind::Bytes => (Types::BYTES, Some(Encoding::Binary)),
            Kind::S64 => (Types::INT, None),
            Kind::Bool => (Types::BOOL, None),
        };
        Some((if column.nullable { ty.union(Types::NIL) } else { ty }, encoding))
    }

    pub(crate) fn parse(value: &serde_json::Value) -> Result<Self, String> {
        let map: Self = serde_json::from_value(value.clone()).map_err(|e| format!("invalid row map: {e}"))?;
        if !map.columns.is_empty() || !(1..=256).contains(&map.variants.len())
            || (map.tag.is_none() && map.variants.as_slice() != [Variant::Field(0)])
            || map.variants.iter().any(|v| matches!(v, Variant::Field(i) if *i >= map.payloads.len()))
            || (map.flag != 0 && (!map.flag.is_power_of_two() || map.flag == 1))
        {
            return Err("invalid row map variant or flag".into());
        }
        Ok(map)
    }

    pub(crate) fn permits(&self, tag: usize) -> bool {
        self.columns.is_empty() || self.columns.iter().any(|c|
            tag == c.tag as usize || (tag == 0 && c.nullable))
    }

    // Only selected payloads reach the Ruby Hash. A text key does not
    // imply that a value (for example a database blob) is also UTF-8.
    pub(crate) fn string_encodings(&self) -> impl Iterator<Item = Encoding> + '_ {
        self.variants.iter().enumerate().filter_map(|(tag, variant)| {
            if !self.permits(tag) { return None; }
            let Variant::Field(index) = variant else { return None };
            match self.payloads[*index].kind {
                Kind::String => Some(Encoding::Utf8),
                Kind::Bytes => Some(Encoding::Binary),
                Kind::S64 | Kind::Bool => None,
            }
        })
    }

    pub(crate) fn value_types(&self) -> Types {
        // Even when all present values have one type, [] can miss.
        self.variants.iter().fold(Types::NIL, |types, variant| {
            types.union(match variant {
                Variant::Nil => Types::NIL,
                Variant::Bool(_) => Types::BOOL,
                Variant::Field(i) => match self.payloads[*i].kind {
                    Kind::S64 => Types::INT,
                    Kind::String | Kind::Bytes => Types::BYTES,
                    Kind::Bool => Types::BOOL,
                },
            })
        })
    }
}

// A Host reply constructs fresh Strings. Only a retag reachable after a
// successful reply can invalidate its column encodings. Check the residual
// program, including calls and loop back edges, before using the result.
pub(crate) fn stable_encodings(plan: &crate::plan::Plan) -> bool {
    // A tag write can alias a projected column without invalidating it.
    // Check text and byte payloads separately: a UTF-8 write preserves a
    // text column but would invalidate a blob read on the same path.
    [Encoding::Utf8, Encoding::Binary].into_iter().all(|mode| stable_encoding(plan, mode))
}

fn stable_encoding(plan: &crate::plan::Plan, mode: Encoding) -> bool {
    use crate::{host::Invocation, plan::{EachNode, Node}, runtime_hashes::Action};
    const ROW: u8 = 1;
    const RETAG: u8 = 2;
    let host = |call: &Invocation| {
        let projects = call.outputs.iter().filter_map(|slot| slot.kind.map_list()).any(|map|
            !map.columns.is_empty() && map.string_encodings().any(|encoding| encoding == mode));
        if projects { ROW } else { 0 }
    };
    let effects = |node: &Node, summaries: &[u8]| {
        let action = |action: &Action| match action {
            Action::NativeCall { function, .. } => summaries[*function],
            Action::RetagString { encoding, .. } if *encoding != mode => RETAG,
            Action::ReplaceString { copy_encoding: true, .. } => RETAG,
            _ => 0,
        };
        match node {
            Node::Host { call, .. } => host(call),
            Node::IteratorHash { action: op, .. } => action(op),
            Node::ArrayEach { iteration, .. } => {
                let mut flags = 0;
                iteration.walk_nodes(&mut |n| match n {
                    EachNode::Host { call, .. } => flags |= host(call),
                    EachNode::Hash { action: op, .. } => flags |= action(op),
                    _ => {}
                });
                flags
            }
            _ => 0,
        }
    };
    // Propagate the two effects through recursive call groups.
    let mut summaries = vec![0; plan.native_functions.len()];
    loop {
        let mut changed = false;
        for (i, f) in plan.native_functions.iter().enumerate() {
            let Some(body) = &f.body else { continue };
            let flags = body.nodes.iter().fold(0, |v, n| v | effects(n, &summaries));
            changed |= flags != summaries[i];
            summaries[i] = flags;
        }
        if !changed { break; }
    }
    for body in std::iter::once(plan).chain(plan.native_functions.iter().filter_map(|f| f.body.as_deref())) {
        let mut pending = Vec::new();
        let mut returns = Vec::new();
        for node in &body.nodes {
            if let Node::Region { next, failures, .. } = node {
                returns.extend(next.iter().chain(failures).copied());
            }
            let flags = effects(node, &summaries);
            if flags & ROW != 0 {
                match node {
                    Node::Host { success, .. } => pending.push(*success),
                    Node::IteratorHash { next, .. } => pending.push(*next),
                    Node::ArrayEach { next, failures, .. } => {
                        // A later iteration can follow any earlier one.
                        if flags & RETAG != 0 { return false; }
                        pending.push(*next);
                        pending.extend(failures);
                    }
                    _ => unreachable!(),
                }
            }
        }
        let mut seen = vec![false; body.nodes.len()];
        while let Some(at) = pending.pop() {
            if std::mem::replace(&mut seen[at.0 as usize], true) { continue; }
            let node = body.get(at);
            if effects(node, &summaries) & RETAG != 0 { return false; }
            match node {
                Node::Branch { yes, no, .. } => pending.extend([yes, no]),
                Node::Host { success, error, range, .. } => pending.extend([success, error, range]),
                Node::Jump(next) | Node::IteratorHash { next, .. } => pending.push(*next),
                Node::RackHeaders { success, failure, .. } => pending.extend([success, failure]),
                Node::RackEncode { success, failure, invalid_name } => pending.extend([success, failure, invalid_name]),
                Node::ArrayEach { next, failures, .. } => {
                    pending.push(*next);
                    pending.extend(failures);
                }
                Node::Region { entry, .. } => pending.push(*entry),
                Node::RegionExit(_) | Node::RegionReturn(_) => pending.extend(&returns),
                Node::Loop { body, next, .. } => pending.extend([body, next]),
                Node::LoopNext { id, .. } => {
                    for n in &body.nodes {
                        if let Node::Loop { id: owner, body, next, .. } = n {
                            if id == owner { pending.extend([body, next]); }
                        }
                    }
                }
                Node::Exit(_) | Node::RackResult(_) | Node::TextResult(_) | Node::Response => {}
            }
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn lookup_includes_misses_but_only_selected_payloads() {
        let mut layout = json!({
            "tag":"type", "payloads":[{"kind":"bool"},{"kind":"s64"},{"kind":"string"}],
            "variants":[1,null,1], "flag":4,
        });
        assert_eq!(RowMap::parse(&layout).unwrap().value_types(), Types::NIL.union(Types::INT));
        layout["variants"] = json!([false,2,true]);
        assert_eq!(RowMap::parse(&layout).unwrap().value_types(),
                   Types::NIL.union(Types::BOOL).union(Types::BYTES));
        layout["variants"] = json!([3]);
        assert!(RowMap::parse(&layout).is_err());
    }

    #[test]
    fn only_active_text_and_blob_values_contribute_encodings() {
        let mut layout = json!({
            "tag":"type", "payloads":[{"kind":"string"},{"kind":"bytes"},{"kind":"bool"}],
            "variants":[null,2,false,0], "flag":4,
        });
        let encodings = |layout: &serde_json::Value| {
            RowMap::parse(layout).unwrap().string_encodings().collect::<Vec<_>>()
        };
        assert_eq!(encodings(&layout), [Encoding::Utf8]);
        layout["variants"] = json!([1,0]);
        assert_eq!(encodings(&layout), [Encoding::Binary, Encoding::Utf8]);
        layout["variants"] = json!([null,true,2]);
        assert!(encodings(&layout).is_empty());
    }

    #[test]
    fn row_proof_only_rejects_reachable_encoding_changes() {
        use crate::{host::{Invocation, Scalar, Slot}, ids::NodeId, plan::{Node, Plan},
                    runtime_hashes::Action, value::Value};

        let retag = |encoding| Action::RetagString { target: Value::Nil, encoding };
        let check = |tags: &[u8], action, success, next| {
            let mut layout = RowMap::parse(&json!({
                "tag":"type", "payloads":[{"kind":"string"},{"kind":"bytes"},{"kind":"s64"}],
                "variants":[null,0,1,2], "flag":4,
            })).unwrap();
            layout.columns = tags.iter().map(|&tag| Column {
                key: tag.to_string(), tag, nullable: true,
            }).collect();
            let kind = Scalar::List(Box::new(Scalar::StringMap(Box::new(layout))));
            let call = Invocation {
                codec: Default::default(), event: 0, module: String::new(), name: String::new(),
                owner: String::new(), args: vec![], outputs: vec![Slot { kind, value: Value::Nil }],
                error_start: None, error: Value::Nil, result: Value::Nil, destination: 0,
                expected_wire: None, expected_list_length: None, expected_span: None,
                chunked_uri: false, substitution: None, continue_with: None,
            };
            let mut plan = Plan::default();
            plan.nodes = vec![
                Node::Host { call: call.into(), success: NodeId(success), error: NodeId(2), range: NodeId(2) },
                Node::IteratorHash { action: std::rc::Rc::new(action), next: NodeId(next) },
                Node::Response,
            ];
            plan.root = Some(NodeId(if next == 0 { 1 } else { 0 }));
            stable_encodings(&plan)
        };
        for (tag, same, other) in [(1, Encoding::Utf8, Encoding::Binary), (2, Encoding::Binary, Encoding::Utf8)] {
            assert!(check(&[tag], retag(same), 1, 2));
            assert!(!check(&[tag], retag(other), 1, 2));
            assert!(!check(&[tag], retag(Encoding::Ascii), 1, 2));
            assert!(!check(&[1, 2], retag(same), 1, 2));
            assert!(check(&[tag], retag(other), 2, 0)); // only before the reply
            assert!(!check(&[tag], retag(other), 1, 0)); // loop back to the write
            for copy_encoding in [false, true] {
                let replace = Action::ReplaceString { target: Value::Nil, source: Value::Nil, copy_encoding };
                assert_eq!(check(&[tag], replace, 1, 2), !copy_encoding);
            }
        }
        assert!(check(&[3], retag(Encoding::Ascii), 1, 2));
    }

    #[test]
    fn a_layout_uses_one_non_query_bit_or_public_wit() {
        for (flag, valid) in [(0u32,true), (1,false), (3,false), (4,true), (1<<31,true)] {
            let layout = json!({"tag":null,"payloads":[{"kind":"bytes"}],"variants":[0],"flag":flag});
            assert_eq!(RowMap::parse(&layout).is_ok(), valid);
        }
    }
}
