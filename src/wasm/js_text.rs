//! String operands that can stay in the engine across Ruby operations.
use super::{expr, Code, Emitter, Encoding, Expr, Expressions, PureOp, R, Types, Value};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub(super) struct Text {
    literals: BTreeMap<String, usize>,
    consumers: Vec<u8>,
    elided: usize,
    // A second demand for the same expression can still need Ruby identity.
    // Keep text-returning functions separate from the normal pointer ABI.
    returns: BTreeSet<u32>,
    pub(super) pending: Vec<u32>,
    // Only required, immutable fields of a closed Rack contract qualify.
    inputs: BTreeMap<u32, u32>,
    dependencies: BTreeMap<u32, Vec<u32>>,
    active: Vec<u32>,
}

impl Text {
    pub(super) fn new(arena: &Expressions, enabled: bool) -> Self {
        if !enabled {
            return Self::default();
        }
        let mut consumers = vec![0u8; arena.nodes.len()];
        for expr in &arena.nodes {
            expr.visit_inputs(|input| {
                if let Value::Dynamic { id, .. } = input {
                    let n = &mut consumers[id.0 as usize];
                    *n = n.saturating_add(1);
                }
            });
        }
        let mut plan = Self { consumers, ..Self::default() };
        if arena.request_field_names.is_some() && !arena.shared_string_writes {
            plan.index_inputs(arena);
        }
        plan
    }

    // A field can be copied or retagged on its way into a text expression.
    // Track the origin separately from the effective tag of the last view.
    fn index_inputs(&mut self, arena: &Expressions) {
        let mut origins = BTreeMap::new();
        let Some(index) = super::request_index::Index::new(arena) else { return };
        for (i, node) in arena.nodes.iter().enumerate() {
            let i = i as u32;
            let (slot, utf8) = match node {
                Expr::Field(key) if arena.required_request_fields.contains(key) => {
                    let Some(slot) = index.slot(key) else { continue };
                    (slot as u32, true)
                }
                Expr::Encoded { value: Value::Dynamic { id, .. }, encoding, .. } => {
                    let Some(&slot) = origins.get(&id.0) else { continue };
                    (slot, *encoding == Encoding::Utf8)
                }
                Expr::Copy { value: Value::Dynamic { id, .. } } => {
                    if let Some(fields) = self.dependencies.get(&id.0) {
                        self.dependencies.insert(i, fields.clone());
                    }
                    let Some(&slot) = origins.get(&id.0) else { continue };
                    (slot, self.inputs.contains_key(&id.0))
                }
                Expr::Apply { op: PureOp::Concat, args } => {
                    // Bound each helper signature, not the Rack field index.
                    // Other operands borrow references from the request table.
                    let mut fields = Vec::new();
                    for arg in args {
                        if let Value::Dynamic { id, .. } = arg {
                            for &slot in self.fields(id.0) {
                                if fields.len() == 8 { break; }
                                if !fields.contains(&slot) { fields.push(slot); }
                            }
                        }
                    }
                    if !fields.is_empty() { self.dependencies.insert(i, fields); }
                    continue;
                }
                _ => continue,
            };
            origins.insert(i, slot);
            if utf8 && !(arena.shared_string_retags && arena.may_alias_retagged_string(
                &Value::Dynamic { id: super::ExprId(i), types: Types::BYTES }
            )) {
                self.inputs.insert(i, slot);
                self.dependencies.insert(i, vec![slot]);
            }
        }
    }

    fn fields(&self, id: u32) -> &[u32] {
        self.dependencies.get(&id).map(Vec::as_slice).unwrap_or_default()
    }

    #[chiburu_wasm_templates::lower]
    fn input(&self, slot: u32) -> Code {
        if self.active.contains(&slot) {
            format!("(local.get $str{slot})(local.get $len{slot})(local.get $ref{slot})")
        } else {
            let offset = 8 * slot;
            format!("(call $js_input (i32.add (global.get $table)(i32.const {offset})))")
        }
    }

    // A literal only saves a host decode when its peer can be JS-backed.
    // Keep class names, error text and other byte-only joins out of the
    // import section. Unknown producers retain the generic runtime path.
    fn candidate<'a>(arena: &'a Expressions, mut value: &'a Value) -> bool {
        if arena.encoding(value).is_some_and(|e| e != Encoding::Utf8) { return false; }
        while let Value::Dynamic { id, .. } = value {
            match &arena.nodes[id.0 as usize] {
                Expr::Copy { value: input } | Expr::Snapshot { value: input, .. }
                | Expr::Encoded { value: input, .. } | Expr::KnownBytes { value: input, .. } => value = input,
                Expr::Field(_) | Expr::TextInput | Expr::Body | Expr::WireField { .. } | Expr::HostSlot { .. }
                | Expr::EachValue { .. } | Expr::HashReadSlot { .. } | Expr::HashLookup { .. }
                | Expr::Parameter { .. } | Expr::RegionValue { .. } | Expr::NativeValue { .. }
                | Expr::Apply { op: PureOp::Concat | PureOp::ArrayAt, .. } => return true,
                _ => return false,
            }
        }
        false
    }

    fn utf8_bytes(arena: &Expressions, value: &Value) -> Option<Vec<u8>> {
        if expr::types(value) != Some(Types::BYTES) || arena.encoding(value) != Some(Encoding::Utf8) {
            return None;
        }
        arena.literal_bytes(value)
    }

    pub(super) fn parameter(&mut self, key: u32) -> usize {
        let next = self.literals.len();
        *self.literals.entry(format!("\0chiburu.edit.{key}")).or_insert(next)
    }

    fn literal(&mut self, arena: &Expressions, value: &Value) -> Option<usize> {
        let bytes = Self::utf8_bytes(arena, value)?;
        // Bound the duplicated payload and per-instance global index space.
        if bytes.len() > 128 || bytes.contains(&0) { return None; }
        let text = String::from_utf8(bytes).ok()?;
        let next = self.literals.len();
        if next >= 64 { return self.literals.get(&text).copied(); }
        Some(*self.literals.entry(text).or_insert(next))
    }

    pub(super) fn report(&self) -> serde_json::Value {
        serde_json::json!({"string_constants":self.literals.len(), "fused_joins":self.elided,"reference_results":self.returns.len(), "reference_inputs":self.returns.iter().map(|id| self.fields(*id).len() as u32).sum::<u32>()})
    }

    #[chiburu_wasm_templates::lower]
    pub(super) fn imports(&self) -> Code {
        let mut code = Code::new();
        for (text, id) in &self.literals {
            // The import field is a single template operand, never parsed as WAT.
            let field = quoted(text);
            code.push_str(&format!(r#"(import "wasm:js/string-constants" {field} (global $js_lit{id} externref))"#));
        }
        code
    }

    // Follow only fresh, single-consumer intermediate Strings. Preserve
    // snapshots and ordered effects as operands evaluated by the caller.
    fn chain(&self, arena: &Expressions, args: &[Value]) -> Vec<Value> {
        let mut values = vec![args[1].clone()];
        let mut left = &args[0];
        while values.len() < 12 {
            let mut source = left;
            let next = loop {
                let Value::Dynamic { id, .. } = source else { break None };
                if self.consumers[id.0 as usize] != 1 || arena.mutable_string_content(source)
                    || (arena.shared_string_retags && arena.may_alias_retagged_string(source))
                    || crate::predicate_values::reads_mutable_text(arena, source)
                {
                    break None;
                }
                match &arena.nodes[id.0 as usize] {
                    Expr::Copy { value } => source = value,
                    Expr::Apply { op: PureOp::Concat, args } => break Some(args),
                    _ => break None,
                }
            };
            let Some(previous) = next else { break };
            values.push(previous[1].clone());
            left = &previous[0];
        }
        values.push(left.clone());
        values.reverse();
        values
    }
}

fn quoted(value: &str) -> String { format!("\"{value}\"") }

impl Emitter<'_> {
    #[chiburu_wasm_templates::lower]
    fn text_operand(&mut self, value: &Value) -> Option<Code> {
        let arena = self.app.plan.expressions.borrow();
        let id = self.js_text.literal(&arena, value)?;
        Some(format!("(global.get $js_lit{id})"))
    }

    #[chiburu_wasm_templates::lower]
    pub(super) fn text_equal(&mut self, left: &Value, right: &Value, a: &Code, b: &Code) -> Code {
        // ASCII text can compare equal across Ruby encoding tags, including
        // request fields tagged ASCII-8BIT. Do not use the UTF-8 join filter.
        if self.js_target && (self.js_strings || !self.input_fields.is_empty()) {
            if let Some(literal) = self.text_operand(right) {
                return format!("(call $js_equal_literal {a} {b} {literal})");
            }
            if let Some(literal) = self.text_operand(left) {
                return format!("(call $js_equal_literal_left {a} {b} {literal})");
            }
        }
        format!("(call $eq {a} {b})")
    }

    fn transient_concat(&self, value: &Value) -> Option<u32> {
        let arena = self.expressions();
        let mut current = value;
        loop {
            let Value::Dynamic { id, .. } = current else { return None };
            if self.js_text.consumers[id.0 as usize] > 1 || arena.mutable_string_content(current)
                || (arena.shared_string_retags && arena.may_alias_retagged_string(current))
                || crate::predicate_values::reads_mutable_text(&arena, current)
            { return None; }
            match &arena.nodes[id.0 as usize] {
                Expr::Copy { value: inner } => current = inner,
                Expr::Apply { op: PureOp::Concat, .. } => return Some(id.0),
                _ => return None,
            }
        }
    }

    // A Rack response commonly reads bytesize for Content-Length and then
    // returns the same body. Project widths before asking for the string,
    // so this use neither rebuilds it nor forces an ID for memoization.
    #[chiburu_wasm_templates::lower]
    pub(super) fn text_width(&mut self, value: &Value) -> R<Option<Code>> {
        if !self.js_target || self.transient_concat(value).is_none() { return Ok(None); }
        let mut pending = vec![value.clone()];
        let mut leaves = Vec::new();
        let mut constant = 0usize;
        // Limit generated code by the number of dynamic terms, not the
        // number of literal fragments. This walk follows only unshared joins.
        let mut repeats = BTreeMap::<u32, u32>::new();
        while let Some(input) = pending.pop() {
            if let Value::Dynamic { id, .. } = &input {
                if let Some(&slot) = self.js_text.inputs.get(&id.0) {
                    *repeats.entry(slot).or_default() += 1;
                    continue;
                }
            }
            if let Some(id) = self.transient_concat(&input) {
                let arena = self.expressions();
                let Expr::Apply { op: PureOp::Concat, args } = &arena.nodes[id as usize] else { unreachable!() };
                pending.push(args[1].clone());
                pending.push(args[0].clone());
            } else if let Some(bytes) = self.expressions().literal_bytes(&input) {
                constant += bytes.len();
            } else {
                if leaves.len() == 64 { return Ok(None); }
                leaves.push(input);
            }
        }
        if constant > 67_108_864 { return Ok(None); }
        let mut width = format!("(i32.const {constant})");
        for (slot, count) in repeats {
            let offset = slot * 8;
            width = format!("(call $js_add_width {width}
                (call $js_field_width (i32.add (global.get $table)(i32.const {offset}))(i32.const {count})))");
        }
        for leaf in leaves {
            let ptr = self.value(&leaf)?;
            width = format!("(call $js_add_width {width} (i32.load offset=4 {ptr}))");
        }
        self.js_strings = true;
        Ok(Some(width))
    }

    // Direct inputs already have a cached character count in host storage.
    // Only a fresh concatenation needs a code point scan.
    #[chiburu_wasm_templates::lower]
    pub(super) fn text_length(&mut self, value: &Value) -> Option<Code> {
        if !self.js_target { return None; }
        if let Value::Dynamic { id, .. } = value {
            if let Some(&slot) = self.js_text.inputs.get(&id.0) {
                self.js_strings = true;
                let offset = slot * 8;
                return Some(format!("(call $js_field_length (i32.add (global.get $table)(i32.const {offset})))"));
            }
        }
        let text = self.text_value(value)?;
        Some(format!("(call $js_count {text})"))
    }

    #[chiburu_wasm_templates::lower]
    pub(crate) fn text_value(&mut self, value: &Value) -> Option<Code> {
        if !self.js_target || expr::types(value) != Some(Types::BYTES) { return None; }
        if let Value::Dynamic { id, .. } = value {
            if let Some(&slot) = self.js_text.inputs.get(&id.0) {
                self.js_strings = true;
                return Some(self.js_text.input(slot));
            }
        }
        let id = self.transient_concat(value)?;
        let params = &self.parameters[id as usize];
        if !params.iter().all(|p| self.active_parameters.contains(p)) { return None; }
        if self.js_text.returns.insert(id) { self.js_text.pending.push(id); }
        self.js_strings = true;
        let mut args = params.iter().map(|p| format!(" (local.get $p{p})")).collect::<Code>();
        for &slot in self.js_text.fields(id) {
            args.push_str(self.js_text.input(slot));
        }
        Some(format!("(call $text{id}{args})"))
    }

    #[chiburu_wasm_templates::lower]
    pub(super) fn text_function(&mut self, id: u32) -> R<Code> {
        let Expr::Apply { op: PureOp::Concat, args } =
            self.expressions().nodes[id as usize].clone() else { unreachable!() };
        let params = &self.parameters[id as usize];
        let mut signature = params.iter().map(|p| format!("(param $p{p} i32)")).collect::<Code>();
        self.js_text.active = self.js_text.fields(id).to_vec();
        for &slot in &self.js_text.active {
            signature.push_str(&format!("(param $str{slot} i32)(param $len{slot} i32)(param $ref{slot} externref)"));
        }
        self.active_parameters = params.iter().copied().collect();
        let result = self.text_concat(&args, true)?;
        self.js_text.active.clear();
        self.active_parameters.clear();
        Ok(format!("(func $text{id} {signature} (result i32 i32 externref) {result})"))
    }

    #[chiburu_wasm_templates::lower]
    pub(super) fn text_concat(&mut self, args: &[Value], transient: bool) -> R<Code> {
        let values = self.js_text.chain(&self.expressions(), args);
        // A run of known immutable operands is a single input to the
        // builder. The result remains a distinct mutable Ruby object.
        let values = {
            let arena = self.expressions();
            let mut inputs = Vec::new();
            let mut bytes: Option<Vec<u8>> = None;
            for value in values {
                if let Some(text) = Text::utf8_bytes(&arena, &value).filter(|b| b.len() <= 128 && std::str::from_utf8(b).is_ok()) {
                    bytes.get_or_insert_with(Vec::new).extend(text);
                    continue;
                }
                if let Some(b) = bytes.take() { inputs.push(Value::Bytes(b.into())); }
                inputs.push(value);
            }
            if let Some(b) = bytes { inputs.push(Value::Bytes(b.into())); }
            inputs
        };
        if let [literal] = values.as_slice() {
            let input = self.value(literal)?;
            return Ok(if transient { format!("(call $js_bytes {input})") }
                else { format!("(call $copy {input})") });
        }
        // Keep byte-only chains in linear memory.
        if !values.iter().any(|v| Text::candidate(&self.expressions(), v)) {
            let mut result = self.value(&values[0])?;
            for value in &values[1..] {
                result = format!("(call $concat {result} {})", self.value(value)?);
            }
            return Ok(if transient { format!("(call $js_bytes {result})") } else { result });
        }
        let mut acc = Code::new();
        for (i, value) in values.iter().enumerate() {
            let operand = if let Some(text) = self.text_value(value) {
                text
            } else {
                let ptr = self.value(value)?;
                if let Some(reference) = self.text_operand(value) {
                    format!("(call $js_seed {ptr} {reference})")
                } else {
                    format!("(call $js_bytes {ptr})")
                }
            };
            acc = if i == 0 { operand }
                else { format!("(call $js_extend {acc} {operand})") };
        }
        self.js_text.elided += values.len() - 2;
        Ok(if transient { acc } else { format!("(call $js_finish {acc})") })
    }
}
