//! Lower typed Host calls to ordered native Wasm calls with checked wire buffers.
use crate::wasm_commands::Code;
use crate::{
    expr::{Expr, Expressions},
    host::{Invocation, Scalar},
    host_frames::RegexpFrame,
    value::Value,
    wasm::Emitter,
};
use std::collections::HashMap;

// The scalar wire exposes bytes only. Reuse the static payload through pure
// copy and encoding wrappers whose identities cannot be observed.
fn wire_literal<'a>(arena: &'a Expressions, mut value: &'a Value) -> Option<(&'a Value, usize)> {
    // A shared content write can reach a header through a runtime alias.
    if arena.shared_string_writes {
        return None;
    }
    for copies in 0..64 {
        match value {
            Value::Bytes(_) => return Some((value, copies)),
            Value::Dynamic { id, .. } if !arena.frozen_strings.contains(id) => {
                match &arena.nodes[id.0 as usize] {
                    Expr::Copy { value: source } | Expr::Encoded { value: source, .. } => value = source,
                    _ => return None,
                }
            }
            _ => return None,
        }
    }
    None
}

// Only a packaged, pure implementation can promise a constant reply for
// a subset of its inputs. The Query contract checks emptiness before the
// limits and encoding. A replacement provider may observe even empty calls.
#[chiburu_wasm_templates::lower]
fn empty_reply(call: &Invocation) -> Option<Code> {
    if call.expected_wire.is_some() || call.expected_list_length.is_some()
        || call.expected_span.is_some() || call.error_start.is_some()
        || !matches!(call.args.first()?.kind, Scalar::Bytes { utf8: false }) {
        return None;
    }
    match (call.owner.as_str(), call.name.as_str(), call.outputs.as_slice()) {
        ("Host::Query", "parse", [pairs, invalid]) if call.args.len() == 4
            && matches!(pairs.kind, Scalar::List(_)) && matches!(invalid.kind, Scalar::Option(_)) => {
            let event = call.event;
            Some(format!("(global.set $h{event}_0 (call $array_new (i32.const 0)))
                (global.set $h{event}_1 (i32.const 0))"))
        }
        _ => None,
    }
}

struct RegexpRequest {
    frame: RegexpFrame,
    size: usize,
    operands: Vec<Value>,
    literal_copies: usize,
}

// One String may need evaluation or validation at runtime. All other fields
// are already in range, so the shared frame preserves effect and check order.
fn regexp_request(arena: &Expressions, call: &Invocation, packed: bool) -> Option<RegexpRequest> {
    let metadata = match (call.name.as_str(), call.args.len()) {
        ("metadata", 2) => true,
        ("test" | "search", 4) => false,
        _ => return None,
    };
    let mut request = RegexpRequest {
        frame: RegexpFrame { metadata, dynamic_string: None, source_bytes: None },
        size: 0,
        operands: Vec::with_capacity(call.args.len()),
        literal_copies: 0,
    };
    for (index, arg) in call.args.iter().enumerate() {
        match (index, &arg.kind) {
            (0 | 2, Scalar::Bytes { utf8 }) => {
                if let Some((literal @ Value::Bytes(bytes), copies)) = wire_literal(arena, &arg.value) {
                    if *utf8 && std::str::from_utf8(bytes).is_err() {
                        return None;
                    }
                    request.size = request.size.checked_add(bytes.len())?.checked_add(4)?;
                    // Preserve the canonical size and all range checks. Only
                    // immutable, exactly round-trippable list<u8> literals
                    // can use the linked adapter's constant pool.
                    if packed && index == 0 && !utf8 && bytes.len() >= 128
                        && std::str::from_utf8(bytes).is_ok()
                    {
                        request.frame.source_bytes = Some(bytes.len());
                    }
                    request.operands.push(literal.clone());
                    request.literal_copies += copies;
                } else {
                    let check = *utf8 && !arena.known_utf8_bytes(&arg.value);
                    if request.frame.dynamic_string.replace((index, check)).is_some() {
                        return None;
                    }
                    request.operands.push(arg.value.clone());
                }
            }
            (1 | 3, Scalar::Integer { bytes: 8, min, max, .. })
                if (*min..=*max).contains(&arg.value.small().ok()?) =>
            {
                request.size += 8;
                request.operands.push(arg.value.clone());
            }
            _ => return None,
        }
    }
    (request.size <= 1048576).then_some(request)
}

#[chiburu_wasm_templates::lower]
fn checked_regexp_import(import: usize) -> Code {
    format!("(call $hi{import} (local.get $base)(local.get $size))
        (local.set $len)(local.set $out)(local.set $status)
        (if (i32.eqz (call $host_reply_in_bounds
            (local.get $status)(local.get $out)(local.get $len)))
            (then (return (i32.const 3)(i32.const 0))))
        (if (local.get $status) (then
            (return (i32.const 1)(call $string (local.get $out)(local.get $len)))))")
}

#[chiburu_wasm_templates::lower]
fn read_reply(reader: &str, operands: impl crate::wasm_commands::Argument, values: &[&str], invalid: impl crate::wasm_commands::Argument) -> Code {
    let mut code = format!("(call {reader} (local.get $cursor)(local.get $end){operands})
        (i32.eqz)(if (then {invalid}))
        (local.set $cursor)");
    for value in values.iter().rev() {
        write!(code, "(local.set {value})").unwrap();
    }
    code
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::expr::{Encoding, Types};

    #[test]
    fn borrows_only_literal_content_from_pure_string_wrappers() {
        let mut arena = Expressions::default();
        let literal = Value::text("pattern");
        let copy = arena.fresh_copy(literal.clone());
        let encoding = arena.encoded(copy.clone(), Encoding::Binary, Types::BYTES);
        assert_eq!(wire_literal(&arena, &encoding), Some((&literal, 2)));

        let field = arena.fresh(Expr::Field(b"PATTERN".to_vec()), Types::BYTES);
        let captured = arena.fresh_copy(field);
        assert!(wire_literal(&arena, &captured).is_none());

        arena.shared_string_writes = true;
        assert!(wire_literal(&arena, &literal).is_none());
        assert!(wire_literal(&arena, &encoding).is_none());
        arena.shared_string_writes = false;

        let Value::Dynamic { id, .. } = copy else { unreachable!() };
        arena.frozen_strings.insert(id);
        assert!(wire_literal(&arena, &encoding).is_none());
    }
}

#[chiburu_wasm_templates::lower]
impl Emitter<'_> {
    fn regexp_operands(&mut self, request: RegexpRequest) -> Result<Code, String> {
        self.host_frames.omit_literal_copies(request.literal_copies);
        let mut args = format!("(i32.const {})", request.size);
        for (i, operand) in request.operands.into_iter().enumerate() {
            if i == 0 && request.frame.source_bytes.is_some() {
                let Value::Bytes(bytes) = &operand else { unreachable!() };
                let source = std::str::from_utf8(bytes).expect("checked wire literal");
                let slot = self.host_frames.byte_literal(source);
                self.js_strings = true;
                write!(args, "(i32.const {slot})").unwrap();
                continue;
            }
            args.push_str(&self.value(&operand)?);
        }
        Ok(args)
    }

    fn checked_regexp_expected(
        &mut self, call: &Invocation, import: usize,
    ) -> Result<Option<(Code, Code)>, String> {
        let Some(expected) = &call.expected_wire else { return Ok(None); };
        if call.owner != "Host::Regexp" || call.expected_span.is_some() {
            return Ok(None);
        }
        let Some(request) = regexp_request(&self.expressions(), call, self.js_target && crate::wasm_compact::request_gc_enabled()) else { return Ok(None); };
        let (id, define) = self.host_frames.expected_reply(import, request.frame);
        let body = self.host_frames.regexp_request(request.frame, define)?;
        let parameters = request.frame.parameters();
        let request_arguments = self.regexp_operands(request)?;
        let expected = self.value(&Value::Bytes(expected.clone().into()))?;
        let event = call.event;
        let mut functions = format!("(global $h{event}_error (mut i32)(i32.const 0))");
        if define {
            let checked = checked_regexp_import(import);
            write!(functions, "(func $host_expected_reply_{id}
                {parameters} (param $expected i32) (result i32 i32)
                (local $base i32)(local $p i32)
                (local $status i32)(local $out i32)(local $len i32)
                {body}{checked}
                (if (i32.ne (local.get $len)(i32.load offset=4 (local.get $expected)))
                    (then (return (i32.const 3)(i32.const 0))))
                (if (i32.eqz (call $equal_bytes (local.get $out)
                    (i32.add (local.get $expected)(i32.const 8))(local.get $len)))
                    (then (return (i32.const 3)(i32.const 0))))
                (i32.const 0)(i32.const 0))").unwrap();
        }
        let code = format!("(call $host_expected_reply_{id} {request_arguments}{expected})");
        Ok(Some((functions, code)))
    }

    // The typed reply returns status and payload together. Its caller keeps
    // the effect site's own success and error slots.
    fn checked_regexp_reply(
        &mut self, call: &Invocation, import: usize, locals: &mut Code, code: &mut Code,
    ) -> Result<Option<(Code, bool)>, String> {
        if call.owner != "Host::Regexp" || call.args.len() != 4
            || call.expected_wire.is_some() || call.expected_span.is_some()
            || call.expected_list_length == Some(u32::MAX)
        {
            return Ok(None);
        }
        let [output] = call.outputs.as_slice() else { return Ok(None); };
        let search = match call.name.as_str() {
            "search" if matches!(crate::host::unwrapped(&output.kind), Scalar::List(_)) => true,
            "test" if output.kind == Scalar::Bool && call.expected_list_length.is_none() => false,
            _ => return Ok(None),
        };
        let request = regexp_request(&self.expressions(), call, self.js_target && crate::wasm_compact::request_gc_enabled());
        let (id, define) = self.host_frames.checked_reply(
            import, &output.kind, request.as_ref().map(|request| request.frame),
        );
        let (request_parameters, request_locals, request_body, request_arguments) =
            if let Some(request) = request {
                let body = self.host_frames.regexp_request(request.frame, define)?;
                (
                    request.frame.parameters(),
                    "(local $base i32)(local $p i32)",
                    body,
                    self.regexp_operands(request)?,
                )
            } else {
                self.flat_host_request(call, locals, code, true)?;
                (
                    "(param $base i32)(param $size i32)",
                    Code::new(),
                    Code::new(),
                    "(local.get $base)(local.get $size)".to_owned(),
                )
            };
        // A search needs the same input reference for span validation. The
        // fused path passes it as a request operand, so it is evaluated once.
        let fused = !request_locals.is_empty();
        let event = call.event;
        let mut functions = format!("(global $h{event}_0 (mut i32)(i32.const 0))
            (global $h{event}_error (mut i32)(i32.const 0))");
        if define {
            self.needs_arrays |= search;
            let reader = decoder(&output.kind, &[], &mut self.host_decoders, &mut functions)?;
            let (parameters, checks) = if search {
                (
                    if fused { "(param $count i32)" } else { "(param $a2 i32)(param $count i32)" },
                    "(if (local.get $value) (then
                        (if (i32.ne (local.get $count)(i32.const -1)) (then
                            (if (i32.ne (i32.load offset=4 (local.get $value))(local.get $count))
                                (then (return (i32.const 3)(i32.const 0))))))))
                     (if (i32.eqz (call $valid_regexp_spans (local.get $value)
                         (i32.load offset=4 (local.get $a2))))
                        (then (return (i32.const 3)(i32.const 0))))",
                )
            } else {
                (Code::new(), Code::new())
            };
            let checked = checked_regexp_import(import);
            let read = read_reply(&reader, "", &["$value"], "(return (i32.const 3)(i32.const 0))");
            write!(functions, "(func $host_checked_reply_{id}
                {request_parameters}{parameters} (result i32 i32)
                (local $status i32)(local $out i32)(local $len i32)(local $value i32)
                (local $cursor i32)(local $end i32)
                {request_locals}{request_body}{checked}
                (local.set $cursor (local.get $out))
                (local.set $end (i32.add (local.get $out)(local.get $len)))
                {read}
                {checks}
                (if (i32.ne (local.get $cursor)(local.get $end))
                    (then (return (i32.const 3)(i32.const 0))))
                (i32.const 0)(local.get $value))").unwrap();
        }
        let arguments = if search {
            let count = call.expected_list_length.map_or(-1, i64::from);
            let input = if fused { Code::new() } else { "(local.get $a2)" };
            format!("{input}(i32.const {count})")
        } else {
            Code::new()
        };
        write!(code, "(call $host_checked_reply_{id} {request_arguments}{arguments})").unwrap();
        Ok(Some((functions, fused)))
    }

    fn flat_host_request(
        &mut self, call: &Invocation, locals: &mut Code, code: &mut Code, edge_results: bool,
    ) -> Result<(), String> {
        let extra = if edge_results { "(i32.const 0)" } else { Code::new() };
        let range = format!("(return (i32.const 2){extra})");
        let mut maximum_size = Some(0usize);
        for (index, argument) in call.args.iter().enumerate() {
            let literal = {
                let arena = self.expressions();
                wire_literal(&arena, &argument.value).map(|(literal, copies)| (literal.clone(), copies))
            };
            let (value, copies) = literal.as_ref().map_or((&argument.value, 0), |(value, copies)| (value, *copies));
            self.host_frames.omit_literal_copies(copies);
            let value_wat = self.value(value)?;
            write!(locals, "(local $a{index} i32)").unwrap();
            write!(code, "(local.set $a{index} {value_wat})").unwrap();
            let width = match argument.kind {
                Scalar::Integer { bytes, min, max, .. } => {
                    let in_range = self.expressions().integer_interval(&argument.value, 64)
                        .is_some_and(|(lower, upper)| lower >= i128::from(min) && upper <= i128::from(max));
                    if !in_range {
                        write!(code, "(local.set $x (i64.load offset=8 (local.get $a{index})))
                            (if (i32.or (i64.lt_s (local.get $x)(i64.const {min}))
                                         (i64.gt_s (local.get $x)(i64.const {max})))
                                (then {range}))").unwrap();
                    }
                    usize::from(bytes)
                }
                Scalar::Bool => 1,
                Scalar::Bytes { utf8 } => {
                    let width = match literal.as_ref() {
                        Some((Value::Bytes(bytes), _)) if bytes.len() <= 1048572
                            && (!utf8 || std::str::from_utf8(bytes).is_ok()) => Some(bytes.len() + 4),
                        _ => None,
                    };
                    if let Some(width) = width {
                        width
                    } else {
                        let check = utf8 && !self.expressions().known_utf8_bytes(value);
                        let decode = check && self.js_target;
                        let utf8 = i32::from(check && !decode);
                        write!(code, "(local.set $size (call $host_size_after_string
                                (local.get $size)(local.get $a{index})(i32.const {utf8})))
                            (if (i32.lt_s (local.get $size)(i32.const 0))(then {range}))").unwrap();
                        if decode {
                            self.js_strings = true;
                            self.needs_js_decode = true;
                            write!(code, "(if (i32.eqz (local.tee $a{index}
                                (call $prepare_host_text (local.get $a{index}))))(then {range}))").unwrap();
                        }
                        maximum_size = None;
                        continue;
                    }
                }
                _ => return Err("Host input must be flattened before lowering".into()),
            };
            write!(code, "(local.set $size (i32.add (local.get $size)(i32.const {width})))").unwrap();
            maximum_size = maximum_size.and_then(|size| size.checked_add(width));
            if maximum_size.is_none_or(|size| size > 1048576) {
                write!(code, "(if (i32.gt_u (local.get $size)(i32.const 1048576))(then {range}))").unwrap();
            }
        }
        // Evaluate and validate all operands before eliminating the transfer.
        // Allocation identity belongs to this execution, even for a known reply.
        if !edge_results && crate::wasm_compact::request_gc_enabled() {
            if let Some(reply) = empty_reply(call) {
                let literal = wire_literal(&self.expressions(), &call.args[0].value)
                    .map(|(value, _)| matches!(value, Value::Bytes(bytes) if bytes.is_empty()));
                if literal != Some(false) {
                    self.host_contract = true;
                    let enabled = if literal == Some(true) {
                        "(global.get $host_contract)"
                    } else {
                        "(i32.and (global.get $host_contract)(i32.eqz (i32.load offset=4 (local.get $a0))))"
                    };
                    write!(code, "(if (i32.and {enabled}(i32.const 1))(then {reply}(return (i32.const 0))))").unwrap();
                }
            }
        }
        if !crate::timestamp_lower::empty_request(call) {
            code.push_str(&self.host_frames.request(call, locals)?);
        }
        Ok(())
    }

    /// Use the shared status/payload helper and publish each output on the
    /// edge where it is defined. Other callers keep their existing slots.
    pub(crate) fn regexp_transfer(
        &mut self, call: &Invocation, status: &str,
        success: &Code, error: &Code, range: &Code, invalid: &Code,
    ) -> Result<Option<(Code, Code)>, String> {
        if call.owner != "Host::Regexp"
            || call.args.iter().any(|arg| crate::wit_value_lower::aggregate(&arg.kind))
        {
            return Ok(None);
        }
        let key = (call.module.clone(), call.name.clone());
        let next = self.imports.len();
        let import = *self.imports.entry(key).or_insert(next);
        let event = call.event;
        let (definitions, code, success_write) =
            if let Some((definitions, code)) = self.checked_regexp_expected(call, import)? {
                (definitions, code, Code::new())
            } else {
                let mut locals = Code::from("(local $size i32)(local $base i32)(local $x i64)");
                let mut body = Code::new();
                let Some((mut definitions, fused)) = self.checked_regexp_reply(
                    call, import, &mut locals, &mut body,
                )? else { return Ok(None) };
                let code = if fused {
                    body
                } else {
                    let signature = self.active_parameters.iter()
                        .map(|id| format!("(param $p{id} i32)")).collect::<Code>();
                    let args = self.active_parameters.iter()
                        .map(|id| format!("(local.get $p{id})")).collect::<Code>();
                    write!(definitions, "(func $h{event} {signature}(result i32 i32){locals}{body})").unwrap();
                    format!("(call $h{event} {args})")
                };
                (definitions, code, format!("(global.set $h{event}_0 (local.get $host_reply))"))
            };
        self.regexp_inventory.record(call, &self.app.plan.expressions.borrow());
        Ok(Some((definitions, format!("{code}(local.set $host_reply)(local.set {status})
            (if (i32.eqz (local.get {status}))(then {success_write}{success}))
            (if (i32.eq (local.get {status})(i32.const 1))(then
                (global.set $h{event}_error (local.get $host_reply)){error}))
            (if (i32.eq (local.get {status})(i32.const 2))(then {range}))
            {invalid}"))))
    }

    pub(crate) fn host(
        &mut self,
        c: &Invocation,
        parameter: Option<u32>,
    ) -> Result<Code, String> {
        self.regexp_inventory.record(c, &self.app.plan.expressions.borrow());
        if let Some(map) = c.outputs.iter().find_map(|slot| slot.kind.map_list()) {
            self.needs_runtime_hashes = true;
            self.host_contract |= map.flag != 0 && crate::wasm_compact::request_gc_enabled();
        }
        if c.outputs.iter().any(|slot| matches!(slot.kind, Scalar::JsonValue(_) | Scalar::JsonSymbolized))
            || (c.owner == "Host::JSON" && c.name == "generate-value")
        {
            self.needs_json_values = true;
            self.needs_runtime_hashes = true;
            self.needs_arrays = true;
            self.needs_symbolized_json |= c.outputs.iter().any(|slot| slot.kind == Scalar::JsonSymbolized);
        }
        let key = (c.module.clone(), c.name.clone());
        let next = self.imports.len();
        let import = self.imports.entry(key).or_insert(next).to_owned();
        let event = c.event;
        let mut parameters = self.active_parameters.clone();
        parameters.extend(parameter);
        let signature = parameters.iter().map(|id| format!("(param $p{id} i32)")).collect::<Code>();
        if crate::bulk_substitution::is_call(c) {
            let [source, table, factor] = c.args.as_slice() else {
                return Err("bulk Regexp Host argument shape changed".into());
            };
            self.needs_arrays = true;
            let source = self.value(&source.value)?;
            let table = self.value(&table.value)?;
            let factor = factor.value.small()?;
            let runtime = if self.needs_bulk_substitution {
                Code::new()
            } else {
                self.needs_bulk_substitution = true;
                include_str!("bulk_substitution.wat").replace("$bulk_import", &format!("$hi{import}"))
            };
            return Ok(format!("{runtime}
                (global $h{event}_0 (mut i32) (i32.const 0))
                (global $h{event}_error (mut i32) (i32.const 0))
                (func $h{event} {signature} (result i32)
                    (call $bulk_substitution {source} {table} (i32.const {factor}))
                    (global.set $h{event}_error) (global.set $h{event}_0))"));
        }
        if c.chunked_uri {
            let [input, form] = &c.args[..] else {
                return Err("URI Host argument shape changed".into());
            };
            if c.outputs.len() != 2 {
                return Err("URI Host result shape changed".into());
            }
            let input = self.value(&input.value)?;
            let form = self.value(&form.value)?;
            let decoder = if self.needs_uri_decoder {
                Code::new()
            } else {
                self.needs_uri_decoder = true;
                include_str!("uri_decode.wat").replace("$uri_decode_import", &format!("$hi{import}"))
            };
            return Ok(format!("{decoder}
                (global $h{event}_0 (mut i32) (i32.const 0))
                (global $h{event}_1 (mut i32) (i32.const 0))
                (global $h{event}_error (mut i32) (i32.const 0))
                (func $h{event} {signature} (result i32) (local $status i32) (local $value i32)
                    (call $uri_decode {input} (call $truth {form}))
                    (local.set $value) (global.set $h{event}_0) (local.set $status)
                    (if (local.get $status)
                        (then (global.set $h{event}_error (local.get $value)))
                        (else (global.set $h{event}_1 (local.get $value))))
                    (local.get $status))"));
        }
        let mut locals=Code::from("(local $size i32)(local $base i32)(local $status i32)(local $out i32)(local $len i32)(local $q i32)(local $n i32)(local $x i64)");
        let mut code = Code::new();
        let mut writers = Code::new();
        if c.args.iter().any(|arg| crate::wit_value_lower::aggregate(&arg.kind)) {
            self.needs_arrays = true;
            self.host_frames.aggregate_request();
            locals.push_str("(local $written i32)(local $part i32)(local $logical i32)
                             (local $packed i32)(local $remaining i32)");
            let json_tree = c.owner == "Host::JSON" && c.name == "generate-value";
            if json_tree {
                self.needs_js_decode |= self.js_target;
                self.js_strings |= self.js_target;
                code.push_str("(local.set $size (i32.const 4))(local.set $logical (i32.const 4))");
            }
            let mut copy = Code::new();
            for (i, arg) in c.args.iter().enumerate() {
                let proven = matches!(arg.kind, Scalar::Bytes { utf8: true } | Scalar::JsonValue(0..=32))
                    && crate::expr::types(&arg.value) == Some(crate::expr::Types::BYTES)
                    && self.expressions().known_utf8_bytes(&arg.value);
                let encoder = self.wit_encoders.encode(&arg.kind, proven, &mut writers)?;
                locals.push_str(&format!("(local $a{i} i32)"));
                let value = self.value(&arg.value)?;
                code.push_str(&format!(
                    "(local.set $a{i} {value})
                     (call $wit_value_{encoder} (local.get $a{i})(i32.const 0)
                       (i32.sub (i32.const 1048576)(local.get $logical)))
                     (local.set $packed)(local.set $part)
                     (if (i32.lt_s (local.get $part)(i32.const 0))(then (return (i32.const 2))))
                     (local.set $logical (i32.add (local.get $logical)(local.get $part)))
                     (local.set $size (i32.add (local.get $size)(local.get $packed)))"
                ));
                copy.push_str(&format!(
                    "(call $wit_value_{encoder} (local.get $a{i})
                       (i32.add (local.get $base)(local.get $written))(local.get $remaining))
                     (local.set $packed)(local.set $part)
                     (if (i32.lt_s (local.get $part)(i32.const 0))(then (return (i32.const 2))))
                     (local.set $remaining (i32.sub (local.get $remaining)(local.get $part)))
                     (local.set $written (i32.add (local.get $written)(local.get $packed)))"
                ));
            }
            if crate::wasm_compact::request_gc_enabled() {
                code.push_str("(call $check_host_extent (local.get $logical))");
            }
            code.push_str("(local.set $base (call $alloc (local.get $size)))");
            if json_tree {
                code.push_str("(i32.store (local.get $base)(i32.sub (local.get $size)(i32.const 4)))
                    (local.set $written (i32.const 4))");
            }
            code.push_str("(local.set $remaining (i32.sub (local.get $logical)(local.get $written)))");
            code.push_str(&copy);
            code.push_str(
                "(if (i32.or (local.get $remaining)(i32.ne (local.get $written)(local.get $size)))
                   (then (return (i32.const 2))))"
            );
        } else {
            self.flat_host_request(c, &mut locals, &mut code, false)?;
        }
        // Only the general typed decoder accepts instance-local text references.
        let reply_size = if self.js_target && c.expected_wire.is_none() && c.outputs.iter().any(|slot| crate::js_string::contains_text(&slot.kind)) {
            self.js_strings = true;
            "(i32.xor (local.get $size)(i32.const -1))"
        } else {
            "(local.get $size)"
        };
        code.push_str(&format!("(call $hi{import} (local.get $base){reply_size})(local.set $len)(local.set $out)(local.set $status)"));
        code.push_str(
            "(if (i32.eqz (call $host_reply_in_bounds (local.get $status)(local.get $out)(local.get $len)))
                (then (return (i32.const 3))))",
        );
        // String errors use the original unprefixed payload. A record error
        // follows the same checked field decoding as the success arm.
        if c.error_start.is_none() {
            code.push_str(&format!("(if (local.get $status)(then (global.set $h{event}_error (call $string (local.get $out)(local.get $len)))(return (i32.const 1))))"));
        }
        if let Some(width) = crate::timestamp_lower::success_width(c) {
            code.push_str(&format!("(if (i32.ne (local.get $len)(i32.const {width}))(then (return (i32.const 3))))"));
        }
        if let Some(expected) = &c.expected_wire {
            let expected_ptr = self.value(&crate::value::Value::Bytes(expected.clone().into()))?;
            let n = expected.len();
            code.push_str(&format!("(if (i32.ne (local.get $len)(i32.const {n}))(then (return (i32.const 3))))
              (if (i32.eqz (call $equal_bytes (local.get $out)(i32.add {expected_ptr}(i32.const 8))(i32.const {n})))
                (then (return (i32.const 3))))
              (i32.const 0)"));
            return Ok(format!("{writers}(global $h{event}_error (mut i32)(i32.const 0))\n(func $h{event} {signature} (result i32){locals}{code})\n"));
        }
        locals.push_str("(local $cursor i32)(local $end i32)(local $value i32)");
        code.push_str("(local.set $cursor (local.get $out))
                       (local.set $end (i32.add (local.get $out)(local.get $len)))");
        let invalid = &"(return (i32.const 3))";
        let mut globals = if c.error_start.is_some() {
            code.push_str("(if (i32.eqz (local.get $status)) (then");
            Code::new()
        } else {
            format!("(global $h{event}_error (mut i32)(i32.const 0))")
        };
        let mut readers = Code::new();
        for (i, slot) in c.outputs.iter().enumerate() {
            if Some(i) == c.error_start {
                code.push_str(")(else");
            }
            globals.push_str(&format!("(global $h{event}_{i} (mut i32)(i32.const 0))"));
            let value = match slot.kind {
                Scalar::Integer {
                    bytes,
                    signed,
                    min,
                    max,
                } => {
                    let load = match (bytes, signed) {
                        (8, _) => "i64.load",
                        (4, true) => "i64.load32_s",
                        (4, false) => "i64.load32_u",
                        (1, true) => "i64.load8_s",
                        (1, false) => "i64.load8_u",
                        _ => return Err("Host scalar width".into()),
                    };
                    code.push_str(&read_reply("$take", &format!("(i32.const {bytes})"), &["$q"], invalid));
                    code.push_str(&format!("(local.set $x ({load} (local.get $q)))
                        (if (i32.or (i64.lt_s (local.get $x)(i64.const {min}))
                                    (i64.gt_s (local.get $x)(i64.const {max})))(then {invalid}))"));
                    if c.owner == "Host::Stdio" && c.name == "write" {
                        code.push_str("(if (i64.gt_u (local.get $x)(i64.extend_i32_u (i32.load offset=4 (local.get $a0))))(then (return (i32.const 3))))");
                    }
                    "(call $integer (local.get $x))".to_owned()
                }
                Scalar::Bool => {
                    code.push_str(&read_reply("$take", "(i32.const 1)", &["$q"], invalid));
                    code.push_str("(local.set $n (i32.load8_u (local.get $q)))
                        (if (i32.gt_u (local.get $n)(i32.const 1))(then (return (i32.const 3))))");
                    "(call $bool (local.get $n))".into()
                }
                Scalar::Bytes { utf8: true } | Scalar::Utf8Bytes => {
                    let reader = if slot.kind == Scalar::Utf8Bytes { "$read_utf8_bytes" } else { "$read_host_text" };
                    code.push_str(&read_reply(reader, "", &["$value"], invalid));
                    "(local.get $value)".into()
                }
                Scalar::Bytes { utf8: false } => {
                    code.push_str(&read_reply("$read_bytes", "", &["$q", "$n"], invalid));
                    "(call $reencode (call $string (local.get $q)(local.get $n))(i32.const 4))".into()
                }
                Scalar::JsonFixed(_) => return Err("JSON prefix is a Host input".into()),
                Scalar::List(_) | Scalar::Option(_) | Scalar::Record(_) | Scalar::Tuple(_) | Scalar::StringMap(_) | Scalar::JsonValue(_) | Scalar::JsonSymbolized => {
                    self.needs_arrays = true;
                    if c.codec == crate::host::ReplyCodec::OptionalObject {
                        code.push_str(&format!("(if (i32.lt_u (local.get $len)(i32.const 5))(then {invalid}))
                            (local.set $n (i32.load8_u offset=4 (local.get $out)))
                            (if (i32.and (i32.ne (local.get $n)(i32.const 0))(i32.ne (local.get $n)(i32.const 7)))(then {invalid}))"));
                    }
                    let keys = self.projected_keys(slot)?;
                    let reader = decoder(&slot.kind, &keys, &mut self.host_decoders, &mut readers)?;
                    code.push_str(&read_reply(&reader, "", &["$value"], invalid));
                    "(local.get $value)".into()
                }
            };
            code.push_str(&format!("(global.set $h{event}_{i} {value})"));
            if let Some(length) = c.expected_list_length {
                if i != 0
                    || c.outputs.len() != 1
                    || !matches!(crate::host::unwrapped(&slot.kind), Scalar::List(_))
                {
                    return Err("Host length check needs a single list result".into());
                }
                code.push_str(&format!(
                    "(local.set $q (global.get $h{event}_{i}))
                    (if (local.get $q) (then
                        (if (i32.ne (i32.load offset=4 (local.get $q))(i32.const {length}))
                            (then (return (i32.const 3))))))"
                ));
            }
            if let Some(expected) = &c.expected_span {
                if i != 0 || c.outputs.len() != 1 {
                    return Err("Host span check needs a single result".into());
                }
                let expected = self.value(expected)?;
                code.push_str(&format!(
                    "(if (i32.eqz (call $same_single_span
                    (global.get $h{event}_{i}) {expected})) (then (return (i32.const 3))))"
                ));
            }
        }
        if c.owner == "Host::Regexp" && matches!(c.name.as_str(), "search" | "search-bytes") {
            if c.outputs.len() != 1 || c.args.len() != 4 {
                return Err("Regexp search Host shape changed".into());
            }
            code.push_str(&format!(
                "(if (i32.eqz (call $valid_regexp_spans (global.get $h{event}_0)
                   (i32.load offset=4 (local.get $a2))))(then (return (i32.const 3))))"
            ));
        }
        if c.owner == "Host::Regexp" && matches!(c.name.as_str(), "replace" | "replace-bytes") {
            let arity = if c.name == "replace" { 4 } else { 5 };
            if c.outputs.len() != 2 || c.args.len() != arity {
                return Err("Regexp replacement Host shape changed".into());
            }
            code.push_str(&format!(
                "(if (i32.eqz (call $valid_regexp_spans (global.get $h{event}_1)
                   (i32.load offset=4 (local.get $a2))))(then (return (i32.const 3))))"
            ));
        }
        if c.owner == "Host::Regexp" && c.name == "split" {
            if c.outputs.len() != 2 || c.args.len() != 6 {
                return Err("Regexp split Host shape changed".into());
            }
            let mode = c.args[5].value.small()?;
            let tag = match mode {
                0 | 8 => 3 | (mode << 8),
                _ => {
                    code.push_str("(return (i32.const 3))");
                    3
                }
            };
            code.push_str(&format!(
                "(if (i32.eqz (call $split_field_encoding (global.get $h{event}_0)(i32.const {tag})))
                   (then (return (i32.const 3))))
                 (if (i32.eqz (call $valid_regexp_spans (global.get $h{event}_1)
                   (i32.load offset=4 (local.get $a2))))(then (return (i32.const 3))))"
            ));
        }
        if c.error_start.is_some() {
            code.push_str("))");
        }
        code.push_str("(if (i32.ne (local.get $cursor)(local.get $end))(then (return (i32.const 3))))");
        if c.error_start.is_some() {
            code.push_str("(local.get $status)");
        } else {
            code.push_str("(i32.const 0)");
        }
        Ok(format!(
            "{writers}{globals}\n{readers}\n(func $h{event} {signature} (result i32){locals}{code})\n"
        ))
    }
}

// The public WIT record contains every payload. A shared layout transports
// only the active one. Both paths use the same conversion to a Ruby value.
struct EntryCode {
    locals: Code,
    public: Code,
    packed: Code,
    select: Code,
}

#[chiburu_wasm_templates::lower]
fn entry_code(map: &crate::row_map::RowMap, bad: &Code) -> EntryCode {
    use crate::row_map::{Kind, Variant};
    let mut locals = Code::new();
    let mut public = Code::new();
    let mut packed = Code::new();
    let mut select = Code::new();
    let mut fields = Vec::new();
    for (i, payload) in map.payloads.iter().enumerate() {
        let slot = format!("$field{i}");
        write!(locals, "(local {slot} i32)").unwrap();
        let (read, arm) = match payload.kind {
            Kind::S64 => {
                let number = format!("$number{i}");
                write!(locals, "(local {number} i64)").unwrap();
                (read_reply("$take", "(i32.const 8)", &[&slot], bad),
                 format!("(local.set {number} (i64.load (local.get {slot})))
                      (if (i64.gt_u (i64.add (local.get {number})(i64.const 1152921504606846976))
                          (i64.const 2305843009213693951))(then {bad}))
                      (br $cell (call $integer (local.get {number})))"))
            }
            Kind::String => (read_reply("$read_host_text", "", &[&slot], bad),
                             format!("(br $cell (local.get {slot}))")),
            Kind::Bytes => {
                let len = format!("$len{i}");
                write!(locals, "(local {len} i32)").unwrap();
                (read_reply("$read_bytes", "", &[&slot, &len], bad),
                 format!("(br $cell (call $reencode (call $string (local.get {slot})(local.get {len}))(i32.const 4)))"))
            }
            Kind::Bool => {
                let mut read = read_reply("$take", "(i32.const 1)", &[&slot], bad);
                write!(read, "(local.set {slot} (i32.load8_u (local.get {slot})))
                    (if (i32.gt_u (local.get {slot})(i32.const 1))(then {bad}))").unwrap();
                (read, format!("(br $cell (call $bool (local.get {slot})))"))
            }
        };
        public.push_str(&read);
        fields.push((read, arm));
    }
    for (index, variant) in map.variants.iter().enumerate() {
        // The public WIT frame still consumes every physical field. Only
        // admitted tags may construct a Ruby value or read a packed payload.
        if !map.permits(index) { continue; }
        // All smaller tags have branched away. A final false/true pair
        // needs one bounds check and a single comparison.
        if map.variants[index..] == [Variant::Bool(false), Variant::Bool(true)] {
            let last = index + 1;
            write!(select, "(if (i32.le_u (local.get $tag)(i32.const {last}))(then
                      (br $cell (call $bool (i32.eq (local.get $tag)(i32.const {last}))))))").unwrap();
            break;
        }
        let arm = match *variant {
            Variant::Nil => Code::from("(br $cell (i32.const 0))"),
            Variant::Bool(value) => {
                let bit = u32::from(value);
                format!("(br $cell (call $bool (i32.const {bit})))")
            }
            Variant::Field(i) => {
                let (read, arm) = &fields[i];
                if map.tag.is_none() {
                    packed.push_str(read);
                    select.push_str(arm);
                    break;
                }
                write!(packed, "(if (i32.eq (local.get $tag)(i32.const {index}))(then {read}))").unwrap();
                arm.clone()
            }
        };
        if index == 0 {
            write!(select, "(if (i32.eqz (local.get $tag))(then {arm}))").unwrap();
        } else {
            write!(select, "(if (i32.eq (local.get $tag)(i32.const {index}))(then {arm}))").unwrap();
        }
    }
    EntryCode { locals, public, packed, select }
}

/// Read one typed value and return it with the next cursor and success flag.
/// An absent option can be a successful nil result.
#[chiburu_wasm_templates::lower]
fn decoder(
    kind: &Scalar,
    keys: &[u32],
    cache: &mut HashMap<(Scalar, Vec<u32>), u32>,
    functions: &mut Code,
) -> Result<String, String> {
    let layout = match kind {
        Scalar::StringMap(map) => Some(map.as_ref()),
        _ => kind.map_list(),
    };
    let flag = layout.map_or(0, |map| map.flag);
    let packed_rows = flag != 0 && crate::wasm_compact::request_gc_enabled();
    let next = cache.len() as u32;
    match cache.entry((kind.clone(), keys.to_vec())) {
        std::collections::hash_map::Entry::Occupied(entry) => {
            return Ok(format!("$decode_{}", entry.get()));
        }
        std::collections::hash_map::Entry::Vacant(entry) => {
            entry.insert(next);
        }
    }
    let name = format!("$decode_{next}");
    let bad = &"(return (i32.const 0)(local.get $cursor)(i32.const 0))";
    let take_byte = || read_reply("$take", "(i32.const 1)", &["$p"], bad);
    let body = match kind {
        Scalar::Integer {
            bytes,
            signed,
            min,
            max,
        } => {
            let load = match (bytes, signed) {
                (8, _) => "i64.load",
                (4, true) => "i64.load32_s",
                (4, false) => "i64.load32_u",
                (1, true) => "i64.load8_s",
                (1, false) => "i64.load8_u",
                _ => return Err("Host integer width".into()),
            };
            let read = read_reply("$take", &format!("(i32.const {bytes})"), &["$p"], bad);
            format!("(local $p i32)(local $n i64)
                {read}
                (local.set $n ({load} (local.get $p)))
                (if (i32.or (i64.lt_s (local.get $n)(i64.const {min}))(i64.gt_s (local.get $n)(i64.const {max}))) (then {bad}))
                (call $integer (local.get $n))")
        }
        Scalar::Bool => format!(
            "(local $p i32)(local $tag i32)
            {}
            (local.set $tag (i32.load8_u (local.get $p)))
            (if (i32.gt_u (local.get $tag)(i32.const 1))(then {bad}))
            (call $bool (local.get $tag))",
            take_byte()
        ),
        Scalar::Bytes { utf8: true } | Scalar::Utf8Bytes => {
            let reader = if *kind == Scalar::Utf8Bytes { "$read_utf8_bytes" } else { "$read_host_text" };
            writeln!(functions, "(func {name} (param $cursor i32)(param $end i32)(result i32 i32 i32)
                (call {reader} (local.get $cursor)(local.get $end)))").unwrap();
            return Ok(name);
        }
        Scalar::Bytes { utf8: false } => format!(
            "(local $p i32)(local $n i32)
            {} (call $reencode (call $string (local.get $p)(local.get $n))(i32.const 4))",
            read_reply("$read_bytes", "", &["$p", "$n"], bad)
        ),
        Scalar::Option(value) => {
            let read = decoder(value, &[], cache, functions)?;
            format!(
                "(local $p i32)(local $tag i32)
                {}
                (local.set $tag (i32.load8_u (local.get $p)))
                (if (i32.gt_u (local.get $tag)(i32.const 1))(then {bad}))
                (if (local.get $tag) (then
                    (return (call {read} (local.get $cursor)(local.get $end)))))
                (i32.const 0)",
                take_byte()
            )
        }
        Scalar::List(element) => {
            let read = decoder(element, keys, cache, functions)?;
            // A schema belongs only to this list. A custom provider, a raw
            // caller or a single row always uses the public record layout.
            let (locals, setup, argument) = if packed_rows {
                (Code::from("(local $cache i32)"),
                 format!("(if (i32.and (i32.ne (i32.and (global.get $host_contract)(i32.const {flag}))(i32.const 0))
                                         (i32.gt_u (local.get $n)(i32.const 1)))(then
                      (local.set $cache (call $alloc (i32.const 4)))
                      (i32.store (local.get $cache)(i32.const 0))))"),
                 Code::from("(local.get $cache)"))
            } else { (Code::new(), Code::new(), Code::new()) };
            format!(
                "(local $n i32)(local $p i32)(local $i i32)(local $value i32){locals}
                {}
                (if (i32.gt_u (local.get $n)(i32.const 4096))(then {bad}))
                {setup}
                (local.set $p (call $array_new (local.get $n)))
                (block $done (loop $next
                  (br_if $done (i32.eq (local.get $i)(local.get $n)))
                  {}
                  (call $array_put (local.get $p)(local.get $i)(local.get $value))
                  (local.set $i (i32.add (local.get $i)(i32.const 1)))
                  (br $next)))
                (i32.store offset=4 (local.get $p)(local.get $n))
                (local.get $p)",
                read_reply("$word", "", &["$n"], bad),
                read_reply(&read, argument, &["$value"], bad)
            )
        }
        Scalar::Record(fields) => {
            let n = fields.len();
            let mut code = format!(
                "(local $p i32)(local $value i32)
                (local.set $p (call $array_new (i32.const {n})))
                (i32.store (local.get $p)(i32.const 5))
                (i32.store offset=4 (local.get $p)(i32.const {n}))"
            );
            for (index, (_, kind)) in fields.iter().enumerate() {
                let read = decoder(kind, &[], cache, functions)?;
                code.push_str(&read_reply(&read, "", &["$value"], bad));
                code.push_str(&format!(
                    "
                    (call $array_put (local.get $p)(i32.const {index})(local.get $value))"
                ));
            }
            code.push_str("(local.get $p)");
            code
        }
        Scalar::Tuple(fields) => {
            let n = fields.len();
            let mut code = format!("(local $p i32)(local $value i32)
                (local.set $p (call $array_new (i32.const {n})))
                (i32.store offset=4 (local.get $p)(i32.const {n}))");
            for (index, kind) in fields.iter().enumerate() {
                let read = decoder(kind, &[], cache, functions)?;
                code.push_str(&read_reply(&read, "", &["$value"], bad));
                write!(code, "(call $array_put (local.get $p)(i32.const {index})(local.get $value))").unwrap();
            }
            code.push_str("(local.get $p)");
            code
        }
        Scalar::JsonValue(_) | Scalar::JsonSymbolized => {
            let read_tree = if *kind == Scalar::JsonSymbolized { "$read_symbolized_json_value" } else { "$read_json_value" };
            let length = read_reply("$word", "", &["$size"], bad);
            let tree = format!("(call {read_tree} (local.get $cursor)(local.get $tree_end)(i32.const 0))
                (local.set $ok)(local.set $cursor)(local.set $value)
                (if (i32.eqz (local.get $ok))(then {bad}))");
            format!("(local $size i32)(local $value i32)(local $tree_end i32)(local $ok i32)
                {length}
                (if (i32.gt_u (local.get $size)(i32.sub (local.get $end)(local.get $cursor)))(then {bad}))
                (local.set $tree_end (i32.add (local.get $cursor)(local.get $size)))
                {tree}
                (if (i32.ne (local.get $cursor)(local.get $tree_end))(then {bad}))
                (local.get $value)")
        }
        Scalar::JsonFixed(_) => return Err("JSON prefix is a Host input".into()),
        Scalar::StringMap(map) => {
            let name = decoder(&Scalar::Bytes { utf8: true }, &[], cache, functions)?;
            let count = read_reply("$word", "", &["$count"], bad);
            let key = read_reply(&name, "", &["$key"], bad);
            let (tag, load_tag) = if map.tag.is_some() {
                (read_reply("$take", "(i32.const 1)", &["$tag"], bad),
                 Code::from("(local.set $tag (i32.load8_u (local.get $tag)))"))
            } else { (Code::new(), Code::new()) };
            let EntryCode { locals: slots, public, packed, select: dispatch } = entry_code(map, bad);
            // Contract keys precede the storage keys in the decoder cache.
            // Check each new layout once. A packed repeat reuses both the
            // validated tag and the selected offset of the preceding layout.
            let arity = map.columns.len();
            if keys.len() < arity { return Err("missing Host row keys".into()); }
            let (expected, keys) = keys.split_at(arity);
            let check_count = if arity == 0 { Code::new() } else {
                format!("(if (i32.ne (local.get $count)(i32.const {arity}))(then {bad}))")
            };
            let (init, store) = if keys.is_empty() {
                (Code::from("(local.set $hash (call $runtime_hash_new))"),
                 Code::from("(drop (call $runtime_hash_put (local.get $hash)(local.get $key)(local.get $value)(i32.const 1)))"))
            } else {
                let width = keys.len() * 4;
                // Store the selected slot, including a miss, in place of the
                // unobservable key. Only a changed layout needs key comparisons.
                let mut select = Code::from("(block $slot (result i32)");
                if expected.is_empty() {
                    for (i, key) in keys.iter().enumerate() {
                        let offset = i * 4;
                        write!(select, "(if (call $eq (local.get $key)(i32.const {key}))
                            (then (br $slot (i32.const {offset}))))").unwrap();
                    }
                } else {
                    for (i, (key, column)) in expected.iter().zip(&map.columns).enumerate() {
                        let offset = keys.iter().position(|k| k == key).map_or(-1, |j| (j * 4) as i32);
                        let tag = column.tag;
                        let mut valid = format!("(i32.eq (local.get $tag)(i32.const {tag}))");
                        if column.nullable {
                            valid = format!("(i32.or {valid}(i32.eqz (local.get $tag)))");
                        }
                        write!(select, "(if (i32.eq (local.get $index)(i32.const {i}))(then
                            (if (i32.eqz (i32.and {valid}(call $eq (local.get $key)(i32.const {key}))))(then {bad}))
                            (br $slot (i32.const {offset}))))").unwrap();
                    }
                }
                select.push_str("(i32.const -1))");
                let lookup = if packed_rows {
                    format!("(if (i32.eqz (local.get $repeat))(then
                        (local.set $key {select})
                        (if (local.get $cache)(then
                            (i32.store offset=4 (local.get $fields)(local.get $key))))))")
                } else {
                    format!("(local.set $key {select})")
                };
                let store = format!("{lookup}
                    (if (i32.ne (local.get $key)(i32.const -1))(then
                        (i32.store (i32.add (local.get $hash)(local.get $key))(local.get $value))))");
                (format!("(local.set $hash (call $alloc (i32.const {width})))
                    (memory.fill (local.get $hash)(i32.const 0)(i32.const {width}))"), store)
            };
            let inline = format!("{key}{tag}{public}{load_tag}");
            let (locals, schema, column) = if packed_rows {
                // Each run starts with a count and interleaved (name, tag,
                // payload) columns. A repeat has only the active payloads.
                // A fresh Hash retains its own frozen keys. Projected reads
                // cannot observe the key object and need no copy.
                let reuse_key = if keys.is_empty() {
                    Code::from("(local.set $key (call $copy (local.get $key)))")
                } else { Code::new() };
                let save_key = if keys.is_empty() {
                    Code::from("(i32.store offset=4 (local.get $fields)(local.get $key))")
                } else { Code::new() };
                let schema = format!("(if (local.get $cache)(then
                    (if (local.tee $repeat (i32.eq (local.get $count)(i32.const -1)))
                     (then
                      (local.set $fields (i32.load (local.get $cache)))
                      (if (i32.eqz (local.get $fields))(then {bad}))
                      (local.set $count (i32.load (local.get $fields))))
                     (else
                      (if (i32.gt_u (local.get $count)(i32.const 4096))(then {bad}))
                      (local.set $fields (call $alloc (i32.add (i32.const 4)(i32.shl (local.get $count)(i32.const 3)))))
                      (i32.store (local.get $cache)(local.get $fields))
                      (i32.store (local.get $fields)(local.get $count))))))");
                let column = format!("(if (local.get $cache)(then
                    (if (local.get $repeat)
                     (then
                       (local.set $key (i32.load offset=4 (local.get $fields)))
                       {reuse_key}
                       (local.set $tag (i32.load offset=8 (local.get $fields))))
                     (else {key}{tag}{load_tag}
                       {save_key}
                       (i32.store offset=8 (local.get $fields)(local.get $tag))))
                    {packed})
                   (else {inline}))");
                (Code::from("(local $fields i32)(local $repeat i32)"), schema, column)
            } else { (Code::new(), Code::new(), inline) };
            let advance = if packed_rows {
                Code::from("(local.set $fields (i32.add (local.get $fields)(i32.const 8)))")
            } else { Code::new() };
            format!("{locals}(local $count i32)(local $index i32)(local $hash i32)(local $key i32)
                (local $tag i32){slots}(local $value i32)
                {count}{schema}{check_count}
                (if (i32.gt_u (local.get $count)(i32.const 4096))(then {bad}))
                {init}
                (block $done (loop $columns
                  (br_if $done (i32.eq (local.get $index)(local.get $count)))
                  {column}
                  (local.set $value (block $cell (result i32){dispatch}{bad}))
                  {store}{advance}
                  (local.set $index (i32.add (local.get $index)(i32.const 1)))
                  (br $columns)))
                (local.get $hash)")
        }
    };
    let parameter = if packed_rows && matches!(kind, Scalar::StringMap(_)) {
        Code::from("(param $cache i32)")
    } else { Code::new() };
    writeln!(functions, "(func {name} (param $cursor i32)(param $end i32){parameter}(result i32 i32 i32)
        {body}(local.get $cursor)(i32.const 1))").unwrap();
    Ok(name)
}
