//! Share the checked WIT response writer across sites with the same typed inputs.
use crate::wasm_commands::Code;
mod literal_reply;
use crate::{
    expr::{Expr, Expressions},
    wit_values::{HeaderKind, Response, ResponseBody, ResponseHeaders},
    value::Value,
    wasm::Emitter,
};
use num_traits::ToPrimitive;
use serde::Serialize;
use std::collections::HashMap;

const FRAME_LIMIT: usize = 1_048_576;
const FIELD_LIMIT: usize = 4_096;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Body {
    Chunks(usize),
    StagedChunks(usize),
    Array,
}

#[derive(Clone, PartialEq, Eq, Hash)]
struct Shape {
    fixed_headers: Option<Vec<HeaderKind>>,
    joined_hash_values: bool,
    repeated_hash: bool,
    body: Body,
}

impl From<&Response> for Shape {
    fn from(response: &Response) -> Self {
        Self {
            fixed_headers: match &response.headers {
                ResponseHeaders::Fields(fields) => Some(fields.iter().map(|(_, v)| v.kind()).collect()),
                ResponseHeaders::Hash { .. } | ResponseHeaders::RepeatedHash(_) | ResponseHeaders::Snapshot(_) => None,
            },
            repeated_hash: matches!(response.headers, ResponseHeaders::RepeatedHash(_)),
            joined_hash_values: matches!(response.headers, ResponseHeaders::Hash { joins: true, .. }),
            body: match &response.body {
                ResponseBody::Chunks(chunks) if (8..=64).contains(&chunks.len()) => Body::StagedChunks(chunks.len()),
                ResponseBody::Chunks(chunks) => Body::Chunks(chunks.len()),
                ResponseBody::Array(_) => Body::Array,
                ResponseBody::EmptyHash(_) => Body::Chunks(0),
            },
        }
    }
}

#[derive(Default, Serialize)]
pub struct Report {
    pub sites: usize,
    pub shared_sites: usize,
    pub functions: usize,
    pub runtime_body_sites: usize,
    pub runtime_header_sites: usize,
    pub header_snapshots: usize,
    pub repeated_header_sites: usize,
    pub repeated_hash_sites: usize,
    pub joined_header_sites: usize,
    pub joined_hash_header_sites: usize,
    pub checked_concat_sites: usize,
    pub fixed_chunk_sites: usize,
    pub staged_chunk_sites: usize,
    pub staged_chunk_slots: usize,
}

#[derive(Default)]
pub(crate) struct Outputs {
    counts: HashMap<Shape, usize>,
    shared: HashMap<Shape, usize>,
    functions: Code,
    report: Report,
}

#[chiburu_wasm_templates::lower]
impl Outputs {
    pub(crate) fn new<'a>(responses: impl Iterator<Item = &'a Response>) -> Self {
        let mut outputs = Self::default();
        for response in responses {
            *outputs.counts.entry(response.into()).or_default() += 1;
        }
        outputs
    }

    pub(crate) fn finish(mut self, js_strings: bool) -> (Code, Report) {
        if js_strings {
            self.functions.push_str(include_str!("wit_output_text.wat"));
        } else {
            self.functions.push_str("(func $wit_offer_text (param i32 i32)(result i32)(i32.const 0))");
        }
        if self.report.staged_chunk_sites != 0 {
            self.functions.push_str(include_str!("wit_output_staged.wat"));
        }
        if self.report.fixed_chunk_sites != 0 {
            self.functions.push_str(include_str!("wit_output_chunks.wat"));
        }
        if self.report.repeated_header_sites != 0 {
            self.functions.push_str(include_str!("wit_output_repeated.wat"));
        }
        if self.report.repeated_hash_sites != 0 {
            self.functions.push_str(include_str!("wit_output_repeated_hash.wat"));
        }
        if self.report.runtime_body_sites != 0 || self.report.repeated_header_sites != 0 || self.report.joined_header_sites != 0
            || self.report.joined_hash_header_sites != 0
        {
            self.functions.push_str(include_str!("wit_output_array.wat"));
        }
        if self.report.runtime_body_sites != 0 || self.report.joined_header_sites != 0
            || self.report.checked_concat_sites != 0 || self.report.repeated_header_sites != 0 || self.report.joined_hash_header_sites != 0
        {
            self.functions.push_str(include_str!("wit_value_lower.wat"));
        }
        if self.report.runtime_header_sites != 0 {
            self.functions.push_str(include_str!("wit_output_hash.wat"));
        }
        if self.report.joined_hash_header_sites != 0 {
            self.functions.push_str(include_str!("wit_output_hash_join.wat"));
        }
        if self.report.header_snapshots != 0 {
            self.functions.push_str(include_str!("wit_output_header_snapshot.wat"));
        }
        (self.functions, self.report)
    }

    pub(crate) fn scratch_bytes(&self) -> usize {
        self.report.staged_chunk_slots * 8
    }

    pub(crate) fn header_snapshot(&mut self) {
        self.report.header_snapshots += 1;
    }

    fn write(&mut self, shape: Shape, status: &Code, locals: &mut Code, js: bool) -> Code {
        self.report.sites += 1;
        if shape.body == Body::Array {
            self.report.runtime_body_sites += 1;
        }
        if shape.repeats() { self.report.repeated_header_sites += 1; }
        if shape.repeated_hash { self.report.repeated_hash_sites += 1; }
        if shape.fixed_headers.is_none() && !shape.repeated_hash {
            self.report.runtime_header_sites += 1;
        }
        if shape.joined_hash_values {
            self.report.joined_hash_header_sites += 1;
        }
        if shape.fixed_headers.iter().flatten().any(|&kind| matches!(kind, HeaderKind::JoinArray | HeaderKind::StringOrArray)) {
            self.report.joined_header_sites += 1;
        }
        let inputs = shape.inputs();
        // Cap the helper signature even when a source literal contains many chunks.
        let share = self.counts.get(&shape).is_some_and(|&count| count > 1) && inputs.len() <= 64;
        let writer_locals = "(local $out i32)(local $p i32)";
        if !share {
            locals.push_str(writer_locals);
            return shape.writer(status, js);
        }

        self.report.shared_sites += 1;
        let next = self.shared.len();
        let id = *self.shared.entry(shape.clone()).or_insert_with(|| {
            let params = inputs
                .iter()
                .map(|name| format!("(param ${name} i32)"))
                .collect::<Code>();
            writeln!(
                self.functions,
                "(func $wit_output_{next} {params} (result i32 i32 i32) {writer_locals}{})",
                shape.writer(&"(local.get $wire_status)", js)
            )
            .unwrap();
            self.report.functions += 1;
            next
        });
        let arguments = inputs[1..]
            .iter()
            .map(|name| format!("(local.get ${name})"))
            .collect::<Code>();
        format!("(call $wit_output_{id} {status}{arguments})")
    }
}

#[chiburu_wasm_templates::lower]
impl Shape {
    fn repeats(&self) -> bool {
        self.repeated_hash || self.fixed_headers.as_ref().is_some_and(|fields| fields.contains(&HeaderKind::Repeated))
    }

    fn field_count(&self) -> usize {
        self.fixed_headers.as_ref().map_or(0, Vec::len)
    }

    fn inputs(&self) -> Vec<String> {
        let mut names = ["wire_status", "size", "body"].map(str::to_owned).to_vec();
        if self.repeats() { names.push("header_count".into()); }
        let fields = 2 * self.field_count();
        for (index, &kind) in self.fixed_headers.iter().flatten().enumerate() {
            let first = 2 * index;
            names.extend([format!("s{first}"), format!("s{}", first + 1)]);
            if matches!(kind, HeaderKind::JoinArray | HeaderKind::StringOrArray) {
                names.push(format!("l{}", first + 1));
            }
        }
        if self.fixed_headers.is_none() {
            names.push("header_hash".into());
        }
        match self.body {
            Body::Chunks(chunks) => {
                for i in fields..fields + chunks {
                    names.extend([format!("s{i}"), format!("l{i}")]);
                }
            }
            Body::StagedChunks(_) => (),
            Body::Array => names.push("array".into()),
        }
        names
    }

    fn writer(&self, status: &Code, js: bool) -> Code {
        let headers = self.field_count();
        let mut code = Code::new();
        // Only the final writer can transfer ownership. Size, type, and
        // encoding checks have already charged the complete wire payload.
        let single = js && self.body == Body::Chunks(1);
        if single {
            let i = 2 * headers;
            write!(code, "(if (call $wit_offer_text (local.get $s{i})(i32.const 0))(then
                (local.set $size (i32.sub (local.get $size)(local.get $body)))
                (local.set $body (i32.const 0))))").unwrap();
        }
        write!(code, "(local.set $out (call $alloc (local.get $size)))
             (i32.store (local.get $out){status})
             (local.set $p (i32.add (local.get $out)(i32.const 8)))").unwrap();
        if let Some(fields) = &self.fixed_headers {
            let count = if self.repeats() { "(local.get $header_count)".into() } else { format!("(i32.const {headers})") };
            write!(code, "(i32.store offset=4 (local.get $out){count})").unwrap();
            for (index, &kind) in fields.iter().enumerate() {
                let name = 2 * index;
                let i = name + 1;
                if kind == HeaderKind::Repeated {
                    write!(code, "(local.set $p (call $wit_copy_field (local.get $p)(local.get $s{name})(local.get $s{i})))").unwrap();
                    continue;
                }
                write!(code, "(local.set $p (call $put_string (local.get $p)(local.get $s{name})))").unwrap();
                let string = format!("(local.set $p (call $put_string (local.get $p)(local.get $s{i})))");
                if kind == HeaderKind::String {
                    code.push_str(&string);
                } else {
                    let array = format!(
                        "(i32.store (local.get $p)(local.get $l{i}))
                         (local.set $p (call $wit_output_copy_chunks
                           (i32.add (local.get $p)(i32.const 4))(local.get $s{i})(i32.const 1)))"
                    );
                    if kind == HeaderKind::JoinArray {
                        code.push_str(&array);
                    } else {
                        write!(code, "(if (i32.eq (call $class_bit (local.get $s{i}))(i32.const 16))
                            (then {array})(else {string}))").unwrap();
                    }
                }
            }
        } else if self.repeated_hash {
            code.push_str("(i32.store offset=4 (local.get $out)(local.get $header_count))
                (local.set $p (call $wit_copy_field_hash (local.get $p)(local.get $header_hash)))");
        } else {
            let copy = if self.joined_hash_values { "wit_output_copy_joined_headers" } else { "wit_output_copy_headers" };
            write!(code,
                "(i32.store offset=4 (local.get $out)(i32.load offset=4 (local.get $header_hash)))
                 (local.set $p (call ${copy} (local.get $p)(local.get $header_hash)))"
            ).unwrap();
        }
        let parts = js && !matches!(self.body, Body::Chunks(0 | 1));
        if parts {
            // Remember the length slot. Transferred chunks occupy no bytes
            // in the private frame. The remaining byte spans stay contiguous.
            code.push_str("(local.set $body (local.get $p))");
        } else {
            code.push_str("(i32.store (local.get $p)(local.get $body))");
        }
        code.push_str("(local.set $p (i32.add (local.get $p)(i32.const 4)))");
        match self.body {
            Body::Chunks(chunks) => {
                for i in headers * 2..headers * 2 + chunks {
                    if single {
                        write!(code, "(if (local.get $body)(then
                          (memory.copy (local.get $p)(call $string_data (local.get $s{i}))(local.get $body))))").unwrap();
                    } else {
                        write!(code, "(local.set $p (call $wit_output_copy_string (local.get $p)(local.get $s{i})(local.get $l{i})))").unwrap();
                    }
                }
            }
            Body::StagedChunks(count) => {
                write!(code, "(local.set $p (call $wit_output_copy_staged (local.get $p)
                  (i32.add (global.get $reply_parts) (i32.const {}))))", 8 * count).unwrap();
            }
            Body::Array => {
                code.push_str("(local.set $p (call $wit_output_copy_chunks (local.get $p)(local.get $array)(i32.const 0)))")
            }
        }
        if parts {
            code.push_str("(i32.store (local.get $body)(i32.sub (i32.sub (local.get $p)(local.get $body))(i32.const 4)))
                           (local.set $size (i32.sub (local.get $p)(local.get $out)))");
        }
        code.push_str("(i32.const 0)(local.get $out)(local.get $size)");
        code
    }
}

// The wire body only observes bytes once encoding compatibility is proven.
fn body_bytes_source<'a>(arena: &'a Expressions, chunk: &'a Value) -> &'a Value {
    if arena.mutates_strings() { return chunk; }
    if let Value::Dynamic { id, .. } = chunk {
        // Direct literal copies already use the identity and source-frame analysis.
        if matches!(arena.nodes[id.0 as usize], Expr::Copy { value: Value::Bytes(_) }) { return chunk; }
    }
    let mut value = chunk;
    while let Value::Dynamic { id, .. } = value {
        if arena.source_frames.contains(id) { return chunk; }
        match &arena.nodes[id.0 as usize] {
            Expr::Copy { value: source } | Expr::Encoded { value: source, request_input: false, .. } => value = source,
            Expr::Select { test, yes: Value::Bytes(_), no: Value::Bytes(_) }
                if crate::expr::stable_request_test(arena, test) => return value,
            _ => return chunk,
        }
    }
    if matches!(value, Value::Bytes(_)) { value } else { chunk }
}

#[chiburu_wasm_templates::lower]
impl Emitter<'_> {
    pub(crate) fn response(
        &mut self,
        response: &Response,
        locals: &mut Code,
        codec: bool,
    ) -> Result<Code, String> {
        let reject = "(return (i32.const 1)(i32.const 0)(i32.const 0))";
        let reject_encoding = "(return (i32.const 2)(i32.const 0)(i32.const 0))";
        if let Some(reply) = self.literal_reply(response, locals)? { return Ok(reply); }
        let shape = Shape::from(response);
        let header_values = shape.field_count() * 2;
        let single_fields = shape.fixed_headers.iter().flatten().filter(|kind| **kind != HeaderKind::Repeated).count();
        let base = 12 + 8 * single_fields;
        locals.push_str("(local $size i32)(local $body i32)");
        let mut code = Code::new();
        let invalid_name = if codec { &reject_encoding } else { &reject };
        let status = match &response.status {
            Value::Integer(n) => format!("(i32.const {})", n.to_u32().ok_or("status range")?),
            value => {
                locals.push_str("(local $status i64)");
                let expression = if let Some(source) = self.decimal_source(value) {
                    // Saturation sentinels are outside the accepted HTTP status interval.
                    format!("(call $decimal_compare_value {})", self.value(&source)?)
                } else {
                    format!("(i64.load offset=8 {})", self.value(value)?)
                };
                write!(
                    code,
                    "(local.set $status {expression})
                     (if (i32.or (i64.lt_s (local.get $status)(i64.const 100))
                                 (i64.gt_s (local.get $status)(i64.const 599)))
                      (then {reject}))"
                )
                .unwrap();
                "(i32.wrap_i64 (local.get $status))".into()
            }
        };
        if base > FRAME_LIMIT || single_fields > FIELD_LIMIT {
            code.push_str(&reject);
            return Ok(code);
        }
        write!(code, "(local.set $size (i32.const {base}))").unwrap();
        if shape.repeats() {
            self.needs_arrays = true;
            locals.push_str("(local $header_count i32)(local $added_fields i32)(local $added_bytes i32)");
            write!(code, "(local.set $header_count (i32.const {single_fields}))").unwrap();
        }
        let measure_fields = |operation: Code| format!(
            "{operation} (local.set $added_fields)(local.set $added_bytes)
             (if (i32.eq (local.get $added_bytes)(i32.const -2))(then {invalid_name}))
             (if (i32.lt_s (local.get $added_bytes)(i32.const 0))(then {reject}))
             (local.set $size (i32.add (local.get $size)(local.get $added_bytes)))
             (local.set $header_count (i32.add (local.get $header_count)(local.get $added_fields)))"
        );
        let remaining = format!("(i32.sub (i32.const {FRAME_LIMIT})(local.get $size))
                                 (i32.sub (i32.const {FIELD_LIMIT})(local.get $header_count))");
        let chunks = match &response.body {
            ResponseBody::Chunks(chunks) => chunks.as_slice(),
            ResponseBody::Array(_) | ResponseBody::EmptyHash(_) => &[],
        };
        let fields = match &response.headers {
            ResponseHeaders::Fields(fields) => fields.as_slice(),
            ResponseHeaders::RepeatedHash(hash) => {
                locals.push_str("(local $header_hash i32)");
                write!(code, "(local.set $header_hash {})", self.value(hash)?).unwrap();
                code.push_str(&measure_fields(format!("(call $wit_measure_field_hash (local.get $header_hash){remaining})")));
                &[]
            }
            ResponseHeaders::Hash { .. } | ResponseHeaders::Snapshot(_) => {
                locals.push_str("(local $header_hash i32)(local $header_size i32)");
                let value = match &response.headers {
                    ResponseHeaders::Hash { hash, .. } => self.value(hash)?,
                    ResponseHeaders::Snapshot(event) => format!("(global.get $rack_headers{})", event.0),
                    ResponseHeaders::Fields(_) | ResponseHeaders::RepeatedHash(_) => unreachable!(),
                };
                let measure = if shape.joined_hash_values {
                    self.needs_arrays = true;
                    "wit_output_measure_joined_headers"
                } else {
                    "wit_output_measure_headers"
                };
                write!(code,
                    "(local.set $header_hash {value})
                     (if (i32.gt_u (i32.load offset=4 (local.get $header_hash))(i32.const {FIELD_LIMIT}))
                       (then {reject}))
                     (local.set $header_size (call ${measure} (local.get $header_hash)
                       (i32.sub (i32.const {FRAME_LIMIT})(local.get $size))))"
                ).unwrap();
                if codec {
                    write!(code, "(if (i32.eq (local.get $header_size)(i32.const -2))(then {invalid_name}))").unwrap();
                }
                write!(code,
                    "(if (i32.lt_s (local.get $header_size)(i32.const 0))(then {reject}))
                     (local.set $size (i32.add (local.get $size)(local.get $header_size)))"
                ).unwrap();
                &[]
            }
        };
        let check_encoding = crate::string_join::compatible(&self.expressions(), chunks).is_err();
        if check_encoding {
            self.wit_outputs.report.checked_concat_sites += 1;
            locals.push_str("(local $mode i32)");
            code.push_str("(local.set $mode (i32.const -1))");
        }
        let headers = fields.iter().flat_map(|(name, value)| [(name, HeaderKind::String), (value.value(), value.kind())]);
        for (i, (value, kind)) in headers.enumerate() {
            let expression = self.value(value)?;
            if fields[i / 2].1.kind() == HeaderKind::Repeated {
                write!(locals, "(local $s{i} i32)").unwrap();
                write!(code, "(local.set $s{i} {expression})").unwrap();
                if i % 2 == 1 {
                    let name = i - 1;
                    code.push_str(&measure_fields(format!("(call $wit_measure_field (local.get $s{name})(local.get $s{i}){remaining})")));
                }
                continue;
            }
            write!(locals, "(local $s{i} i32)(local $l{i} i32)").unwrap();
            if kind == HeaderKind::StringOrArray {
                self.needs_arrays = true;
                write!(code,
                    "(local.set $s{i} {expression})
                     (local.set $l{i}
                       (if (result i32) (i32.eq (call $class_bit (local.get $s{i}))(i32.const 16))
                         (then (call $wit_output_measure_chunks (local.get $s{i})
                           (i32.sub (i32.const {FRAME_LIMIT})(local.get $size))(i32.const 1)(i32.const 1)))
                         (else (if (result i32) (i32.eq (call $class_bit (local.get $s{i}))(i32.const 8))
                           (then (i32.load offset=4 (local.get $s{i})))(else (i32.const -1))))))
                     (if (i32.gt_u (local.get $l{i})(i32.sub (i32.const {FRAME_LIMIT})(local.get $size)))
                       (then {reject}))"
                ).unwrap();
            } else if kind == HeaderKind::JoinArray {
                self.needs_arrays = true;
                let check = self.expressions().element(value)
                    .is_none_or(|(_, encoding)| encoding.is_none());
                write!(code,
                    "(local.set $s{i} (call $array_dense {expression}))
                     (local.set $l{i} (call $wit_output_measure_chunks (local.get $s{i})
                       (i32.sub (i32.const {FRAME_LIMIT})(local.get $size))
                       (i32.const 1)(i32.const {})))
                     (if (i32.lt_s (local.get $l{i})(i32.const 0))(then {reject}))",
                    i32::from(check),
                ).unwrap();
            } else {
                let require_string = if crate::expr::types(value) != Some(crate::expr::Types::BYTES) {
                    format!("(if (i32.ne (call $class_bit (local.get $s{i}))(i32.const 8))(then {reject}))")
                } else {
                    Code::new()
                };
                write!(code,
                    "(local.set $s{i} {expression})
                     {require_string}
                     (local.set $l{i} (i32.load offset=4 (local.get $s{i})))
                     (if (i32.gt_u (local.get $l{i})(i32.sub (i32.const {FRAME_LIMIT})(local.get $size)))
                       (then {reject}))"
                ).unwrap();
            }
            write!(code, "(local.set $size (i32.add (local.get $size)(local.get $l{i})))").unwrap();
            if i % 2 == 0 && !self.expressions().known_utf8_bytes(value) {
                write!(code,
                    "(if (i32.eqz (call $host_text_valid (local.get $s{i})))
                      (then {invalid_name}))"
                ).unwrap();
            }
        }
        if !chunks.is_empty() {
            let staged = matches!(shape.body, Body::StagedChunks(_));
            self.wit_outputs.report.fixed_chunk_sites += 1;
            if staged {
                self.wit_outputs.report.staged_chunk_sites += 1;
                self.wit_outputs.report.staged_chunk_slots = self.wit_outputs.report.staged_chunk_slots.max(chunks.len());
            }
            code.push_str("(block $response_too_large (local.set $body (local.get $size))");
            for (offset, chunk) in chunks.iter().enumerate() {
                let i = header_values + offset;
                let source = if check_encoding { chunk.clone() } else {
                    body_bytes_source(&self.expressions(), chunk).clone()
                };
                let check_type = crate::expr::types(chunk) != Some(crate::expr::Types::BYTES);
                if !check_type && !check_encoding && chunks.len() == 1 {
                    if let Some(text) = self.text_value(&source) {
                        write!(locals, "(local $s{i} i32)(local $l{i} i32)").unwrap();
                        write!(code, "(call $js_reply {text} (local.get $size))
                            (local.set $l{i})(local.set $s{i})
                            (br_if $response_too_large (i32.lt_s (local.tee $size
                              (call $wit_output_add_length (local.get $size)(local.get $l{i})))(i32.const 0)))").unwrap();
                        continue;
                    }
                }
                let expression = self.value(&source)?;
                let saved = !staged || check_type || check_encoding;
                let value = if saved {
                    write!(locals, "(local $s{i} i32)").unwrap();
                    write!(code, "(local.set $s{i} {expression})").unwrap();
                    format!("(local.get $s{i})")
                } else {
                    expression
                };
                if check_type {
                    write!(code, "(br_if $response_too_large
                      (i32.ne (call $class_bit {value})(i32.const 8)))").unwrap();
                }
                if staged {
                    write!(code, "(br_if $response_too_large (i32.eqz (local.tee $size
                      (call $wit_output_stage_chunk (local.get $size)(i32.const {}){value}))))", 8 * offset).unwrap();
                } else {
                    write!(locals, "(local $l{i} i32)").unwrap();
                    write!(code,
                        "(br_if $response_too_large (i32.lt_s (local.tee $size
                          (call $wit_output_add_length (local.get $size)
                            (local.tee $l{i} (i32.load offset=4 {value}))))(i32.const 0)))"
                    ).unwrap();
                }
                if check_encoding {
                    write!(code,
                        "(br_if $response_too_large
                          (i32.eq (local.tee $mode (call $wit_output_mode (local.get $mode)(local.get $s{i})))
                                  (i32.const -2)))"
                    ).unwrap();
                }
            }
            code.push_str("(local.set $body (i32.sub (local.get $size)(local.get $body)))");
        }
        if let ResponseBody::Array(array) = &response.body {
            self.needs_arrays = true;
            locals.push_str("(local $array i32)");
            let check = self.expressions().element(array)
                .is_none_or(|(_, encoding)| encoding.is_none());
            let value = self.value(array)?;
            write!(
                code,
                "(local.set $array {value})
                 (local.set $body (call $wit_output_measure_chunks (local.get $array)
                     (i32.sub (i32.const {FRAME_LIMIT})(local.get $size))(i32.const 0)(i32.const {})))
                 (if (i32.eq (local.get $body)(i32.const -1))(then {reject}))
                 (local.set $size (i32.add (local.get $size)(local.get $body)))",
                i32::from(check),
            )
            .unwrap();
        }
        if let ResponseBody::EmptyHash(hash) = &response.body {
            let hash = self.value(hash)?;
            write!(code, "(if (i32.load offset=4 {hash})(then {reject}))").unwrap();
        }
        code.push_str(&self.wit_outputs.write(shape, &status, locals, self.js_target));
        if !chunks.is_empty() {
            code.push_str("(return)) (i32.const 1)(i32.const 0)(i32.const 0)");
        }
        Ok(code)
    }
}

#[cfg(test)]
mod tests {
    use crate::{
        application::Application,
        expr::{Expr, Types},
        plan::{Node, Plan},
        value::Value,
        wit_values::{Response, ResponseBody, ResponseHeaders},
    };

    #[test]
    fn runtime_header_hash_uses_the_repeated_field_writer() {
        let mut plan = Plan::default();
        let root = plan.push(Node::Response);
        plan.root = Some(root);
        let mut arena = plan.expressions.borrow_mut();
        let mut array = |items| arena.fresh(Expr::ArrayLiteral { items }, Types::ARRAY);
        let cookies = array(vec![Value::text("a=1"), Value::text("b=2")]);
        let first = array(vec![Value::text("set-cookie"), cookies]);
        let empty = array(vec![]);
        let second = array(vec![Value::text("x-empty"), empty]);
        let third = array(vec![Value::text("x-single"), Value::text("ok")]);
        let pairs = array(vec![first, second, third]);
        let hash = arena.fresh(Expr::HashFromPairs { pairs }, Types::HASH);
        drop(arena);
        let response = Response { status: Value::int(200), headers: ResponseHeaders::RepeatedHash(hash),
            body: ResponseBody::Chunks(vec![Value::text("body")]) };
        let app = Application { source_records: 0, nested_shared_arrays: false, plan, regexp_definitions: None,
            responses: [(root.0 as usize, Some(response))].into() };
        let compiled = crate::wasm::emit(&app).unwrap();
        assert_eq!(compiled.wit_outputs.repeated_hash_sites, 1);
        wasmparser::Validator::new().validate_all(&compiled.wasm).unwrap();
        if let Some(path) = std::env::var_os("CHIBURU_TEST_HEADER_HASH_WASM") {
            std::fs::write(path, compiled.wasm).unwrap();
        }
    }
}
