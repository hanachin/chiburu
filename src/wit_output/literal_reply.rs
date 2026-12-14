//! Encode the final WIT record at compile time for a finite choice of byte strings.
use crate::wasm_commands::Code;
use super::*;
use crate::{plan::{Node, Plan}, runtime_hashes::Action};

fn constant_source<'a>(arena: &'a Expressions, mut value: &'a Value) -> &'a Value {
    while let Value::Dynamic { id, .. } = value {
        if arena.source_frames.contains(id) { break; }
        match &arena.nodes[id.0 as usize] {
            Expr::Copy { value: input } | Expr::Encoded { value: input, request_input: false, .. } => value = input,
            _ => break,
        }
    }
    value
}

// In a forward application graph a slot with mutually exclusive writers is
// immutable after its first assignment. Nested invocations have a separate CFG.
fn stable_slot(plan: &Plan, arena: &Expressions, test: &Value) -> bool {
    let Value::Dynamic { id, .. } = test else { return false; };
    if !arena.return_choices.contains(id) { return false; }
    let Expr::HandlerValue { event, field: 0, .. } = arena.nodes[id.0 as usize] else { return false; };
    if plan.nodes.iter().any(|n| matches!(n, Node::Region { .. } | Node::ArrayEach { .. })) { return false; }
    let Ok(graph) = crate::residual_cfg::Graph::application(plan) else { return false; };
    let mut assigned = vec![false; plan.nodes.len()];
    let mut found = false;
    for (index, node) in plan.nodes.iter().enumerate() {
        let writes = matches!(node.hash_operation(), Some(Action::HandlerValues { event: e, values })
            if *e == event && matches!(values.as_slice(), [Value::Bool(_)]));
        if let Some(Action::HandlerValues { event: e, .. }) = node.hash_operation() {
            if *e == event && !writes { return false; }
        }
        if writes && assigned[index] { return false; }
        found |= writes;
        if writes || assigned[index] {
            for target in graph.edges[index].ordered() { assigned[target] = true; }
        }
    }
    found
}

#[chiburu_wasm_templates::lower]
impl Emitter<'_> {
    pub(super) fn literal_reply(&mut self, response: &Response, locals: &mut Code) -> Result<Option<Code>, String> {
        let (Value::Integer(status), ResponseHeaders::Fields(fields), ResponseBody::Chunks(chunks)) =
            (&response.status, &response.headers, &response.body) else { return Ok(None); };
        if !fields.is_empty() || chunks.is_empty() || chunks.len() > 8 { return Ok(None); }
        let Some(status) = status.to_u32().filter(|n| (100..=599).contains(n)) else { return Ok(None); };
        let arena = self.expressions();
        if arena.mutates_strings() || crate::string_join::compatible(&arena, chunks).is_err() { return Ok(None); }
        let mut test = None;
        let (mut yes, mut no) = (Vec::new(), Vec::new());
        for chunk in chunks {
            let (a, b) = match constant_source(&arena, chunk) {
                Value::Bytes(bytes) => (bytes, bytes),
                Value::Dynamic { id, .. } => {
                    let Expr::Select { test: predicate, yes: Value::Bytes(a), no: Value::Bytes(b) } =
                        &arena.nodes[id.0 as usize] else { return Ok(None); };
                    if test.is_some_and(|prior| prior != predicate.as_ref()) { return Ok(None); }
                    test = Some(predicate.as_ref());
                    (a, b)
                }
                _ => return Ok(None),
            };
            // Bound duplication in static data when alternatives have large common chunks.
            if yes.len() + a.len() > 128 || no.len() + b.len() > 128 { return Ok(None); }
            yes.extend_from_slice(a); no.extend_from_slice(b);
        }
        let Some(test) = test else { return Ok(None); };
        if !crate::expr::stable_request_test(&arena, test) && !stable_slot(&self.app.plan, &arena, test) {
            return Ok(None);
        }
        let test = test.clone();
        drop(arena);
        let condition = self.condition(&test)?;
        locals.push_str("(local $reply i32)");
        let mut frame = |body: Vec<u8>| -> Result<Code, String> {
            let size = body.len() + 12;
            let mut bytes = Vec::with_capacity(size);
            bytes.extend(status.to_le_bytes());
            bytes.extend(0u32.to_le_bytes());
            bytes.extend((body.len() as u32).to_le_bytes());
            bytes.extend(body);
            let address = self.raw_bytes(bytes)?;
            Ok(format!("(memory.copy (local.tee $reply (call $alloc (i32.const {size}))) {address}(i32.const {size}))(i32.const 0)(local.get $reply)(i32.const {size})"))
        };
        Ok(Some(format!("(if (result i32 i32 i32) {condition} (then {})(else {}))", frame(yes)?, frame(no)?)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::expr::Types;

    #[test]
    fn two_writes_on_one_path_cannot_be_observed_as_a_constant_choice() {
        let mut plan = Plan::default();
        let mut arena = Expressions::default();
        let test = arena.fresh(Expr::HandlerValue { event: 0, field: 0, encoding: None, modes: None, element: None,
            joined_string: false, shared_heap_read: false }, Types::BOOL);
        let Value::Dynamic { id, .. } = test else { unreachable!() };
        arena.return_choices.insert(id);
        let first = plan.push(Node::Response);
        let second = plan.push(Node::Response);
        let end = plan.push(Node::Response);
        plan.root = Some(first);
        let store = |flag, next| Node::IteratorHash {
            action: Action::HandlerValues { event: 0, values: vec![Value::Bool(flag)] }.into(), next,
        };
        plan.nodes[first.0 as usize] = store(true, second);
        plan.nodes[second.0 as usize] = store(false, end);
        assert!(!stable_slot(&plan, &arena, &test));
        plan.nodes[second.0 as usize] = Node::Jump(end);
        assert!(stable_slot(&plan, &arena, &test));
    }
}
