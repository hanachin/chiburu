//! Reuse the typed request encoder and reply bounds check across Host sites.
use crate::wasm_commands::Code;
use crate::{
    host::{Invocation, Scalar},
    plan::{EachNode, Node},
};
use serde::Serialize;
use std::collections::HashMap;

#[chiburu_wasm_templates::lower]
fn string_size_check() -> crate::wasm_commands::Code { r#"
;; Return the request size after adding one String, or -1 if it cannot fit
;; or does not meet the wire's UTF-8 requirement.
(func $host_size_after_string (param $size i32) (param $s i32) (param $utf8 i32) (result i32)
 (local $n i32)
 (local.set $n (i32.load offset=4 (local.get $s)))
 (if (i32.gt_u (local.get $n)(i32.const 1048572)) (then (return (i32.const -1))))
 (if (local.get $utf8) (then
  (if (i32.eqz (call $host_text_valid (local.get $s)))
   (then (return (i32.const -1))))))
 (local.set $size (i32.add (local.get $size)(i32.add (i32.const 4)(local.get $n))))
 (if (i32.gt_u (local.get $size)(i32.const 1048576)) (then (return (i32.const -1))))
 (local.get $size))
"# }

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Atom {
    Integer(u8),
    Bool,
    Bytes(bool),
    Literal(usize),
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) struct RegexpFrame {
    pub(crate) metadata: bool,
    pub(crate) source_bytes: Option<usize>,
    pub(crate) dynamic_string: Option<(usize, bool)>,
}

#[chiburu_wasm_templates::lower]
impl RegexpFrame {
    pub(crate) fn parameters(self) -> crate::wasm_commands::Code {
        if self.metadata {
            "(param $size i32)(param $a0 i32)(param $a1 i32)"
        } else {
            "(param $size i32)(param $a0 i32)(param $a1 i32)(param $a2 i32)(param $a3 i32)"
        }
    }
}

#[derive(Default, Serialize)]
pub struct Report {
    pub request_sites: usize,
    pub shared_request_sites: usize,
    pub request_functions: usize,
    pub aggregate_request_sites: usize,
    pub literal_string_copies_omitted: usize,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub byte_literals: Vec<String>,
    pub shared_reply_sites: usize,
    pub reply_functions: usize,
}

#[derive(Default)]
pub(crate) struct Frames {
    counts: HashMap<Vec<Atom>, usize>,
    helpers: HashMap<Vec<Atom>, usize>,
    replies: HashMap<(usize, Scalar, Option<RegexpFrame>), usize>,
    expected_replies: HashMap<(usize, RegexpFrame), usize>,
    functions: Code,
    report: Report,
}

#[chiburu_wasm_templates::lower]
impl Frames {
    pub(crate) fn new<'a>(nodes: impl Iterator<Item = &'a Node>) -> Self {
        let mut frames = Self::default();
        let mut register = |call: &Invocation| {
            if !call.chunked_uri && !crate::bulk_substitution::is_call(call) {
                if let Ok(shape) = shape(call) {
                    *frames.counts.entry(shape).or_default() += 1;
                }
            }
        };
        for node in nodes {
            match node {
                Node::Host { call, .. } => register(call),
                Node::ArrayEach { iteration, .. } => {
                    iteration.walk_nodes(&mut |node| {
                        if let EachNode::Host { call, .. } = node {
                            register(call);
                        }
                    });
                }
                _ => {}
            }
        }
        frames
    }

    pub(crate) fn request(
        &mut self,
        call: &Invocation,
        locals: &mut Code,
    ) -> Result<Code, String> {
        self.report.request_sites += 1;
        let shape = shape(call)?;
        // Retain a single call for zero/one operand forms, where a new helper
        // can cost more than the inline writes.
        if shape.len() < 2
            || shape.len() > 63
            || !self.counts.get(&shape).is_some_and(|&count| count > 1)
        {
            locals.push_str("(local $p i32)");
            return encode(&shape);
        }
        self.report.shared_request_sites += 1;
        let args = (0..shape.len())
            .map(|i| format!("(local.get $a{i})"))
            .collect::<Code>();
        let next = self.helpers.len();
        let id = match self.helpers.entry(shape) {
            std::collections::hash_map::Entry::Occupied(entry) => *entry.get(),
            std::collections::hash_map::Entry::Vacant(entry) => {
                let params = (0..entry.key().len())
                    .map(|i| format!("(param $a{i} i32)"))
                    .collect::<Code>();
                let body = encode(entry.key())?;
                writeln!(
                    self.functions,
                    "(func $host_request_{next} (param $size i32){params} (result i32 i32)
                      (local $base i32)(local $p i32){body}(local.get $base)(local.get $size))"
                )
                .unwrap();
                self.report.request_functions += 1;
                *entry.insert(next)
            }
        };
        Ok(format!(
            "(call $host_request_{id} (local.get $size){args})(local.set $size)(local.set $base)"
        ))
    }

    // The JS adapter owns this immutable pool. No request data or Ruby
    // identity enters it. A packed byte-list marker selects a fresh copy.
    pub(crate) fn byte_literal(&mut self, source: &str) -> usize {
        let pool = &mut self.report.byte_literals;
        if let Some(i) = pool.iter().position(|s| s == source) {
            return i;
        }
        pool.push(source.to_owned());
        pool.len() - 1
    }

    pub(crate) fn aggregate_request(&mut self) {
        self.report.request_sites += 1;
        self.report.aggregate_request_sites += 1;
    }

    pub(crate) fn regexp_request(&mut self, frame: RegexpFrame, define: bool) -> Result<Code, String> {
        self.report.request_sites += 1;
        self.report.shared_request_sites += 1;
        if !define {
            return Ok(Code::new());
        }
        self.report.request_functions += 1;
        let source = frame.source_bytes.map_or(Atom::Bytes(false), Atom::Literal);
        let layout = [source, Atom::Integer(8), Atom::Bytes(false), Atom::Integer(8)];
        let mut body = Code::new();
        if let Some((index, utf8)) = frame.dynamic_string {
            write!(
                body,
                "(local.set $size (call $host_size_after_string (local.get $size)
                    (local.get $a{index})(i32.const {})))
                 (if (i32.lt_s (local.get $size)(i32.const 0))
                     (then (return (i32.const 2)(i32.const 0))))",
                i32::from(utf8),
            ).unwrap();
        }
        let count = if frame.metadata { 2 } else { 4 };
        body.push_str(&encode(&layout[..count])?);
        Ok(body)
    }

    pub(crate) fn omit_literal_copies(&mut self, copies: usize) {
        self.report.literal_string_copies_omitted += copies;
    }

    pub(crate) fn checked_reply(
        &mut self, import: usize, result: &Scalar, frame: Option<RegexpFrame>,
    ) -> (usize, bool) {
        let next = self.replies.len();
        self.report.shared_reply_sites += 1;
        match self.replies.entry((import, result.clone(), frame)) {
            std::collections::hash_map::Entry::Occupied(entry) => (*entry.get(), false),
            std::collections::hash_map::Entry::Vacant(entry) => {
                entry.insert(next);
                self.report.reply_functions += 1;
                (next, true)
            }
        }
    }

    pub(crate) fn expected_reply(&mut self, import: usize, frame: RegexpFrame) -> (usize, bool) {
        let next = self.expected_replies.len();
        self.report.shared_reply_sites += 1;
        match self.expected_replies.entry((import, frame)) {
            std::collections::hash_map::Entry::Occupied(entry) => (*entry.get(), false),
            std::collections::hash_map::Entry::Vacant(entry) => {
                self.report.reply_functions += 1;
                (*entry.insert(next), true)
            }
        }
    }

    pub(crate) fn finish(mut self, needs_host: bool, js_strings: bool) -> (Code, Report) {
        if needs_host {
            let bounds = include_str!("host_frames.wat");
            if crate::wasm_compact::request_gc_enabled() {
                self.functions.push_str(bounds.replace(
                    "(i64.shl (i64.extend_i32_u (memory.size))(i64.const 16))",
                    "(i64.extend_i32_u (call $arena_capacity))",
                ));
                // Keep the address bound on the logical frame even when its
                // physical allocation is smaller.
                self.functions.push_str("(func $check_host_extent (param $size i32)
                    (if (i32.gt_u (local.get $size)(i32.sub (i32.const 67108864)(global.get $heap)))
                      (then unreachable)))");
            } else {
                self.functions.push_str(bounds);
            }
            if !js_strings || !crate::wasm_compact::request_gc_enabled() {
                self.functions.push_str("(func $host_text_omitted (param i32)(result i32)(i32.const 0))");
            }
            self.functions.push_str(string_size_check());
        }
        (self.functions, self.report)
    }
}

fn shape(call: &Invocation) -> Result<Vec<Atom>, String> {
    call.args
        .iter()
        .map(|arg| match arg.kind {
            Scalar::Integer { bytes, .. } => Ok(Atom::Integer(bytes)),
            Scalar::Bool => Ok(Atom::Bool),
            Scalar::Bytes { utf8 } => Ok(Atom::Bytes(utf8)),
            _ => Err("Host input must be flattened before lowering".into()),
        })
        .collect()
}

#[chiburu_wasm_templates::lower]
fn encode(shape: &[Atom]) -> Result<Code, String> {
    // Compact only after every argument passed its canonical WIT check.
    // Both inline and shared writers pass the packed size to the import.
    let mut code = Code::new();
    if crate::wasm_compact::request_gc_enabled() && shape.iter().any(|kind| matches!(kind, Atom::Bytes(_) | Atom::Literal(_))) {
        code.push_str("(call $check_host_extent (local.get $size))");
        for (i, kind) in shape.iter().enumerate() {
            if let Atom::Literal(n) = kind {
                write!(code, "(local.set $size (i32.sub (local.get $size)(i32.const {n})))").unwrap();
            } else if let Atom::Bytes(text) = kind {
                let omitted = if *text { "$host_text_omitted" } else { "$host_bytes_omitted" };
                write!(code, "(local.set $size (i32.sub (local.get $size)
                    (call {omitted} (local.get $a{i}))))").unwrap();
            }
        }
    }
    code.push_str("(local.set $base (call $alloc (local.get $size)))(local.set $p (local.get $base))");
    for (i, kind) in shape.iter().enumerate() {
        match kind {
            Atom::Integer(bytes) => {
                let store = match bytes {
                    8 => "i64.store",
                    4 => "i64.store32",
                    1 => "i64.store8",
                    _ => return Err("Host integer width".into()),
                };
                write!(
                    code,
                    "({store} (local.get $p)(i64.load offset=8 (local.get $a{i})))
                     (local.set $p (i32.add (local.get $p)(i32.const {bytes})))"
                )
                .unwrap();
            }
            Atom::Bool => write!(
                code,
                "(i32.store8 (local.get $p)(call $truth (local.get $a{i})))
                 (local.set $p (i32.add (local.get $p)(i32.const 1)))"
            )
            .unwrap(),
            Atom::Literal(_) => write!(
                code, "(i32.store (local.get $p)(i32.or (i32.const 0xc0000000)(local.get $a{i})))
                       (local.set $p (i32.add (local.get $p)(i32.const 4)))"
            ).unwrap(),
            Atom::Bytes(utf8) => {
                let put = if *utf8 { "$put_host_text" } else { "$put_host_bytes" };
                write!(code, "(local.set $p (call {put} (local.get $p)(local.get $a{i})))").unwrap();
            }
        }
    }
    Ok(code)
}
