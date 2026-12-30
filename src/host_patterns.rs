//! Collect Regexp Host sources from emitted calls for static host packaging.
use crate::{
    expr::Expressions,
    host::{Invocation, Scalar},
};
use serde::Serialize;
use std::{
    collections::BTreeSet,
    fmt::Write,
};

#[derive(Default, Serialize)]
pub struct Inventory {
    complete: bool,
    sites: usize,
    unknown_sources: Vec<String>,
    patterns: Vec<Pattern>,
    basis: &'static str,
}

#[derive(Serialize)]
struct Pattern {
    source_hex: String,
    options: i64,
    operations: BTreeSet<String>,
}

fn source(call: &Invocation, arena: &Expressions) -> Option<(Vec<u8>, i64)> {
    let [source, flags, ..] = &call.args[..] else {
        return None;
    };
    if !matches!(source.kind, Scalar::Bytes { .. }) || !matches!(flags.kind, Scalar::Integer { .. }) {
        return None;
    }
    let (bytes, _) = arena.literal_content(&source.value)?;
    Some((bytes, flags.value.small().ok()?))
}

impl Inventory {
    pub(crate) fn record(&mut self, call: &Invocation, arena: &Expressions) {
        if call.owner != "Host::Regexp" { return; }
        self.sites += 1;
        // Unsupported operations cannot be served by the finite runtime.
        if !matches!(call.name.as_str(), "metadata" | "test" | "search" | "split" | "replace" | "replace-bytes" | "search-bytes") {
            self.unknown_sources.push(format!("event:{}:unsupported-operation:{}", call.event, call.name));
        } else if let Some((bytes, options)) = source(call, arena) {
            let mut source_hex = String::with_capacity(bytes.len() * 2);
            for byte in bytes { write!(&mut source_hex, "{byte:02x}").unwrap(); }
            if let Some(pattern) = self.patterns.iter_mut().find(|p| p.source_hex == source_hex && p.options == options) {
                pattern.operations.insert(call.name.clone());
            } else {
                self.patterns.push(Pattern { source_hex, options, operations: BTreeSet::from([call.name.clone()]) });
            }
        } else {
            self.unknown_sources.push(format!("event:{}:unknown-source", call.event));
        }
    }

    pub(crate) fn finish(mut self) -> Self {
        self.complete = self.unknown_sources.is_empty();
        self.basis = "emitted-host-helpers-v1";
        self.patterns.sort_by(|a, b| (&a.source_hex, a.options).cmp(&(&b.source_hex, b.options)));
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{host::WireArgument, value::Value};
    fn call(event: u32, name: &str, source: Value) -> Invocation {
        Invocation { event, module: "host".into(), name: name.into(), owner: "Host::Regexp".into(),
            args: vec![WireArgument { kind: Scalar::Bytes { utf8: true }, value: source },
                WireArgument { kind: Scalar::Integer { bytes: 8, signed: true, min: i64::MIN, max: i64::MAX }, value: Value::int(0) }],
            outputs: vec![], error_start: None, error: Value::Nil, result: Value::Nil, destination: 0,
            expected_wire: None, expected_list_length: None, expected_span: None,
            codec: Default::default(), chunked_uri: false, substitution: None, continue_with: None }
    }
    #[test]
    fn records_every_emitted_helper_even_with_duplicate_event_ids() {
        let mut inventory = Inventory::default();
        let arena = Expressions::default();
        inventory.record(&call(7, "search", Value::Bytes(b"entry".to_vec().into())), &arena);
        inventory.record(&call(7, "test", Value::Bytes(b"native".to_vec().into())), &arena);
        inventory.record(&call(8, "split", Value::Local(2)), &arena);
        let result = serde_json::to_value(inventory.finish()).unwrap();
        assert_eq!(result["sites"], 3);
        assert_eq!(result["patterns"].as_array().unwrap().len(), 2);
        assert_eq!(result["complete"], false);
    }
    #[test]
    fn unknown_operation_cannot_complete_inventory() {
        let mut inventory = Inventory::default();
        inventory.record(&call(1, "future-operation", Value::Bytes(b"a".to_vec().into())), &Expressions::default());
        let result = serde_json::to_value(inventory.finish()).unwrap();
        assert_eq!(result["complete"], false);
    }
}
