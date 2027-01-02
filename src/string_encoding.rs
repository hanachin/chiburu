//! Encoding observations resolve through the initialized class world.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PureOp, Types},
    machine::{Call, Machine, Step},
    value::Value,
};

const ENCODINGS: [(Encoding, &str, &str); 3] = [
    (Encoding::Utf8, "UTF_8", "UTF-8"),
    (Encoding::Binary, "BINARY", "ASCII-8BIT"),
    (Encoding::Ascii, "US_ASCII", "US-ASCII"),
];

pub(crate) fn encoding_name(bytes: &[u8]) -> bool {
    ENCODINGS.iter().any(|(_, _, name)| bytes.eq_ignore_ascii_case(name.as_bytes()))
}

pub(crate) fn saved_name(m: &Machine, value: &Value) -> Option<u64> {
    let Value::Saved(id) = value else { return None; };
    let string = m.world.objects.get(id)?;
    if string["kind"] != "String" || !string["singleton_class"].is_null()
        || string.get("class").is_some_and(|class| class != "String")
        || m.resolve(value) != *value || m.state.forbidden_saved_reads.contains(value)
        || m.state.world_ivars.contains_key(value)
    {
        return None;
    }
    let bytes = crate::value::unhex(string["bytes"].as_str()?).ok()?;
    encoding_name(&bytes).then_some(*id)
}

fn target_mode(m: &Machine, target: &Value) -> Option<Encoding> {
    let constants = m.world.classes.get("Encoding")?.get("constants")?;
    ENCODINGS.iter().find_map(|(mode, constant, _)| {
        (m.world.decode(&constants[constant]).ok().as_ref() == Some(target)).then_some(*mode)
    })
}

// A byte view can replace a temporary change to a shared String if its
// only use is a slice and the original tag is restored even on exceptions.
// Keep the slice, the conversion of its result, and the ensure in the
// ordinary instruction stream. In particular an out-of-range slice can
// still return nil, and a frozen receiver must still raise at the first call.
pub(crate) fn scoped_slice(
    m: &mut Machine, receiver: &Value, target: &Value, implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES) || m.world.request_dispatch_changed
        || m.world.request_constants_changed || m.expressions.borrow().shared_string_retags
    { return Ok(None); }
    let known = m.expressions.borrow().encoding(receiver);
    let original = known.or_else(|| [Encoding::Utf8, Encoding::Ascii].into_iter().find(|&mode| {
        let test = is_encoding(m, receiver, mode);
        crate::branch_facts::known(m, &test) == Some(true)
    }));
    let Some(original) = original else { return Ok(None) };
    if original == Encoding::Binary { return Ok(None); }
    let literal = m.expressions.borrow().literal_bytes(target);
    if target_mode(m, target) != Some(Encoding::Binary)
        && !literal.is_some_and(|s| s.eq_ignore_ascii_case(b"ASCII-8BIT") || s.eq_ignore_ascii_case(b"BINARY"))
    { return Ok(None); }
    let Some((resume, getter)) = slice_interval(m, receiver, original, destination) else { return Ok(None) };
    if let Some(class) = getter {
        if m.world.lookup(&class, "string", false, true, false, None)?.is_some() { return Ok(None); }
    }
    for (class, name, internal) in [
        ("String", "force_encoding", implicit), ("String", "__core_string_mutable", true),
        ("String", "__core_string_force_encoding", true), ("String", "downcase", false),
        ("String", "[]", false),
    ] {
        verify(m, class, name, internal)?;
    }
    crate::string_mutability::check_frozen(m, receiver)?;
    let view = m.expressions.borrow_mut().encoded(receiver.clone(), Encoding::Binary, Types::BYTES);
    m.reload()?;
    let frame = m.stack.last_mut().unwrap();
    frame.registers[destination] = view;
    frame.pc = resume;
    Ok(Some(Step::Continue))
}

fn slice_interval(m: &Machine, receiver: &Value, original: Encoding, destination: usize)
    -> Option<(usize, Option<String>)>
{
    use crate::opcode::Opcode::*;
    let frame = m.stack.last()?;
    let record = &frame.record;
    let code = &record.instructions;
    let local = |n: i64| (n >= 0 && (n as usize) < record.nlocals).then_some(n as usize);
    let op = |i: usize, kind| code.get(i).filter(|row| row.op == kind).map(|row| row.args.as_ref());
    let method = |id: i64| record.symbols.get(id as usize).map(|s| s.as_str());
    let one_arg = |pc, reg, name| matches!(op(pc, Send), Some([r, id, 1]) if *r == reg && method(*id) == Some(name));
    let top = destination as i64;
    if destination < record.nlocals || !one_arg(frame.pc, top, "force_encoding") { return None; }

    // Prove both reads refer to the same object. A direct local and the
    // native scanner getter are side-effect free. A Ruby getter is not.
    let read = |pc: usize, dest: i64| {
        let [out, src] = op(pc, Move)? else { return None };
        if *out != dest { return None; }
        let value = m.resolve(frame.registers.get(local(*src)?)?);
        if value == *receiver { return Some((pc + 1, *src, None)); }
        let [out, id] = op(pc + 1, SendZero)? else { return None };
        let object = m.state.object(&value).ok()?;
        if *out != dest || method(*id) != Some("string") || object.kind != "StringScanner"
            || m.resolve(object.data.get(1)?) != *receiver { return None; }
        Some((pc + 2, *src, Some(m.world.owner(&value, &m.state).ok()?)))
    };
    let (resume, origin, getter) = read(frame.pc + 1, top)?;
    let [arg, index] = op(resume, Move)? else { return None };
    if *arg != top + 1 || !one_arg(resume + 1, top, "[]") { return None; }
    let range = m.state.object(frame.registers.get(local(*index)?)?).ok()?;
    if range.class != "Range" || range.kind != "Range"
        || !matches!(range.data.as_slice(), [a, b, Value::Bool(_)] if [a, b].iter().all(|v|
            **v == Value::Nil || expr::types(v) == Some(Types::INT))) { return None; }

    // The sole remaining send before the handler retags the fresh slice.
    let [arg, saved] = op(resume + 2, Move)? else { return None };
    if *arg != top + 1 || !one_arg(resume + 3, top, "force_encoding")
        || target_mode(m, frame.registers.get(local(*saved)?)?) != Some(original) { return None; }
    let [out, input] = op(resume + 4, Move)? else { return None };
    if *out == origin || out == saved || *input != top { return None; }
    let jump = resume + 5;
    op(jump, Jump)?;
    let handler = frame.flow.targets.get(jump).copied()??;
    let [pending] = op(handler, Exception)? else { return None };
    let pc = code.get(frame.pc)?.pc;
    if local(*pending).is_some() || !record.catch_handlers.iter().any(|h|
        h.kind == 1 && h.begin <= pc && h.end == code[handler].pc && h.target == h.end)
        || record.catch_handlers.iter().any(|h|
            h.begin < code[handler].pc && h.end > pc && h.target < code[handler].pc)
    { return None; }
    let [dest, _] = op(handler + 1, Move)? else { return None };
    let (reload, var, get) = read(handler + 1, *dest)?;
    if *dest <= *pending || var != origin || get != getter
        || op(reload, Move)? != [dest + 1, *saved] || !one_arg(reload + 1, *dest, "force_encoding")
        || op(reload + 2, RaiseIf)? != [*pending] { return None; }
    Some((resume, getter))
}

pub(crate) fn named_retag(
    m: &mut Machine,
    receiver: &Value,
    target: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Call>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES) || target_mode(m, target).is_some() {
        return Ok(None);
    }
    let entry = "String#force_encoding";
    let Some(rid) = m.world.snapshot["core_methods"][entry].as_u64() else {
        return Ok(None);
    };
    verify(m, "String", "force_encoding", implicit)?;
    crate::string_mutability::check_frozen(m, receiver)?;
    Ok(Some(Call {
        rid,
        receiver: receiver.clone(),
        args: vec![target.clone()],
        closure: Value::Nil,
        block: Value::Nil,
        entry: Some(entry.into()),
        keywords: vec![],
        destination,
    }))
}

pub(crate) fn known_frozen(
    arena: &expr::Expressions, value: &Value, state: &crate::state::State,
) -> bool {
    crate::return_region::frozen_result(arena, value, state)
        || matches!(value, Value::Dynamic { id, .. }
            if match &arena.nodes[id.0 as usize] {
                Expr::NativeErrorField { frozen, .. } | Expr::Snapshot { frozen, .. } => *frozen,
                Expr::Apply { op: PureOp::ToString, args } => expr::types(&args[0])
                    .is_some_and(|types| types.subset(Types::NIL.union(Types::BOOL))),
                _ => false,
            })
}

pub(crate) fn convert(
    m: &mut Machine,
    receiver: &Value,
    target: &Value,
    name: &str,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    let mode = target_mode(m, target).or_else(|| {
        // A literal encoding name selects the same conversion as the
        // corresponding Encoding object. Leave force_encoding's coercion
        // and user-defined name resolution to its Ruby implementation.
        if name == "force_encoding" { return None; }
        let bytes = m.expressions.borrow().literal_bytes(target)?;
        ENCODINGS.iter().find_map(|(mode, _, label)|
            bytes.eq_ignore_ascii_case(label.as_bytes()).then_some(*mode))
    });
    let Some(target) = mode else { return Ok(None) };
    saved(m, target)?;
    verify(m, "String", name, implicit)?;
    let mutating = name != "encode";
    if mutating {
        crate::string_mutability::check_frozen(m, receiver)?;
    }
    if name == "force_encoding" {
        verify(m, "Encoding", "name", true)?;
        verify(m, "String", "downcase", true)?;
        let (value, action) = crate::string_mutability::change(m, receiver, target)?;
        return crate::string_replace::finish(m, value, action, destination);
    }
    verify(m, "String", "__core_string_encode", true)?;
    let ascii = crate::branch_facts::ascii_content(m, receiver);
    if !ascii {
        let source = match resolve_mode(m, receiver) {
            Ok(mode) => mode,
            Err(step) => return Ok(Some(step)),
        };
        match (source, target) {
            (source, target) if source == target => {
                if mutating {
                    return crate::arrays::returning(m, receiver.clone(), destination);
                }
            }
            (Encoding::Binary | Encoding::Ascii, Encoding::Utf8) => {
                if let Some(step) = check_ascii_transcode(m, receiver, source)? {
                    return Ok(Some(step));
                }
            }
            _ => return Err("encode needs checked transcoding".into()),
        }
    }
    if mutating {
        let (value, action) = crate::string_mutability::change(m, receiver, target)?;
        crate::string_replace::finish(m, value, action, destination)
    } else {
        let mut arena = m.expressions.borrow_mut();
        let copy = arena.fresh_copy(receiver.clone());
        let value = arena.encoded(copy, target, Types::BYTES);
        drop(arena);
        crate::arrays::returning(m, value, destination)
    }
}

fn check_ascii_transcode(
    m: &mut Machine,
    receiver: &Value,
    source: Encoding,
) -> Result<Option<Step>, Failure> {
    let (class, suffix) = if source == Encoding::Binary {
        ("Encoding::UndefinedConversionError", " from ASCII-8BIT to UTF-8")
    } else {
        ("Encoding::InvalidByteSequenceError", " on US-ASCII")
    };
    let known_bad = m
        .expressions
        .borrow()
        .literal_bytes(receiver)
        .and_then(|bytes| bytes.into_iter().find(|byte| !byte.is_ascii()));
    if known_bad.is_none() {
        let test = m.expressions.borrow_mut().apply(
            PureOp::AsciiOnly,
            vec![receiver.clone()],
            Types::BOOL,
        );
        match crate::branch_facts::known(m, &test) {
            Some(true) => return Ok(None),
            Some(false) => {}
            None => return Ok(Some(Step::Refine { value: test, nil_test: false })),
        }
    }
    let mut arena = m.expressions.borrow_mut();
    let message = if let Some(byte) = known_bad {
        arena.encoded(
            Value::text(&format!("\"\\x{byte:02X}\"{suffix}")),
            Encoding::Binary,
            Types::BYTES,
        )
    } else {
        let octet = arena.apply(PureOp::NonAsciiOctet, vec![receiver.clone()], Types::BYTES);
        arena.apply(
            PureOp::Concat,
            vec![octet, Value::text(suffix)],
            Types::BYTES,
        )
    };
    Err(Failure::Ruby(error_with_message(class, message)))
}

fn error_with_message(class: &str, message: Value) -> Value {
    Value::Error {
        class: class.into(),
        message: Box::new(message),
        identity: Box::new(Value::Nil),
        backtrace: Box::new(Value::Nil),
        cause: Box::new(Value::Nil),
        cause_explicit: false,
    }
}

pub(crate) fn incompatible(left: Encoding, right: Encoding) -> Value {
    let label = |mode| match mode {
        Encoding::Binary => "BINARY (ASCII-8BIT)",
        Encoding::Utf8 => "UTF-8",
        Encoding::Ascii => "US-ASCII",
    };
    error_with_message(
        "Encoding::CompatibilityError",
        Value::text(&format!(
            "incompatible character encodings: {} and {}",
            label(left),
            label(right),
        )),
    )
}

pub(crate) fn is_encoding(m: &Machine, value: &Value, encoding: Encoding) -> Value {
    let mut arena = m.expressions.borrow_mut();
    if let Some(known) = arena.encoding(value).or_else(|| crate::heap_strings::transferred_tag(m, &arena, value)) {
        return Value::Bool(known == encoding);
    }
    arena.intern(
        Expr::EncodingIs {
            value: value.clone(),
            encoding,
        },
        Types::BOOL,
    )
}

/// A retag writes only the String header. The existing mutation invalidation
/// drops these observations when an alias can change the header again.
pub(crate) fn assume_retag(m: &mut Machine, value: &Value, target: Encoding) {
    for (mode, _, _) in ENCODINGS {
        let test = is_encoding(m, value, mode);
        if matches!(test, Value::Dynamic { .. }) {
            m.state.assume(test, mode == target);
        }
    }
}

pub(crate) fn resolve_mode(m: &Machine, value: &Value) -> Result<Encoding, Step> {
    let mut choices = crate::heap_strings::modes(m, value).iter().peekable();
    while let Some(mode) = choices.next() {
        if choices.peek().is_none() {
            return Ok(mode);
        }
        let test = is_encoding(m, value, mode);
        match crate::branch_facts::known(m, &test) {
            Some(true) => return Ok(mode),
            Some(false) => {}
            None => return Err(Step::Refine { value: test, nil_test: false }),
        }
    }
    unreachable!("an exact String has an admitted encoding")
}

pub(crate) fn observe_runtime(
    m: &mut Machine,
    receiver: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES)
        || m.expressions.borrow().encoding(receiver).is_some()
    {
        return Ok(None);
    }
    verify(m, "String", "encoding", implicit)?;
    match resolve_mode(m, receiver) {
        Ok(mode) => crate::arrays::returning(m, saved(m, mode)?, destination),
        Err(step) => Ok(Some(step)),
    }
}

pub(crate) fn saved(m: &Machine, mode: Encoding) -> Result<Value, Failure> {
    let (_, constant, name) = ENCODINGS
        .iter()
        .find(|(encoding, ..)| *encoding == mode)
        .unwrap();
    let encoding = m
        .world
        .classes
        .get("Encoding")
        .ok_or("Encoding class missing")?;
    let class = m
        .world
        .decode(&m.world.classes["Object"]["constants"]["Encoding"])?;
    if class != Value::Class("Encoding".into()) {
        return Err("Encoding constant rebound".into());
    }
    let value = m.world.decode(&encoding["constants"][constant])?;
    let Value::Saved(id) = value else {
        return Err("Encoding constant has changed kind".into());
    };
    let object = m.world.objects.get(&id).ok_or("saved Encoding missing")?;
    let Value::Saved(name_id) = m.world.decode(&object["ivars"]["@name"])? else {
        return Err("Encoding name is not a saved String".into());
    };
    let text = m
        .world
        .objects
        .get(&name_id)
        .ok_or("Encoding name missing")?;
    if object["class"] != "Encoding"
        || object["kind"] != "Instance"
        || !object["singleton_class"].is_null()
        || text["kind"] != "String"
        || m.state.world_ivars.contains_key(&value)
        || crate::value::unhex(text["bytes"].as_str().ok_or("Encoding name bytes")?)?
            != name.as_bytes()
    {
        return Err("saved Encoding layout changed".into());
    }
    let resolved = m.resolve(&Value::Saved(name_id));
    if resolved != Value::Saved(name_id)
        && m.expressions.borrow().literal_bytes(&resolved).as_deref() != Some(name.as_bytes())
    {
        return Err("saved Encoding name was modified".into());
    }
    Ok(value)
}

pub fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> Result<Option<Value>, Failure> {
    if name == "name" && args.is_empty() {
        if let Value::Saved(id) = receiver {
            if m.world.objects[id]["class"] == "Encoding" {
                verify(m, "Encoding", name, implicit)?;
                let text = match m
                    .state
                    .world_ivars
                    .get(receiver)
                    .and_then(|fields| fields.get("@name"))
                {
                    Some(text) => text.clone(),
                    None => m.world.decode(&m.world.objects[id]["ivars"]["@name"])?,
                };
                return Ok(Some(m.materialize(&text)?));
            }
        }
    }
    if crate::expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    match (name, args) {
        ("encode!", []) => {
            verify(m, "String", name, implicit)?;
            crate::string_mutability::check_frozen(m, receiver)?;
            Ok(Some(receiver.clone()))
        }
        ("encoding", []) => {
            verify(m, "String", name, implicit)?;
            let mode = m
                .expressions
                .borrow()
                .encoding(receiver)
                .ok_or("String encoding is not a singleton")?;
            Ok(Some(saved(m, mode)?))
        }
        _ => Ok(None),
    }
}

pub(crate) fn validate_bytes(m: &Machine, subject: &Value) -> Result<Option<Step>, Failure> {
    let arena = m.expressions.borrow();
    if arena.non_ascii_encoding(subject) == Some(Encoding::Binary)
        || crate::heap_strings::initial_input_mode(m, &arena, subject) == Some(Encoding::Binary)
        || crate::branch_facts::valid_content(m, &arena, subject)
        || crate::branch_facts::ascii_content(m, subject)
    {
        return Ok(None);
    }
    drop(arena);
    let test = m.expressions.borrow_mut().apply(
        PureOp::ValidEncoding, vec![subject.clone()], Types::BOOL,
    );
    match crate::branch_facts::known(m, &test) {
        Some(true) => Ok(None),
        Some(false) => Err(Failure::Ruby(invalid_subject(m, subject)?)),
        None => Ok(Some(Step::Refine { value: test, nil_test: false })),
    }
}

/// A string operation guarded by an input nil check has just one
/// exceptional edge. Never test the encoding of an absent input.
pub(crate) fn checked_optional_result(
    m: &Machine,
    subject: &Value,
    result: Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let failure = crate::machine::Completion::Raise(invalid_subject(m, subject)?);
    let mut arena = m.expressions.borrow_mut();
    let valid = arena.apply(PureOp::ValidEncoding, vec![subject.clone()], Types::BOOL);
    let absent = arena.apply(PureOp::IsNil, vec![subject.clone()], Types::BOOL);
    let test = arena.select(absent, Value::Bool(true), valid)?;
    Ok(Some(Step::Checked { success_alias: None, test, result, failure, destination }))
}

/// Binary strings are always valid. Select the diagnostic from the header
/// on the invalid edge, without duplicating the Ruby rescue continuation.
fn invalid_subject(m: &Machine, subject: &Value) -> Result<Value, Failure> {
    let ascii = is_encoding(m, subject, Encoding::Ascii);
    if let Some(is_ascii) = crate::branch_facts::known(m, &ascii) {
        return Ok(invalid_bytes(if is_ascii { Encoding::Ascii } else { Encoding::Utf8 }));
    }
    let message = m.expressions.borrow_mut().select(
        ascii, Value::text("invalid byte sequence in US-ASCII"), Value::text("invalid byte sequence in UTF-8"),
    )?;
    Ok(error_with_message("ArgumentError", message))
}

pub(crate) fn invalid_bytes(encoding: Encoding) -> Value {
    let label = match encoding {
        Encoding::Utf8 => "UTF-8",
        Encoding::Binary => "ASCII-8BIT",
        Encoding::Ascii => "US-ASCII",
    };
    error_with_message(
        "ArgumentError",
        Value::text(&format!("invalid byte sequence in {label}")),
    )
}

/// Printable ASCII is identical in every represented String encoding.
pub(crate) fn inspect_printable_ascii(bytes: &[u8]) -> Option<Vec<u8>> {
    if !bytes.iter().all(|byte| (b' '..=b'~').contains(byte)) {
        return None;
    }
    let mut result = Vec::with_capacity(bytes.len() + 2);
    result.push(b'"');
    for (index, &byte) in bytes.iter().enumerate() {
        if matches!(byte, b'"' | b'\\')
            || (byte == b'#' && matches!(bytes.get(index + 1), Some(b'{' | b'$' | b'@')))
        {
            result.push(b'\\');
        }
        result.push(byte);
    }
    result.push(b'"');
    Some(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_transferred_tag_expires_on_the_first_possible_alias_write() {
        let world = crate::world::World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {}
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let slot = {
            let mut arena = machine.expressions.borrow_mut();
            arena.shared_string_retags = true;
            arena.fresh(Expr::HandlerValue {
                event: 0, field: 0, non_ascii: None, joined_string: false, shared_heap_read: true,
                encoding: Some(Encoding::Utf8), modes: None, element: None,
            }, Types::BYTES)
        };
        assert!(resolve_mode(&machine, &slot).is_err());
        machine.state.assume(crate::heap_strings::tag_observation(&slot), true);
        assert_eq!(resolve_mode(&machine, &slot).ok(), Some(Encoding::Utf8));
        let mut written = machine.clone();
        crate::string_replace::invalidate(&mut written);
        assert!(resolve_mode(&written, &slot).is_err());
        assert_eq!(resolve_mode(&machine, &slot).ok(), Some(Encoding::Utf8));
    }

    #[test]
    fn a_sibling_escape_does_not_change_a_later_inputs_initial_tag() {
        let world = crate::world::World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {}
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        machine.rack_binary = true;
        machine.expressions.borrow_mut().shared_string_retags = true;
        let old = crate::request_environment::value(&machine, b"OLD");
        crate::string_replace::invalidate(&mut machine);
        let input = crate::request_environment::value(&machine, b"NEW");
        let mut sibling = machine.clone();
        crate::runtime_hashes::mark_escape(&mut sibling, &old);
        crate::runtime_hashes::mark_escape(&mut sibling, &input);
        crate::string_replace::invalidate(&mut sibling);
        let copy = machine.expressions.borrow_mut().fresh_copy(input.clone());
        assert!(machine.expressions.borrow().encoding(&input).is_none());
        assert_eq!(resolve_mode(&machine, &copy).ok(), Some(Encoding::Binary));
        assert!(resolve_mode(&sibling, &copy).is_err());
        assert!(resolve_mode(&machine, &old).is_err());
        // A new read of an existing field is the same Ruby object.
        assert_eq!(old, crate::request_environment::value(&machine, b"OLD"));
        machine.array_callback_depth = 1;
        assert!(resolve_mode(&machine, &input).is_err());
    }

    #[test]
    fn ordered_retag_proves_one_mode_until_the_next_write() {
        let world = crate::world::World::new(serde_json::json!({
            "objects": [], "ireps": [], "classes": {}, "methods": {}
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let value = {
            let mut arena = machine.expressions.borrow_mut();
            arena.shared_string_retags = true;
            let value = arena.intern(Expr::Field(b"X".to_vec()), Types::BYTES);
            arena.note_string_escape(&value);
            value
        };
        assert_eq!(resolve_mode(&machine, &value).ok(), Some(Encoding::Utf8));
        crate::string_replace::invalidate(&mut machine);
        assert!(resolve_mode(&machine, &value).is_err());
        assume_retag(&mut machine, &value, Encoding::Ascii);
        assert_eq!(resolve_mode(&machine, &value).ok(), Some(Encoding::Ascii));
        assert_eq!(machine.resolve(&is_encoding(&machine, &value, Encoding::Utf8)), Value::Bool(false));
        crate::string_replace::invalidate(&mut machine);
        assert!(resolve_mode(&machine, &value).is_err());
    }

    #[test]
    fn printable_inspect_escapes_quotes_and_interpolation() {
        assert_eq!(
            inspect_printable_ascii(br#"utf-8"\#x#{#$#@"#).unwrap(),
            br#""utf-8\"\\#x\#{\#$\#@""#
        );
        assert!(inspect_printable_ascii(b"\n").is_none());
        assert!(inspect_printable_ascii("é".as_bytes()).is_none());
    }
}
