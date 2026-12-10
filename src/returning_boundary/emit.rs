use super::{string_methods, ScalarArg, Step, Text, LIMIT};
use std::{collections::{BTreeMap, BTreeSet}, fmt::Write as _, rc::Rc};

const FAILED: &str = "(return (i32.const 1) (i32.const 0) (i32.const 0))";
const WANTED_INLINE: usize = 8;
const UTF8: &str = "(i32.const 0)";
const RECEIVER_MODE: &str = "(call $returning_mode (local.get $v))";
const ASCII: &str = "(call $returning_ascii (local.get $v))";
const JOIN_ENCODING: &str = "
 (local.set $mode (call $returning_mode (local.get $a)))
 (if (i32.ne (local.get $mode) (call $returning_mode (local.get $b)))
  (then
   (if (i32.eqz (call $returning_ascii (local.get $b)))
    (then
     (if (i32.eqz (call $returning_ascii (local.get $a))) (then (return (i64.const 0))))
     (local.set $mode (call $returning_mode (local.get $b)))))))";

pub(super) fn push_bytes(buffer: &mut Vec<u8>, value: &[u8]) -> Result<(), String> {
    if value.len() > LIMIT || buffer.len() + value.len() + 4 > LIMIT {
        return Err("returning response size".into());
    }
    buffer.extend((value.len() as u32).to_le_bytes());
    buffer.extend_from_slice(value);
    Ok(())
}

pub(super) struct RescueArm {
    pub guard: usize,
    pub class: String,
    pub steps: Vec<Step>,
    pub prefix: Vec<u8>,
    pub parts: Vec<Text>,
}

pub(super) fn lower(
    fields: &BTreeSet<Rc<[u8]>>, steps: &[Step], prefix: &[u8], parts: &[Text], binary: bool,
    release_global_markers: bool, rescue: Option<&RescueArm>, aot_string_methods: &[string_methods::Method],
) -> Result<(String, Vec<u8>), String> {
    if prefix.len() + 4 > LIMIT || fields.len() > 4096 {
        return Err("returning response prefix or field count".into());
    }
    let all_steps = || steps.iter().chain(rescue.iter().flat_map(|arm| arm.steps[arm.guard + 1..].iter()));
    let dynamic = all_steps().any(|step| matches!(step, Step::Send(..)));
    let mut data = vec![0; 8];
    let mut literals = BTreeMap::new();
    let mut intern = |bytes: &[u8]| -> Result<usize, String> {
        if let Some(&address) = literals.get(bytes) {
            return Ok(address);
        }
        if bytes.len() > LIMIT || data.len() + bytes.len() > 16 * LIMIT {
            return Err("returning immutable byte limit".into());
        }
        let address = data.len();
        data.extend_from_slice(bytes);
        literals.insert(Rc::<[u8]>::from(bytes), address);
        Ok(address)
    };
    let mode = |key: &[u8]| if binary && !key.contains(&b'.') { 4 } else { 0 };
    let fields: BTreeMap<_, _> = fields.iter().cloned().enumerate().map(|(i, key)| (key, i)).collect();
    let inline = fields.len() <= WANTED_INLINE;
    let field_locals: String = (0..fields.len()).map(|i| format!("(local $f{i} i64)\n")).collect();
    let mut locals = field_locals.clone();
    let mut capture = String::new();
    let mut body = String::new();
    for (name, &index) in &fields {
        let address = intern(name)?;
        let len = name.len();
        let mode = mode(name);
        if inline {
            writeln!(capture, "(if (i32.eq (local.get $len) (i32.const {len}))
                (then (if (call $equal_bytes (local.get $name) (i32.const {address}) (i32.const {len}))
                  (then (local.set $f{index} (call $returning_pack (local.get $value) (local.get $size) (i32.const {mode})))))))").unwrap();
        } else {
            writeln!(body, "(local.set $f{index} (call $returning_field (i32.const {address}) (i32.const {len}) (i32.const {mode})))").unwrap();
        }
    }
    let upper = if dynamic { intern(b"upcase")? } else { 0 };
    let mut imports = String::new();
    if dynamic {
        imports.push_str(r#"(import "dynamic" "call_encoded" (func $invoke (param i32 i32 i32 i32 i32 i32 i32) (result i32 i32 i32 i32)))"#);
    }
    if all_steps().any(|step| matches!(step, Step::ArrayOpen(_) | Step::ArrayCall { .. })) {
        imports.push_str(r#"(import "dynamic" "array_call" (func $array_call (param i32 i32 i64) (result i64)))"#);
    }
    if all_steps().any(|step| matches!(step, Step::Write(_))) {
        imports.push_str(r#"(import "host" "write" (func $write (param i32 i32) (result i32)))"#);
    }
    let common = rescue.map_or(steps.len(), |arm| arm.guard + 1);
    for id in 0..steps.len().max(rescue.map_or(0, |arm| arm.steps.len())) {
        let value_at = |path: &[Step]| path.get(id).is_some_and(|step| !matches!(step, Step::Write(_)));
        if value_at(steps) || rescue.is_some_and(|arm| value_at(&arm.steps)) {
            writeln!(locals, "(local $s{id} i64)").unwrap();
        }
    }
    for (id, step) in steps[..common].iter().enumerate() {
        emit_step(&mut body, id, id, step, rescue.is_some_and(|arm| id == arm.guard), &fields, &mode, &mut intern)?;
    }
    if let Some(arm) = rescue {
        writeln!(locals, "(local $exception i32)").unwrap();
        body.push_str("(if (i32.eqz (local.get $exception)) (then\n");
        for (id, step) in steps.iter().enumerate().skip(common) {
            emit_step(&mut body, id, id, step, false, &fields, &mode, &mut intern)?;
        }
        emit_response(&mut body, prefix, parts, &fields, &mut intern)?;
        body.push_str(") (else\n");
        for (id, step) in arm.steps.iter().enumerate().skip(common) {
            emit_step(&mut body, id, steps.len() + id, step, false, &fields, &mode, &mut intern)?;
        }
        emit_response(&mut body, &arm.prefix, &arm.parts, &fields, &mut intern)?;
        body.push_str("))");
    } else {
        emit_response(&mut body, prefix, parts, &fields, &mut intern)?;
    }
    let table = (data.len() + 7) & !7;
    let start = table + 32768;
    let pages = start.div_ceil(65536);
    let mut bytes = String::with_capacity(data.len() * 3);
    for byte in data {
        write!(bytes, "\\{byte:02x}").unwrap();
    }
    let arrays = if all_steps().any(|step| matches!(step, Step::ArrayOpen(_) | Step::ArrayNew(_) | Step::ScalarText(_))) {
        include_str!("array.wat")
    } else { "" };
    let scalar = include_str!("../scalar_runtime.wat");
    let string_data = crate::string_replace::INLINE_DATA_WAT;
    let returning = include_str!("runtime.wat").replace("@JOIN_ENCODING@", if binary { JOIN_ENCODING } else { "" });
    let captured = if inline { fields.len() } else { 0 };
    let field_results: String = (0..captured).map(|i| format!("(local.get $f{i})")).collect();
    let request = include_str!("request.wat")
        .replace("@FIELD_TYPES@", &" i64".repeat(captured))
        .replace("@FIELD_LOCALS@", if inline { &field_locals } else { "" })
        .replace("@CAPTURE@", &capture)
        .replace("@FIELD_RESULTS@", &field_results);
    let mut validate = String::from("(call $returning_request (local.get $p) (local.get $n))\n");
    for index in (0..captured).rev() {
        writeln!(validate, "(local.set $f{index})").unwrap();
    }
    validate.push_str("(i32.eqz) (br_if $failed)");
    let field = if inline { "" } else { include_str!("field.wat") };
    let dynamic_wat = if dynamic {
        let fast = if binary { format!("(i32.or (i32.eq {RECEIVER_MODE} (i32.const 4)) {ASCII})") } else { ASCII.to_owned() };
        let selector = "(select (call $returning_mode (local.get $selector)) (local.get $missing_mode) (i64.ne (local.get $selector) (i64.const 0)))";
        let mut send = include_str!("send.wat").to_owned();
        if rescue.is_some() { send.push_str(include_str!("send_guarded.wat")); }
        send.replace("@UPCASE@", &upper.to_string())
            .replace("@RECEIVER_MODE@", if binary { RECEIVER_MODE } else { UTF8 })
            .replace("@FAST_RECEIVER@", &fast)
            .replace("@SELECTOR_MODE@", if binary { selector } else { UTF8 })
            .replace("@RESULT_MODE@", if binary { "(local.get $mode)" } else { UTF8 })
    } else {
        String::new()
    };
    let aot_methods = string_methods::emit(aot_string_methods);
    let wat = format!(r#"(module
 {imports}
 (memory (export "memory") {pages} 1024)
 (global $heap (mut i32) (i32.const {start}))
 (global $table i32 (i32.const {table}))
 (global $used (mut i32) (i32.const 0))
 (data (i32.const 0) "{bytes}")
 {scalar}
 {string_data}
 {returning}
 {arrays}
 {request}
 {field}
 {dynamic_wat}
 {aot_methods}
 (func (export "wit_call") (param $p i32) (param $n i32) (result i32 i32 i32)
  (local $out i32) (local $dest i32) (local $size i32) (local $nbytes i32)
  {locals}
  (block $failed
   (br_if $failed (global.get $used))
   (global.set $used (i32.const 1))
   (br_if $failed (i32.or (i32.gt_u (local.get $n) (i32.const {LIMIT})) (i32.lt_u (local.get $p) (i32.const {start}))))
   (if (i32.eqz (call $returning_slice (local.get $p) (local.get $n))) (then unreachable))
   {validate}
   {body})
  {FAILED})
)
"#);
    let (wat, wasm, _) = crate::function_locals::assemble_application(wat, false, release_global_markers)?;
    Ok((wat, wasm))
}

type Intern<'a> = dyn FnMut(&[u8]) -> Result<usize, String> + 'a;

fn text_value(item: &Text, fields: &BTreeMap<Rc<[u8]>, usize>, intern: &mut Intern) -> Result<String, String> {
    Ok(match item {
        Text::Literal(bytes) => format!("(i64.const {})", ((bytes.len() as u64) << 32) | intern(bytes)? as u64),
        Text::Field(key) => format!("(local.get $f{})", fields[key]),
        Text::Step(id) => format!("(local.get $s{id})"),
    })
}

fn emit_step(
    body: &mut String, id: usize, site: usize, step: &Step, guarded: bool,
    fields: &BTreeMap<Rc<[u8]>, usize>, mode: &impl Fn(&[u8]) -> i32,
    intern: &mut Intern,
) -> Result<(), String> {
    match step {
        Step::ArrayOpen(_) => {
            writeln!(body, "(local.set $s{id} (i64.extend_i32_u (call $array_handle (i32.const 0) (i32.const 0))))
                (br_if $failed (i64.eq (call $array_call (i32.const {site}) (i32.wrap_i64 (local.get $s{id})) (i64.const 0)) (i64.const 2)))").unwrap();
        }
        Step::ArrayNew(values) => {
            let bytes: Vec<_> = values.iter().flat_map(|v| v.to_le_bytes()).collect();
            let data = intern(&bytes)?;
            writeln!(body, "(local.set $s{id} (i64.extend_i32_u (call $array_handle (i32.const {data}) (i32.const {}))))", values.len()).unwrap();
        }
        Step::ByteSize(source) => {
            let text = text_value(source, fields, intern)?;
            writeln!(body, "(br_if $failed (i64.eqz {text}))
                (local.set $s{id} (i64.or (i64.shl (i64.extend_i32_u (call $returning_len {text})) (i64.const 3)) (i64.const 1)))").unwrap();
        }
        Step::ArrayCall { array, arg, .. } => {
            let arg = match arg {
                ScalarArg::Literal(n) => format!("(i64.const {n})"),
                ScalarArg::Step(source) => format!("(local.get $s{source})"),
            };
            writeln!(body, "(br_if $failed (i64.eq (local.tee $s{id} (call $array_call (i32.const {site}) (i32.wrap_i64 (local.get $s{array})) {arg})) (i64.const 2)))").unwrap();
        }
        Step::ArraySize(array, _) => {
            writeln!(body, "(local.set $s{id} (i64.or (i64.shl (i64.extend_i32_u (call $array_length (i32.wrap_i64 (local.get $s{array})))) (i64.const 3)) (i64.const 1)))").unwrap();
        }
        Step::ArrayAt(array, index) => {
            writeln!(body, "(local.set $s{id} (call $array_at (i32.wrap_i64 (local.get $s{array})) (i64.const {index})))").unwrap();
        }
        Step::ScalarText(source) => {
            writeln!(body, "(local.set $s{id} (call $array_scalar_text (local.get $s{source})))").unwrap();
        }
        Step::Concat(a, b) => {
            let trap_on_missing = matches!(a, Text::Field(_));
            let a = text_value(a, fields, intern)?;
            let b = text_value(b, fields, intern)?;
            if trap_on_missing {
                writeln!(body, "(if (i64.eqz {a}) (then unreachable))").unwrap();
            }
            writeln!(body, "(br_if $failed (i64.eqz (local.tee $s{id} (call $returning_concat {a} {b}))))").unwrap();
        }
        Step::Write(item) => {
            if let Text::Literal(bytes) = item {
                let address = intern(bytes)?;
                writeln!(body, "(br_if $failed (call $write (i32.const {address}) (i32.const {})))", bytes.len()).unwrap();
            } else {
                let text = text_value(item, fields, intern)?;
                writeln!(body, "(br_if $failed (i64.eqz {text}))
                  (br_if $failed (call $write (i32.wrap_i64 {text}) (call $returning_len {text})))").unwrap();
            }
        }
        Step::Send(a, b) => {
            let missing_mode = if let Text::Field(name) = b { mode(name) } else { 0 };
            let a = text_value(a, fields, intern)?;
            let b = text_value(b, fields, intern)?;
            if guarded {
                writeln!(body, "(call $returning_guarded_send (i32.const {site}) {a} {b} (i32.const {missing_mode}))
                    (local.set $exception) (local.set $s{id})
                    (br_if $failed (i32.and (i32.ne (local.get $exception) (i32.const 0))
                                           (i32.ne (local.get $exception) (i32.const 3))))").unwrap();
            } else {
                writeln!(body, "(br_if $failed (i64.eq (local.tee $s{id} (call $returning_send (i32.const {site}) {a} {b} (i32.const {missing_mode}))) (i64.const -1)))").unwrap();
            }
        }
    }
    Ok(())
}

fn emit_response(
    body: &mut String, prefix: &[u8], parts: &[Text],
    fields: &BTreeMap<Rc<[u8]>, usize>, intern: &mut Intern,
) -> Result<(), String> {
    let room = LIMIT.checked_sub(prefix.len() + 4).ok_or("returning response prefix")?;
    let mut copy = String::new();
    for (index, item) in parts.iter().enumerate() {
        let (ptr, len) = if let Text::Literal(bytes) = item {
            (format!("(i32.const {})", intern(bytes)?), format!("(i32.const {})", bytes.len()))
        } else {
            let item = text_value(item, fields, intern)?;
            writeln!(body, "(br_if $failed (i64.eqz {item}))").unwrap();
            (format!("(i32.wrap_i64 {item})"), format!("(call $returning_len {item})"))
        };
        let size = if index == 0 { len.clone() } else { format!("(i32.add (local.get $size) {len})") };
        writeln!(body, "(br_if $failed (i32.gt_u (local.tee $size {size}) (i32.const {room})))").unwrap();
        if parts.len() == 1 {
            writeln!(copy, "(memory.copy (local.get $dest) {ptr} (local.get $size))").unwrap();
        } else if index + 1 == parts.len() {
            writeln!(copy, "(memory.copy (local.get $dest) {ptr} {len})").unwrap();
        } else {
            writeln!(copy, "(memory.copy (local.get $dest) {ptr} (local.tee $nbytes {len}))
              (local.set $dest (i32.add (local.get $dest) (local.get $nbytes)))").unwrap();
        }
    }

    let prefix_at = intern(prefix)?;
    let prefix_len = prefix.len();
    let overhead = prefix_len + 4;
    writeln!(body, r#"   (local.set $out (call $alloc (i32.add (local.get $size) (i32.const {overhead}))))
   (memory.copy (local.get $out) (i32.const {prefix_at}) (i32.const {prefix_len}))
   (i32.store offset={prefix_len} (local.get $out) (local.get $size))
   (local.set $dest (i32.add (local.get $out) (i32.const {overhead})))
   {copy}
   (return (i32.const 0) (local.get $out) (i32.add (local.get $size) (i32.const {overhead})))"#).unwrap();
    Ok(())
}
