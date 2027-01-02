//! Native operations on abstract scalar values and the request environment.
use crate::{
    builtins::Failure,
    expr::{self, Expr, PureOp, Types},
    machine::Machine,
    value::Value,
};
use std::rc::Rc;
type R<T> = Result<T, Failure>;
fn arity(args: &[Value], n: usize) -> R<()> {
    if args.len() == n {
        Ok(())
    } else {
        Err("argument count".into())
    }
}
pub(crate) fn verify(m: &mut Machine, owner: &str, name: &str, implicit: bool) -> R<()> {
    if let Some(c) = &mut m.contracts {
        c.intrinsic(&mut m.world, owner, name, implicit)?
    }
    Ok(())
}
pub(crate) fn merge_hash_pairs(m: &mut Machine, receiver: &Value, sources: &[Value]) -> R<()> {
    if m.state.frozen.contains(&receiver.local()?) {
        return Err(Failure::Ruby(Value::error("FrozenError")));
    }
    for source in sources {
        let source = m.materialize(source)?;
        let class = m.world.owner(&source, &m.state)?;
        if !m.world.ancestors(&class)?.iter().any(|owner| owner == "Hash") {
            return Err(Failure::Ruby(crate::runtime_hashes::invalid_merge_source(&class)));
        }
        if source == *receiver { continue; }
        let object = m.state.object_ref(&source)?.clone();
        if object.kind != "Hash" {
            return Err("Hash merge requires a known Hash source".into());
        }
        for (key, value) in object.pairs.clone() {
            let key = m.materialize(&key)?;
            let target = m.state.object(receiver)?;
            if crate::hash_keys::special_key(&key) || crate::hash_keys::custom(target)
                || !target.hash_indexed && target.pairs.len() == crate::hash_keys::INLINE_CAPACITY
            {
                crate::hash_keys::insert(m, receiver, &key, value)?;
                crate::hash_keys::table_guard(m, &source, &object)?;
                continue;
            }
            let class = m.world.owner(&key, &m.state)?;
            let string = m.expressions.borrow().literal_content(&key).is_some();
            if !string
                && !matches!(
                    key,
                    Value::Integer(_) | Value::Bool(_) | Value::Nil | Value::Symbol(_)
                )
            {
                return Err("Hash merge requires source-known scalar keys".into());
            }
            verify(m, &class, "hash", false)?;
            verify(m, &class, "eql?", false)?;
            let args = [key, value];
            if !string || send(m, receiver, "[]=", &args, false)?.is_none() {
                let (_, state) = crate::builtins::send(receiver, "[]=", &args, &m.state)?;
                m.state = state;
            }
        }
    }
    Ok(())
}
fn class_test(m: &Machine, value: &Value, target: &str) -> R<Value> {
    if let Some(alternatives) = crate::exception_union::Alternatives::exception(value) {
        return crate::exception_union::matches(m, &alternatives, target);
    }
    let matches = |class: &str| -> R<bool> {
        Ok(m.world
            .ancestors(class)?
            .iter()
            .any(|ancestor| ancestor == target))
    };
    if let Value::Dynamic { types, .. } = value {
        if types.contains(Types::INSTANCE) && types.subset(Types::INSTANCE.union(Types::NIL)) {
            let accepted = matches(&crate::arrays::objects::live::class(m, value)?)?;
            if !types.contains(Types::NIL) || matches("NilClass")? == accepted {
                return Ok(Value::Bool(accepted));
            }
            let mut arena = m.expressions.borrow_mut();
            let nil = arena.apply(PureOp::IsNil, vec![value.clone()], Types::BOOL);
            return Ok(if accepted { arena.apply(PureOp::Not, vec![nil], Types::BOOL) } else { nil });
        }
        let mut possible = 0;
        let mut accepted = 0;
        for (domain, tag, class) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) {
                possible |= tag;
                if matches(class)? {
                    accepted |= tag;
                }
            }
        }
        if types.contains(Types::INSTANCE) {
            let instance = matches(&crate::arrays::objects::live::class(m, value)?)?;
            if types.contains(Types::ARRAY) && instance != (accepted & Types::ROW_TAG != 0) {
                return Err("class test cannot distinguish an instance from an Array header".into());
            }
            possible |= Types::ROW_TAG;
            if instance { accepted |= Types::ROW_TAG; }
        }
        if possible == 0 {
            return Err("empty dynamic class domain".into());
        }
        return Ok(if accepted == 0 || accepted == possible {
            Value::Bool(accepted != 0)
        } else {
            m.expressions.borrow_mut().intern(
                Expr::TypeTest {
                    value: value.clone(),
                    accepted,
                },
                Types::BOOL,
            )
        });
    }
    Ok(Value::Bool(matches(&m.world.owner(value, &m.state)?)?))
}

/// The captured constant may have a singleton override or inherit Ruby code.
/// In that case the caller leaves the original send in place.
pub(crate) fn builtin_case_equal(m: &mut Machine, owner: &str, receiver: &Value, value: &Value) -> Option<Value> {
    let Value::Class(class) = receiver else { return None };
    if !matches!(value, Value::Dynamic { .. } | Value::Local(_) | Value::Saved(_) | Value::Class(_)
        | Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Symbol(_) | Value::Bytes(_)) {
        return None;
    }
    verify(m, owner, "===", false).ok()?;
    class_test(m, value, class).ok()
}

pub(crate) fn builtin_kind_of(m: &mut Machine, value: &Value, selector: &str, class: &Value) -> Option<Value> {
    // With one represented class the ordinary intrinsic can handle the
    // predicate. Unions and request objects keep their normal dispatch.
    if !matches!(expr::types(value), Some(Types::BYTES | Types::INT | Types::NIL | Types::ARRAY | Types::HASH)) {
        return None;
    }
    let owner = m.world.owner(value, &m.state).ok()?;
    if m.world.lookup(&owner, selector, false, true, false, None).ok()?.is_some() { return None; }
    send(m, value, selector, std::slice::from_ref(class), false).ok().flatten()
}

pub(crate) fn class_union_test(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> R<Option<Value>> {
    let ("is_a?" | "kind_of?", Value::Dynamic { types, .. }, [Value::Class(target)]) =
        (name, receiver, args)
    else {
        return Ok(None);
    };
    if types.0.count_ones() < 2 && *types != Types::BOOL {
        return Ok(None);
    }
    for (domain, _, owner) in m.world.runtime_classes.clone().iter() {
        if types.contains(domain) {
            verify(m, owner, name, implicit)?;
        }
    }
    class_test(m, receiver, target).map(Some)
}

fn address_text(m: &Machine) -> Value {
    let mut arena = m.expressions.borrow_mut();
    let token = arena.nodes.len() as u32;
    arena.fresh(Expr::AddressText(token), Types::BYTES)
}

fn known_text_test(m: &Machine, op: &PureOp, values: &[Value]) -> Option<Value> {
    let [left, right] = values else { return None };
    if !matches!(op, PureOp::Equal | PureOp::StartsWith | PureOp::EndsWith | PureOp::Include)
        || expr::types(left) != Some(Types::BYTES) || expr::types(right) != Some(Types::BYTES)
    {
        return None;
    }
    if *op == PureOp::Equal && crate::regexp::same_normalized_text(m, left, right) {
        return Some(Value::Bool(true));
    }
    let a = crate::request_environment::text_bytes(m, left);
    let b = crate::request_environment::text_bytes(m, right);
    if a.is_none() && b.is_none() { return None; }
    let arena = m.expressions.borrow();
    let left = a.or_else(|| arena.literal_bytes(left).map(Into::into))?;
    let right = b.or_else(|| arena.literal_bytes(right).map(Into::into))?;
    if !left.is_ascii() || !right.is_ascii() { return None; }
    Some(Value::Bool(match op {
        PureOp::Equal => left == right,
        PureOp::StartsWith => left.starts_with(&right),
        PureOp::EndsWith => left.ends_with(&right),
        PureOp::Include => right.is_empty() || left.windows(right.len()).any(|part| part == right.as_slice()),
        _ => unreachable!(),
    }))
}

pub fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
) -> R<Option<Value>> {
    if let ("/", Value::Integer(_), [other]) = (name, receiver, args) {
        let invalid = matches!(other, Value::Nil | Value::Bool(_)) ||
            m.state.object(other).is_ok_and(|object| object.kind == "Instance");
        if invalid {
            verify(m, "Integer", name, implicit)?;
            let text = match other {
                Value::Nil => Value::text("can't convert nil into Integer"),
                Value::Bool(value) => Value::text(&format!("can't convert {value} into Integer")),
                _ => {
                    let class = m.state.object(other)?.class.clone();
                    let meta = m.world.owner(&Value::Class(class.as_str().into()), &m.state)?;
                    verify(m, &meta, "to_s", false)?;
                    let row = &m.world.classes[&class];
                    if row["anonymous"] == true || row["request_named"] == true {
                        crate::namespaces::unrepresented_message()
                    } else {
                        let display = row["display_name"].as_str().unwrap_or(&class);
                        Value::text(&format!("can't convert {display} into Integer"))
                    }
                }
            };
            return Err(Failure::Ruby(Value::error_with_message("TypeError", text)));
        }
    }
    if matches!(name, "inspect" | "to_s") && args.is_empty() && m.world.is_main(receiver) {
        let owner = m.world.owner(receiver, &m.state)?;
        verify(m, &owner, name, implicit)?;
        let main = m.expressions.borrow_mut().fresh_copy(Value::text("main"));
        return Ok(Some(main));
    }
    if let ("===", receiver, [other]) = (name, receiver, args) {
        let ordinary = m.state.object(receiver).is_ok_and(|object| object.kind == "Instance")
            || matches!(receiver, Value::Saved(id) if m.world.objects[id]["kind"] == "Instance");
        if ordinary {
            let owner = m.world.owner(receiver, &m.state)?;
            let scopes = m.world.ancestor_chain(&owner)?;
            if scopes.iter().all(|scope| m.world.classes[scope]["native_base"].is_null()
                && (m.world.classes[scope]["builtin"] != true
                    || matches!(scope.as_str(), "Object" | "BasicObject" | "Kernel")))
            {
                verify(m, &owner, name, implicit)?;
                if receiver == other { return Ok(Some(Value::Bool(true))); }
                let compared = match crate::hash_keys::source_callback(m, receiver, "==", vec![other.clone()])? {
                    Some(compared) => compared,
                    None => {
                        verify(m, &owner, "==", false)?;
                        if matches!(other, Value::Pointer { .. } | Value::Record(..)) {
                            return Err("case identity needs a represented operand".into());
                        }
                        return Ok(Some(Value::Bool(false)));
                    }
                };
                return compared.truth_known().map(Value::Bool).map(Some)
                    .ok_or_else(|| "case equality needs known truthiness".into());
            }
        }
    }
    if let ("!=", Value::Integer(left), [Value::Integer(right)]) = (name, receiver, args) {
        verify(m, "Integer", name, implicit)?;
        verify(m, "Integer", "==", false)?;
        return Ok(Some(Value::Bool(left != right)));
    }
    if name == "inspect" && args.is_empty() && *receiver == Value::Nil {
        verify(m, "NilClass", name, implicit)?;
        return Ok(Some(
            m.expressions.borrow_mut().fresh_copy(Value::text("nil")),
        ));
    }
    if matches!(name, "inspect" | "dump")
        && args.is_empty()
        && expr::types(receiver) == Some(Types::BYTES)
    {
        verify(m, "String", name, implicit)?;
        if name == "inspect" {
            let bytes = m
                .expressions
                .borrow()
                .literal_bytes(receiver)
                .and_then(|bytes| crate::string_encoding::inspect_printable_ascii(&bytes));
            if let Some(bytes) = bytes {
                return Ok(Some(
                    m.expressions
                        .borrow_mut()
                        .fresh_copy(Value::Bytes(bytes.into())),
                ));
            }
        }
        let bytes = name == "dump"
            || matches!(
                m.expressions.borrow().encoding(receiver),
                Some(crate::expr::Encoding::Binary | crate::expr::Encoding::Ascii)
            );
        if bytes {
            verify(m, "String", "dump", implicit)?;
            for selector in [
                "__core_string_decode",
                "__core_string_bytesize",
                "getbyte",
                "__core_string_binary?",
                "__core_string_chr",
            ] {
                verify(m, "String", selector, true)?;
            }
            for (owner, selector) in [
                ("Hash", "key?"),
                ("String", "+"),
                ("String", "rjust"),
                ("Integer", "+"),
                ("Integer", "/"),
                ("Integer", "%"),
            ] {
                verify(m, owner, selector, false)?;
            }
        }
        return Ok(Some(m.expressions.borrow_mut().fresh(
            Expr::DiagnosticText {
                value: receiver.clone(),
                byte_escapes: bytes,
                lowercase_hex: name == "dump",
            },
            Types::BYTES,
        )));
    }
    if let ("==" | "===" | "eql?" | "equal?" | "!=", [other]) = (name, args) {
        let runtime_receiver = expr::types(receiver) == Some(Types::SYMBOL);
        let runtime_operand = expr::types(other).is_some_and(|types| types.contains(Types::SYMBOL));
        if runtime_receiver && (matches!(other, Value::Symbol(_)) || runtime_operand)
            || matches!(receiver, Value::Symbol(_)) && runtime_operand
        {
            verify(m, "Symbol", name, implicit)?;
            let mut arena = m.expressions.borrow_mut();
            let equal = arena.apply(PureOp::Equal, vec![receiver.clone(), other.clone()], Types::BOOL);
            return Ok(Some(if name == "!=" { arena.apply(PureOp::Not, vec![equal], Types::BOOL) } else { equal }));
        }
    }
    if expr::types(receiver) == Some(Types::SYMBOL) && args.is_empty() {
        match name {
            "to_sym" => {
                verify(m, "Symbol", name, implicit)?;
                return Ok(Some(receiver.clone()));
            }
            "to_s" | "__symbol_text" => {
                verify(m, "Symbol", name, implicit)?;
                let mut arena = m.expressions.borrow_mut();
                return Ok(Some(arena.fresh(Expr::Apply {
                    op: PureOp::SymbolText, args: vec![receiver.clone()],
                }, Types::BYTES)));
            }
            _ => {}
        }
    }
    if let Value::Symbol(text) = receiver {
        if name == "eql?" {
            arity(args, 1)?;
            verify(m, "Symbol", name, implicit)?;
            if !matches!(args[0], Value::Pointer { .. } | Value::Record(..) | Value::Saved(_)) {
                return Ok(Some(Value::Bool(receiver == &args[0])));
            }
        }
        if name == "to_sym" && args.is_empty() {
            verify(m, "Symbol", name, implicit)?;
            return Ok(Some(receiver.clone()));
        }
        if matches!(name, "to_s" | "__symbol_text") && args.is_empty() {
            verify(m, "Symbol", name, implicit)?;
            let mut arena = m.expressions.borrow_mut();
            let value = arena.fresh_copy(Value::text(text));
            return Ok(Some(if text.is_ascii() {
                arena.encoded(value, expr::Encoding::Ascii, Types::BYTES)
            } else {
                value
            }));
        }
    }
    if expr::types(receiver) == Some(Types::BYTES) {
        if name == "hash" {
            verify(m, "String", name, implicit)?;
            if !args.is_empty() {
                return Err(Failure::Ruby(Value::error("ArgumentError")));
            }
            let mut arena = m.expressions.borrow_mut();
            let hash = if let Some(bytes) = arena.literal_bytes(receiver) {
                let hash = crate::collection_hash::bytes_hash(&bytes);
                Value::int(i64::from(hash))
            } else {
                arena.apply(PureOp::StringHash, vec![receiver.clone()], Types::INT)
            };
            return Ok(Some(hash));
        }
        if name == "index" {
            if let Some(value) = crate::character_strings::index(m, receiver, args, implicit)? {
                return Ok(Some(value));
            }
        }
        if matches!(name, "index" | "rindex") {
            if let Some(value) = crate::character_strings::search(m, receiver, name, args, implicit)? {
                return Ok(Some(value));
            }
        }
        if matches!(name, "intern" | "to_sym") && args.is_empty() {
            let text = m.expressions.borrow().literal_bytes(receiver).and_then(|bytes| String::from_utf8(bytes).ok());
            if let Some(text) = text {
                verify(m, "String", name, implicit)?;
                verify(m, "String", "__string_intern", true)?;
                return Ok(Some(Value::Symbol(Rc::from(text.as_str()))));
            }
        }
        if let Some(value) = crate::byte_boundaries::byte_prefix(m, receiver, name, args, implicit)? {
            return Ok(Some(value));
        }
        if let Some(value) = crate::byte_boundaries::alternatives(m, receiver, name, args, implicit)? {
            return Ok(Some(value));
        }
        if let Some(value) = crate::byte_boundaries::class_equal(m, name, args, implicit)? {
            return Ok(Some(value));
        }
        if matches!(name, "[]" | "slice" | "byteslice") {
            if let Some(value) = crate::character_strings::normalize_slice(m, receiver, name, args, implicit)? {
                return Ok(Some(value));
            }
            if let [range @ Value::Local(_)] = args {
                let object = m.state.object(range)?;
                if object.class == "Range" && object.kind == "Range" {
                    let [start, end, Value::Bool(exclusive)] = object.data.as_slice() else {
                        return Err("String slice Range layout".into());
                    };
                    let endpoint = |value: &Value, default| -> R<Value> {
                        if *value == Value::Nil {
                            return Ok(Value::int(default));
                        }
                        if m.expressions
                            .borrow()
                            .integer_interval(value, 64)
                            .is_some_and(|(min, max)| {
                                min >= i64::MIN as i128 && max <= i64::MAX as i128
                            })
                        {
                            return Ok(value.clone());
                        }
                        Err("String slice Range needs represented Integer bounds".into())
                    };
                    let start = endpoint(start, 0)?;
                    let inclusive = !*exclusive && *end != Value::Nil;
                    let end = endpoint(end, i64::MAX)?;
                    verify(m, "String", name, implicit)?;
                    if name == "byteslice" {
                        verify(m, "String", "__core_string_bytesize", true)?;
                        verify(m, "String", "__core_string_slice", true)?;
                    } else {
                        for helper in [
                            "__string_char_subsequence",
                            "__core_string_length",
                            "__core_string_char_slice",
                        ] {
                            verify(m, "String", helper, true)?;
                        }
                    }
                    for name in ["begin", "end", "exclude_end?"] {
                        verify(m, "Range", name, false)?;
                    }
                    for name in ["__to_int", "+", "-", "<", ">"] {
                        verify(m, "Integer", name, false)?;
                    }
                    // A prefix covering a known string is a new string with
                    // exactly the same bytes and encoding, including "".
                    if start == Value::int(0) && end.small().is_ok_and(|n| n >= 0) {
                        let mut arena = m.expressions.borrow_mut();
                        if arena.literal_bytes(receiver).is_some_and(|bytes|
                            bytes.len() <= (end.small().unwrap() as usize).saturating_add(usize::from(inclusive)))
                        {
                            return Ok(Some(arena.fresh_copy(receiver.clone())));
                        }
                    }
                    let types = if start == Value::int(0) || name != "byteslice" && inclusive && end == Value::int(-1)
                        && crate::character_bounds::slice_present(m, receiver, &[start.clone(), Value::int(0)])
                    {
                        Types::BYTES
                    } else {
                        Types::OPTIONAL_BYTES
                    };
                    return Ok(Some(m.expressions.borrow_mut().fresh(
                        Expr::StringRange {
                            value: receiver.clone(),
                            start,
                            end: end.into(),
                            inclusive,
                            bytes: name == "byteslice",
                        },
                        types,
                    )));
                }
            }
        }
        if name == "byteslice" && matches!(args, [_])
            && m.expressions.borrow().integer_interval(&args[0], 64)
                .is_some_and(|(low, high)| low >= i64::MIN as i128 && high <= i64::MAX as i128)
        {
            verify(m, "String", name, implicit)?;
            verify(m, "Integer", "__to_int", false)?;
            let value = m.expressions.borrow_mut().apply(
                PureOp::ByteSliceOne, vec![receiver.clone(), args[0].clone()], Types::OPTIONAL_BYTES,
            );
            return Ok(Some(value));
        }
        if matches!(name, "[]" | "slice")
            && matches!(args.len(), 1 | 2)
            && args.iter().all(|value| {
                m.expressions
                    .borrow()
                    .integer_interval(value, 64)
                    .is_some_and(|(min, max)| min >= i64::MIN as i128 && max <= i64::MAX as i128)
            })
        {
            verify(m, "String", name, implicit)?;
            for helper in [
                "__string_char_subsequence",
                "__core_string_length",
                "__core_string_char_slice",
            ] {
                verify(m, "String", helper, true)?;
            }
            for helper in ["__to_int", "<", ">"] {
                verify(m, "Integer", helper, false)?;
            }
            if m.contracts.is_some() {
                for (method, classes) in [
                    ("[]", &["String", "Regexp"][..]),
                    ("__string_char_subsequence", &["Range"][..]),
                ] {
                    let key = format!("String#{method}");
                    let rid = m.world.snapshot["core_methods"][&key]
                        .as_u64()
                        .ok_or("String slice method missing")?;
                    for class in classes {
                        if m.world.resolve_constant(rid, class, None)?
                            != Value::Class((*class).into())
                        {
                            return Err(format!("String slice constant rebound: {class}").into());
                        }
                    }
                }
            }
            let (operation, types) = if args == [Value::int(0), Value::int(0)] {
                (PureOp::Slice, Types::BYTES)
            } else if crate::character_bounds::slice_present(m, receiver, args) {
                (PureOp::CharSlice, Types::BYTES)
            } else {
                (PureOp::CharSlice, Types::OPTIONAL_BYTES)
            };
            let operands = std::iter::once(receiver.clone())
                .chain(args.iter().cloned())
                .collect();
            let value = m.expressions.borrow_mut().apply(operation, operands, types);
            return Ok(Some(value));
        }
        if name == "bytesize" && args.is_empty() {
            let len = {
                let arena = m.expressions.borrow();
                arena
                    .literal_bytes(receiver)
                    .map(|bytes| bytes.len())
                    .or_else(|| {
                        if arena.mutable_string_content(receiver) {
                            return None;
                        }
                        let Value::Dynamic { id, .. } = receiver else {
                            return None;
                        };
                        let Expr::Apply {
                            op: PureOp::Slice,
                            args,
                        } = &arena.nodes[id.0 as usize]
                        else {
                            return None;
                        };
                        (args[2] == Value::int(0)).then_some(0)
                    })
            };
            if let Some(len) = len {
                verify(m, "String", name, implicit)?;
                return Ok(Some(Value::int(len as i64)));
            }
        }
    }
    if name == "ascii_only?" && args.is_empty() && expr::types(receiver) == Some(Types::BYTES) {
        verify(m, "String", name, implicit)?;
        for method in ["__core_string_bytesize", "__core_string_byte"] {
            verify(m, "String", method, true)?;
        }
        let value = if crate::branch_facts::ascii_content(m, receiver) {
            Value::Bool(true)
        } else {
            let mut arena = m.expressions.borrow_mut();
            match arena.literal_bytes(receiver) {
                Some(_) => Value::Bool(false),
                None => arena.apply(PureOp::AsciiOnly, vec![receiver.clone()], Types::BOOL),
            }
        };
        return Ok(Some(value));
    }
    if let ("==" | "eql?" | "!=", [other]) = (name, args) {
        // Native String equality requires a String. Integer equality can also
        // accept numeric classes, while Integer#eql? distinguishes representations.
        if let Some(ty @ (Types::BYTES | Types::INT)) = expr::types(receiver) {
            let disjoint = match other {
                Value::Symbol(_) | Value::Class(_) | Value::Block { .. } => true,
                Value::Float(_) => ty == Types::BYTES,
                Value::Local(_) | Value::Saved(_) => {
                    let owner = m.world.owner(other, &m.state)?;
                    let family = if ty == Types::BYTES { "String" } else { "Numeric" };
                    !m.world.ancestors(&owner)?.iter().any(|c| c == family)
                }
                _ => expr::types(other).is_some_and(|types| types.0 != 0 && !types.contains(ty)),
            };
            if disjoint && (name != "!=" || matches!(expr::types(other), Some(Types::INT | Types::BYTES))) {
                let owner = if ty == Types::BYTES { "String" } else { "Integer" };
                verify(m, owner, name, implicit)?;
                if name == "!=" {
                    verify(m, owner, "==", false)?;
                }
                return Ok(Some(Value::Bool(name == "!=")));
            }
        }
    }
    if matches!(name, "==" | "===" | "!=" | "eql?") {
        if let [right] = args {
            let (left, right) = {
                let arena = m.expressions.borrow();
                (
                    arena.literal_content(receiver),
                    arena.literal_content(right),
                )
            };
            if let (Some((left, lmode)), Some((right, rmode))) = (left, right) {
                verify(m, "String", name, implicit)?;
                if matches!(name, "===" | "!=") {
                    verify(m, "String", "==", false)?;
                }
                let same = left == right && (lmode == rmode || left.is_ascii());
                return Ok(Some(Value::Bool(same != (name == "!="))));
            }
        }
    }
    if let Some(value) = crate::exceptions::field(m, receiver, name, args, implicit)? {
        return Ok(Some(value));
    }
    if let (Value::Nil, "===", [other]) = (receiver, name, args) {
        verify(m, "NilClass", name, implicit)?;
        verify(m, "NilClass", "==", false)?;
        if let Some(nil) = other.nil_known() {
            return Ok(Some(Value::Bool(nil)));
        }
        if let Value::Dynamic { .. } = other {
            return Ok(Some(m.expressions.borrow_mut().apply(
                PureOp::IsNil, vec![other.clone()], Types::BOOL,
            )));
        }
    }
    if let (Value::Nil, "==" | "eql?" | "equal?", [other]) = (receiver, name, args) {
        if name == "eql?" {
            if let Some(nil) = other.nil_known() {
                verify(m, "NilClass", name, implicit)?;
                return Ok(Some(Value::Bool(nil)));
            }
        }
        if matches!(other, Value::Dynamic { types, .. } if types.contains(Types::NIL)) {
            verify(m, "NilClass", name, implicit)?;
            return Ok(Some(m.expressions.borrow_mut().apply(
                PureOp::IsNil, vec![other.clone()], Types::BOOL,
            )));
        }
    }
    if let Some(prefix) = crate::regexp::empty_prefix(m, receiver, name, args, implicit)? {
        return Ok(Some(prefix));
    }
    if let Some(value) = crate::numeric::send(m, receiver, name, args, implicit)? {
        return Ok(Some(value));
    }
    if name == "between?" && expr::types(receiver) == Some(Types::INT) {
        arity(args, 2)?;
        if args
            .iter()
            .all(|value| expr::types(value) == Some(Types::INT))
        {
            verify(m, "Integer", name, implicit)?;
            verify(m, "Integer", "<=>", false)?;
            if let (Value::Integer(value), Value::Integer(min), Value::Integer(max)) =
                (receiver, &args[0], &args[1])
            {
                return Ok(Some(Value::Bool(min <= value && value <= max)));
            }
            let mut arena = m.expressions.borrow_mut();
            let lower = arena.apply(
                PureOp::LessEqual,
                vec![args[0].clone(), receiver.clone()],
                Types::BOOL,
            );
            let upper = arena.apply(
                PureOp::LessEqual,
                vec![receiver.clone(), args[1].clone()],
                Types::BOOL,
            );
            return Ok(Some(arena.select(lower, upper, Value::Bool(false))?));
        }
    }
    if name == "to_s" && args.is_empty() &&
        (m.state.object(receiver).is_ok_and(|object| object.kind == "Instance") ||
         matches!(receiver, Value::Saved(id) if m.world.objects[id]["kind"] == "Instance" &&
              Some(*id) != m.world.snapshot["main_object_id"].as_u64()))
    {
        let owner = m.world.owner(receiver, &m.state)?;
        if m.world.ancestors(&owner)?.iter().take_while(|class| class.as_str() != "Object")
            .all(|class| (m.world.classes[class]["builtin"] != true || matches!(class.as_str(), "Comparable" | "Enumerable"))
                && m.world.classes[class]["native_base"].is_null()
                && m.world.snapshot["core_methods"].get(format!("{class}#to_s")).is_none()
                && !m.world.classes[class]["native_methods"].as_array().is_some_and(|names| names.iter().any(|n| n == "to_s")))
        {
            verify(m, &owner, name, implicit)?;
            return Ok(Some(address_text(m)));
        }
    }
    if let Value::Class(target) = receiver {
        if matches!(name, "name" | "to_s" | "inspect") {
            arity(args, 0)?;
            let owner = m.world.owner(receiver, &m.state)?;
            verify(m, &owner, name, implicit)?;
            let metadata = &m.world.classes[target.as_ref()];
            let display = if name == "name" {
                crate::namespaces::display_name(&m.world, target)
            } else {
                crate::collection_text::class_inspect_text(m, target)?
            };
            if name != "name" && metadata["singleton_of"].is_null()
                && !m.world.request_singletons.contains_key(target.as_ref())
                && display.is_none()
            {
                return Ok(Some(address_text(m)));
            }
            if metadata["request_named"] == true && display.is_none() {
                return Err("class name depends on the identity of its anonymous namespace".into());
            }
            let Some(display) = display else {
                return if name == "name" {
                    Ok(Some(Value::Nil))
                } else {
                    Ok(None)
                };
            };
            if name != "name" {
                if target.starts_with("SingletonClass:") {
                    return Ok(None);
                }
                let mut arena = m.expressions.borrow_mut();
                let text = arena.fresh_copy(Value::text(&display));
                return Ok(Some(if display.is_ascii() {
                    arena.encoded(text, expr::Encoding::Ascii, Types::BYTES)
                } else {
                    text
                }));
            }
            let value = m.expressions.borrow_mut().intern(
                Expr::ClassName {
                    class: target.clone(),
                    display: display.into(),
                },
                Types::BYTES,
            );
            crate::string_mutability::intrinsically_frozen(m, &value);
            return Ok(Some(value));
        }
        if name == "superclass" && m.world.classes[target.as_ref()]["module"] != true {
            arity(args, 0)?;
            let owner = m.world.owner(receiver, &m.state)?;
            verify(m, &owner, name, implicit)?;
            let superclass = &m.world.classes[target.as_ref()]["super"];
            return Ok(Some(if superclass.is_null() {
                Value::Nil
            } else {
                let id = superclass.as_u64().ok_or("superclass ID")?;
                let name = m.world.names.get(&id).ok_or("superclass missing")?;
                Value::Class(name.as_str().into())
            }));
        }
        if name == "===" {
            arity(args, 1)?;
            let owner = m.world.owner(receiver, &m.state)?;
            verify(m, &owner, name, implicit)?;
            return Ok(Some(class_test(m, &args[0], target)?));
        }
    }
    if name == "===" && matches!(receiver, Value::Nil | Value::Bool(_)) {
        arity(args, 1)?;
        verify(m, receiver.class(), "===", implicit)?;
        verify(m, receiver.class(), "==", false)?;
        let value = &args[0];
        let result = if matches!(value, Value::Dynamic { .. }) {
            m.expressions.borrow_mut().apply(PureOp::Equal, vec![receiver.clone(), value.clone()], Types::BOOL)
        } else {
            Value::Bool(receiver == value)
        };
        return Ok(Some(result));
    }
    if let Some(value) = crate::string_encoding::send(m, receiver, name, args, implicit)? {
        return Ok(Some(value));
    }
    let identity_hash = name == "hash" && match receiver {
        Value::Local(id) => m.state.heap.get(id).is_some_and(|row| row.kind == "Instance"),
        Value::Saved(id) => m.world.objects.get(id).is_some_and(|row| row["kind"] == "Instance"),
        _ => false,
    };
    if identity_hash || matches!(name, "object_id" | "__id__") {
        arity(args, 0)?;
        let owner = m.world.owner(receiver, &m.state)?;
        verify(m, &owner, name, implicit)?;
        if !matches!(
            receiver,
            Value::Local(_)
                | Value::Saved(_)
                | Value::Class(_)
                | Value::Environment
                | Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) | Value::Float(_)
                | Value::Dynamic {
                    types: Types::BYTES,
                    ..
                }
        ) {
            return Err("immediate object_id not lowered".into());
        }
        return Ok(Some(crate::opaque_identity::token(receiver)));
    }
    if matches!(name, "freeze" | "frozen?")
        && matches!(receiver, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) | Value::Float(_))
    {
        arity(args, 0)?;
        let owner = m.world.owner(receiver, &m.state)?;
        verify(m, &owner, name, implicit)?;
        return Ok(Some(if name == "freeze" { receiver.clone() } else { Value::Bool(true) }));
    }
    if let (Value::Class(left), [Value::Class(right)]) = (receiver, args) {
        if matches!(name, "<" | "<=" | ">" | ">=") {
            let owner = m.world.owner(receiver, &m.state)?;
            verify(m, &owner, name, implicit)?;
            let inclusive = matches!(name, "<=" | ">=");
            if left == right {
                return Ok(Some(Value::Bool(inclusive)));
            }
            let (lower, upper) = if matches!(name, "<" | "<=") {
                (left, right)
            } else {
                (right, left)
            };
            let contains = |child: &str, parent: &str| {
                m.world
                    .ancestors(child)
                    .map(|chain| chain.iter().any(|class| class == parent))
            };
            return Ok(Some(if contains(lower, upper)? {
                Value::Bool(true)
            } else if contains(upper, lower)? {
                Value::Bool(false)
            } else {
                Value::Nil
            }));
        }
    }
    if matches!(name, "==" | "!=" | "eql?") && crate::collection_equality::known_kind(m, receiver)?.is_some() {
        arity(args, 1)?;
        let owner = m.world.owner(receiver, &m.state)?;
        verify(m, &owner, name, implicit)?;
        let selector = if name == "!=" { "==" } else { name };
        let equal = crate::collection_equality::known(m, receiver, &args[0], selector)?;
        return Ok(Some(if name == "!=" {
            m.expressions.borrow_mut().apply(PureOp::Not, vec![equal], Types::BOOL)
        } else {
            equal
        }));
    }
    if matches!(name, "==" | "!=")
        && !matches!(
            receiver,
            Value::Dynamic { .. } | Value::Bytes(_) | Value::Integer(_) | Value::Float(_)
        )
    {
        arity(args, 1)?;
        let owner = m.world.owner(receiver, &m.state)?;
        verify(m, &owner, name, implicit)?;
        if name == "!=" {
            verify(m, &owner, "==", false)?;
        }
        if matches!(receiver, Value::Local(id) if m.state.runtime_arrays.contains_key(id)) {
            return Err("runtime Array equality requires element comparison".into());
        }
        let same = receiver == &args[0];
        return Ok(Some(Value::Bool(if name == "!=" { !same } else { same })));
    }
    if matches!(name, "equal?" | "try_convert") {
        if let Some(value) = crate::string_identity::send(m, receiver, name, args, implicit)? {
            return Ok(Some(value));
        }
    }
    if matches!(
        name,
        "class" | "is_a?" | "kind_of?" | "instance_of?" | "equal?"
    ) {
        let owner = m.world.owner(receiver, &m.state)?;
        verify(m, &owner, name, implicit)?;
        let class = match receiver {
            Value::Environment => "Hash".to_owned(),
            Value::Local(_) => m.state.object(receiver)?.class.clone(),
            Value::Saved(id) => m.world.objects[id]["class"]
                .as_str()
                .unwrap_or_else(|| m.world.objects[id]["kind"].as_str().unwrap_or("Object"))
                .to_owned(),
            Value::Class(c) => if m.world.classes[c.as_ref()]["module"] == true {
                "Module"
            } else {
                "Class"
            }
            .into(),
            Value::Dynamic { types, .. } => if *types == Types::BYTES {
                "String"
            } else if *types == Types::HASH {
                "Hash"
            } else if *types == Types::QUERY_PARAMS {
                m.world.runtime_classes.nested_hash().ok_or("unbound nested Hash subclass")?
            } else if *types == Types::INDIFFERENT_HASH {
                m.world.runtime_classes.hash_subclass().ok_or("unbound runtime Hash subclass")?
            } else if *types == Types::ARRAY {
                "Array"
            } else if *types == Types::INT {
                "Integer"
            } else if *types == Types::SYMBOL {
                "Symbol"
            } else {
                return Err("union reflection requires runtime type test".into());
            }
            .into(),
            Value::Block { .. } => m.world.owner(receiver, &m.state)?,
            _ => receiver.class().into(),
        };
        let result = match name {
            "class" => {
                arity(args, 0)?;
                Value::Class(class.into())
            }
            "equal?" => {
                arity(args, 1)?;
                if let Some(same) = crate::exceptions::same(m, receiver, &args[0]) {
                    return Ok(Some(same));
                }
                if matches!(receiver, Value::Dynamic { .. }) && receiver != &args[0] {
                    return Err("dynamic object identity test needs alias proof".into());
                }
                Value::Bool(receiver == &args[0])
            }
            _ => {
                arity(args, 1)?;
                let Value::Class(target) = &args[0] else {
                    return Err(Failure::Ruby(Value::error("TypeError")));
                };
                Value::Bool(if name == "instance_of?" {
                    class == target.as_ref()
                } else {
                    m.world
                        .ancestors(&class)?
                        .iter()
                        .any(|x| x == target.as_ref())
                })
            }
        };
        return Ok(Some(result));
    }
    if *receiver == Value::Environment {
        let native_environment = m.native_frame.as_ref().is_some_and(|frame| frame.environment);
        let membership = matches!(name, "key?" | "has_key?" | "include?" | "member?");
        let write = matches!(name, "[]=" | "store" | "delete");
        if m.native_frame.is_some() && (!native_environment || name != "[]" && !membership && !write) {
            return Err("recursive environment access needs an environment signature".into());
        }
        verify(m, "Hash", name, implicit)?;
        if matches!(name, "nil?" | "to_h" | "to_hash") {
            arity(args, 0)?;
            return Ok(Some(if name == "nil?" {
                Value::Bool(false)
            } else {
                receiver.clone()
            }));
        }
        if name == "clear" {
            arity(args, 0)?;
            crate::request_environment::clear(m);
            return Ok(Some(receiver.clone()));
        }
        if !matches!(
            name,
            "[]" | "key?" | "has_key?" | "include?" | "member?" | "[]=" | "store" | "delete"
        ) {
            return Err(format!("environment operation not implemented: {name}").into());
        }
        arity(
            args,
            if matches!(name, "[]=" | "store") {
                2
            } else {
                1
            },
        )?;
        let literal = m.expressions.borrow().literal_bytes(&args[0]);
        if !native_environment && (literal.is_none() || crate::request_environment::has_overlay(m)) {
            let query = literal.as_ref().map(|b| Value::Bytes(Rc::new(b.clone()))).unwrap_or_else(|| args[0].clone());
            if expr::types(&query) != Some(Types::BYTES) {
                return Err("computed environment key needs a String".into());
            }
            let binding = crate::request_environment::overlay_key(m, &query, write && literal.is_none())?;
            if literal.is_none() || binding.is_some() {
                let key = binding.as_ref().unwrap_or(&query);
                let value = if let Some(assigned) = args.get(1) {
                    assigned.clone()
                } else if let Some(previous) = m.state.env.get(key) {
                    if crate::request_environment::shared(previous).is_some()
                        || crate::request_environment::exception_slot(previous).is_some()
                    {
                        return Err("computed environment access needs a source binding".into());
                    }
                    if membership { crate::request_environment::presence(m, key, previous) }
                    else { m.resolve(previous) }
                } else {
                    crate::request_environment::computed_read(m, key, membership)?
                };
                if write {
                    if binding.is_none() && m.expressions.borrow().mutable_string_content(key) {
                        return Err("computed environment write needs a stable key".into());
                    }
                    if !crate::request_environment::has_overlay(m) {
                        m.state.env.insert(Value::Environment, Value::Bool(false));
                    }
                    let assigned = args.get(1).cloned().unwrap_or(Value::Nil);
                    m.state.bind_env(key.clone(), assigned, name != "delete");
                }
                return Ok(Some(value));
            }
        }
        let Some(key) = literal else {
            return Err("computed environment access needs a source continuation".into());
        };
        let key_value = Value::Bytes(Rc::new(key.clone()));
        if native_environment {
            if name == "[]" {
                verify(m, "Hash", "default", false)?;
            }
            crate::recursive_methods::note_environment(m, &key);
            if write || !m.state.env.contains_key(&key_value) {
                let demand = crate::request_environment::demand(m, &key, write);
                let Some(batch) = m.native_frame.as_ref().and_then(|frame| frame.environment_learning.clone())
                else { return Err(demand) };
                let Failure::NeedEnvironment(mut observed) = demand else { return Err(demand) };
                if crate::request_resources::Resource::for_key(&observed.key).is_some() {
                    return Err(Failure::NeedEnvironment(observed));
                }
                let result = crate::request_environment::discover_access(
                    m, &mut observed, name, args.get(1), membership,
                );
                batch.borrow_mut().collect(Failure::NeedEnvironment(observed))?;
                return Ok(Some(result));
            }
            let value = m.state.env.get(&key_value)
                .ok_or("native request header is outside the environment signature")?;
            if crate::request_environment::shared(value).is_some() {
                return Err("shared environment operation needs a source continuation".into());
            }
            return Ok(Some(if membership {
                crate::request_environment::presence(m, &key_value, value)
            } else {
                m.resolve(value)
            }));
        }
        if matches!(name, "[]=" | "store") {
            m.state.bind_env(key_value, args[1].clone(), true);
            return Ok(Some(args[1].clone()));
        }
        if crate::request_resources::is_default(&key) && !crate::request_environment::cleared(m)
            && !m.state.env.contains_key(&key_value)
        {
            return Err("Rack IO resource not lowered".into());
        }
        // Only explicit bindings and writes enter State. The arena already
        // interns the request field and its encoding, independent of this read.
        if membership && !m.state.env.contains_key(&key_value) && !key.starts_with(b"rack.")
            && !crate::request_environment::cleared(m)
        {
            let mut arena = m.expressions.borrow_mut();
            if arena.request_field_names.is_none() && !arena.required_request_fields.contains(&key) {
                return Ok(Some(arena.apply(PureOp::RequestRead { encoding: expr::Encoding::Utf8, presence: true },
                    vec![key_value], Types::BOOL)));
            }
        }
        let value = crate::request_environment::value(m, &key);
        let present = crate::request_environment::presence(m, &key_value, &value);
        if name == "delete" {
            m.state.bind_env(key_value, Value::Nil, false);
        }
        return Ok(Some(m.resolve(
            if membership {
                &present
            } else {
                &value
            },
        )));
    }
    if let Value::Local(_) = receiver {
        let o = m.state.object(receiver)?;
        if o.kind == "Array" && name == "include?" {
            arity(args, 1)?;
            let data = o.data.clone();
            let class = o.class.clone();
            verify(m, &class, name, implicit)?;
            let mut result = Value::Bool(false);
            for value in data.into_iter().rev() {
                let value = m.materialize(&value)?;
                let owner = m.world.owner(&value, &m.state)?;
                verify(m, &owner, "==", false)?;
                if matches!((&value, &args[0]),
                    (Value::Symbol(_), Value::Symbol(_)) | (Value::Class(_), Value::Class(_)))
                {
                    if value == args[0] {
                        return Ok(Some(Value::Bool(true)));
                    }
                    continue;
                }
                if expr::types(&value) == Some(Types::BYTES) && matches!(&args[0], Value::Symbol(_))
                    && !crate::reflection::presence(&m.world, "Symbol", "to_str")?.0
                {
                    continue;
                }
                // The same Symbol equality as a direct == call. Literal
                // symbols do not have a dynamic expression type.
                let symbol = matches!(&value, Value::Symbol(_))
                    && expr::types(&args[0]).is_some_and(|ty| ty.contains(Types::SYMBOL));
                if !symbol && (expr::types(&value).is_none() || expr::types(&args[0]).is_none()) {
                    return Err("Array#include? equality needs scalar lowering".into());
                }
                let values = vec![value, args[0].clone()];
                let test = known_text_test(m, &PureOp::Equal, &values).unwrap_or_else(|| {
                    m.expressions.borrow_mut().apply(PureOp::Equal, values, Types::BOOL)
                });
                result = m
                    .expressions
                    .borrow_mut()
                    .select(test, Value::Bool(true), result)?;
            }
            return Ok(Some(result));
        }
    }
    if let Value::Local(id) = receiver {
        let o = m.state.object(receiver)?;
        if o.kind == "Hash" && o.class == "Hash" && o.site.is_empty() && o.pairs.is_empty()
            && !m.state.runtime_hashes.contains_key(id)
            && matches!(name, "key?" | "has_key?" | "include?" | "member?")
            && matches!(args, [key] if expr::types(key) == Some(Types::BYTES))
        {
            // A promoted Hash can retain an empty compile-time prefix.
            // Only an exact empty Hash proves a miss independently of
            // the String contents. Membership does not invoke default.
            verify(m, "Hash", name, implicit)?;
            verify(m, "String", "hash", false)?;
            verify(m, "String", "eql?", false)?;
            return Ok(Some(Value::Bool(false)));
        }
        if o.kind == "Hash"
            && matches!(name, "[]=" | "store")
            && matches!(args, [Value::Integer(_) | Value::Bool(_) | Value::Nil
                | Value::Symbol(_) | Value::Class(_), Value::Dynamic { .. }])
            && o.pairs.iter().all(|(key, _)| {
                matches!(key, Value::Symbol(_) | Value::Class(_))
                    || expr::types(key).is_some_and(|types| {
                        types.subset(Types(15)) && (!matches!(key, Value::Dynamic { .. })
                            || expr::types(&args[0]).is_none_or(|inserted| !types.contains(inserted)))
                    })
            })
        {
            let class = o.class.clone();
            verify(m, &class, name, implicit)?;
            let key_class = m.world.owner(&args[0], &m.state)?;
            verify(m, &key_class, "hash", false)?;
            verify(m, &key_class, "eql?", false)?;
            let (value, state) = crate::builtins::send(receiver, name, args, &m.state)?;
            m.state = state;
            return Ok(Some(value));
        }
        if o.kind == "Hash"
            && matches!(
                name,
                "[]" | "[]=" | "store" | "key?" | "has_key?" | "include?" | "member?"
                    | "delete" | "__delete"
            )
            && !args.is_empty()
        {
            // A frozen, ordered String can keep known bytes and encoding
            // even when the snapshot expression has no folded literal value.
            let expressions = m.expressions.clone();
            let literal_key = |value: &Value| {
                let arena = expressions.borrow();
                arena.literal_content(value).or_else(|| {
                    arena.literal_bytes(value).zip(arena.encoding(value))
                })
            };
            if let Some((key, encoding)) = literal_key(&args[0]) {
                let pairs = o.pairs.clone();
                let mut found = None;
                for (k, _) in pairs {
                    let k = m.materialize(&k)?;
                    let content = literal_key(&k);
                    if let Some((bytes, mode)) = content {
                        if bytes == key && (bytes.is_ascii() || mode == encoding) {
                            found = Some(k);
                            break;
                        }
                    } else if matches!(k, Value::Dynamic { .. } | Value::Saved(_)) {
                        return Err("Hash key equality not proven".into());
                    }
                }
                let mut normalized = args.to_vec();
                normalized[0] = if let Some(k) = found {
                    k
                } else if matches!(name, "[]=" | "store") {
                    let k = if crate::string_mutability::frozen(m, &args[0]) {
                        args[0].clone()
                    } else {
                        m.expressions.borrow_mut().fresh_copy(args[0].clone())
                    };
                    m.state.frozen_bytes.insert(k.clone());
                    k
                } else {
                    args[0].clone()
                };
                verify(m, "Hash", name, implicit)?;
                verify(m, "String", "hash", false)?;
                verify(m, "String", "eql?", false)?;
                // Compare against the materialized representatives while retaining key identity.
                let aliases = m.state.aliases.clone();
                m.state = m.state.update(receiver, |o| {
                    for (k, _) in &mut o.pairs {
                        if let Some(v) = aliases.get(k) {
                            *k = v.clone()
                        }
                    }
                })?;
                let (v, state) = crate::builtins::send(receiver, name, &normalized, &m.state)?;
                m.state = state;
                return Ok(Some(v));
            }
        }
    }
    if let Some(value) = crate::current_fiber::lookup(m, receiver, name, args, implicit)? {
        return Ok(Some(value));
    }
    if let Value::Saved(id) = receiver {
        if m.state.forbidden_saved_reads.contains(receiver) {
            return Err("recursive saved value needs an argument or state contract".into());
        }
        let object = m
            .world
            .objects
            .get(id)
            .ok_or("saved receiver missing")?
            .clone();
        if object["kind"] == "String" {
            let bytes = Value::Bytes(Rc::new(crate::value::unhex(
                object["bytes"].as_str().ok_or("saved String bytes")?,
            )?));
            if matches!(name, "bytesize" | "empty?") {
                verify(m, "String", name, implicit)?;
                let (v, state) = crate::builtins::send(&bytes, name, args, &m.state)?;
                m.state = state;
                return Ok(Some(v));
            }
            if matches!(name, "to_s" | "to_str") {
                arity(args, 0)?;
                verify(m, "String", name, implicit)?;
                return Ok(Some(receiver.clone()));
            }
            return Err("saved String operation needs encoding/identity analysis".into());
        }
    }
    if name == "+" && args == [Value::Nil] && expr::types(receiver) == Some(Types::BYTES) {
        return crate::native_error_messages::nil_string_add(m, implicit);
    }
    let is_dynamic = matches!(receiver, Value::Dynamic { .. })
        || args.iter().any(|a| matches!(a, Value::Dynamic { .. }));
    if !is_dynamic {
        if matches!(receiver, Value::Nil | Value::Bool(_)) && name == "to_s" {
            arity(args, 0)?;
            verify(m, receiver.class(), name, implicit)?;
            let v = m.expressions.borrow_mut().intern(
                Expr::Apply { op: PureOp::ToString, args: vec![receiver.clone()] },
                Types::BYTES,
            );
            return Ok(Some(v));
        }
        if let (Value::Integer(number), "to_s", []) = (receiver, name, args) {
            verify(m, "Integer", name, implicit)?;
            let value = m.expressions.borrow_mut().fresh(
                Expr::Encoded { value: Value::text(&number.to_string()), encoding: expr::Encoding::Ascii,
                    request_input: false },
                Types::BYTES,
            );
            return Ok(Some(value));
        }
        if matches!(name, "b" | "dup") && matches!(receiver, Value::Bytes(_)) {
            arity(args, 0)?;
            verify(m, "String", name, implicit)?;
            if name == "dup" {
                verify(m, "String", "initialize_dup", true)?;
                verify(m, "String", "initialize_copy", true)?;
                return Ok(Some(
                    m.expressions.borrow_mut().fresh_copy(receiver.clone()),
                ));
            }
            let mut arena = m.expressions.borrow_mut();
            let copy = arena.fresh_copy(receiver.clone());
            return Ok(Some(arena.encoded(
                copy,
                crate::expr::Encoding::Binary,
                Types::BYTES,
            )));
        }
        if let Value::Bytes(text) = receiver {
            let result = match name {
                "empty?" => {
                    arity(args, 0)?;
                    Some(Value::Bool(text.is_empty()))
                }
                "length" | "size" => {
                    arity(args, 0)?;
                    let text = std::str::from_utf8(text)
                        .map_err(|_| "literal character length needs valid UTF-8")?;
                    Some(Value::int(text.chars().count() as i64))
                }
                "start_with?" | "end_with?" | "include?" => {
                    arity(args, 1)?;
                    let Value::Bytes(other) = &args[0] else {
                        return Ok(None);
                    };
                    Some(Value::Bool(match name {
                        "start_with?" => text.starts_with(other),
                        "end_with?" => text.ends_with(other),
                        _ => {
                            other.is_empty() || (std::str::from_utf8(other).is_ok()
                                && text.windows(other.len()).any(|s| s == other.as_slice()))
                        }
                    }))
                }
                _ => None,
            };
            if result.is_some() {
                verify(m, "String", name, implicit)?
            }
            return Ok(result);
        }
        return Ok(None);
    }
    if let Value::Local(_) = receiver {
        let o = m.state.object(receiver)?;
        if o.kind == "Array"
            && (matches!(name, "push" | "<<")
                || name == "[]="
                    && matches!(args, [index, _]
                    if index.small().is_ok_and(|i| (0..o.data.len() as i64).contains(&i))))
        {
            return Ok(None);
        }
    }
    let rt = expr::types(receiver).ok_or("dynamic operation receiver type")?;
    if matches!(name, "nil?" | "!") && args.is_empty()
        && rt.contains(Types::ARRAY.union(Types::HASH).union(Types::INDIFFERENT_HASH).union(Types::QUERY_PARAMS))
    {
        for (domain, _, class) in m.world.runtime_classes.clone().iter() {
            if rt.contains(domain) {
                verify(m, class, name, implicit)?;
            }
        }
        let op = if name == "nil?" { PureOp::IsNil } else { PureOp::Not };
        return Ok(Some(m.expressions.borrow_mut().apply(op, vec![receiver.clone()], Types::BOOL)));
    }
    if let ("===" | "==" | "!=" | "eql?", Types::BYTES, [Value::Symbol(_)]) = (name, rt, args) {
        if !crate::reflection::presence(&m.world, "Symbol", "to_str")?.0 {
            verify(m, "String", name, implicit)?;
            if matches!(name, "===" | "!=") {
                verify(m, "String", "==", false)?;
            }
            return Ok(Some(Value::Bool(name == "!=")));
        }
    }
    // A scalar cannot equal a collection with no String conversion.
    // Check every possible method before folding the comparison.
    if let ("==" | "eql?" | "!=", [other]) = (name, args) {
        let collections = Types::ARRAY.union(Types::HASH).union(Types::QUERY_PARAMS).union(Types::INDIFFERENT_HASH);
        let types = match other {
            Value::Dynamic { types, .. } => *types,
            Value::Local(id) => match m.state.heap.get(id) {
                Some(o) if o.class == o.kind && o.site.is_empty() && o.class == "Array" => Types::ARRAY,
                Some(o) if o.class == o.kind && o.site.is_empty() && o.class == "Hash" => Types::HASH,
                _ => Types(0),
            },
            _ => Types(0),
        };
        if rt.0 != 0 && rt.subset(Types::OPTIONAL_BYTES.union(Types::BOOL))
            && types.0 != 0 && types.subset(collections)
        {
            for (domain, _, class) in m.world.runtime_classes.clone().iter() {
                if types.contains(domain) && crate::reflection::presence(&m.world, class, "to_str")?.0 {
                    return Ok(None);
                }
            }
            for (tag, class) in [(Types::NIL, "NilClass"), (Types::BYTES, "String"),
                (Types::BOOL, "TrueClass"), (Types::BOOL, "FalseClass")]
            {
                if !rt.contains(tag) { continue; }
                verify(m, class, name, implicit)?;
                if name == "!=" { verify(m, class, "==", false)?; }
            }
            return Ok(Some(Value::Bool(name == "!=")));
        }
    }
    // A String literal pattern can see either a String or a collection.
    // The scalar equality helper checks the tag before reading String data.
    if let ("===", Types::BYTES, [right @ Value::Dynamic { types, .. }]) = (name, rt, args) {
        let collections = Types::ARRAY.union(Types::HASH).union(Types::QUERY_PARAMS).union(Types::INDIFFERENT_HASH);
        if types.contains(collections) && types.subset(Types::OPTIONAL_BYTES.union(collections)) {
            for (domain, _, class) in m.world.runtime_classes.clone().iter() {
                if types.contains(domain) && collections.contains(domain)
                    && crate::reflection::presence(&m.world, class, "to_str")?.0
                {
                    return Ok(None);
                }
            }
            verify(m, "String", "===", implicit)?;
            verify(m, "String", "==", false)?;
            return Ok(Some(m.expressions.borrow_mut().apply(
                PureOp::Equal, vec![receiver.clone(), right.clone()], Types::BOOL,
            )));
        }
    }
    if rt.contains(Types::ARRAY.union(Types::HASH))
        || args
            .iter()
            .any(|v| expr::types(v).is_some_and(|t| t.contains(Types::ARRAY.union(Types::HASH))))
    {
        let domains: Vec<_> = args.iter().map(expr::types).collect();
        return Err(format!("runtime Array operation needs collection lowering: {rt:?}#{name}({domains:?})").into());
    }
    if rt == Types::BYTES && name == "slice!" && args == [Value::int(-1)] {
        for selector in ["slice!", "[]", "[]="] {
            verify(m, "String", selector, implicit)?;
        }
        crate::string_mutability::check_frozen(m, receiver)?;
        let mut arena = m.expressions.borrow_mut();
        let ascii_tail = |v: &Value| {
            arena
                .literal_bytes(v)
                .and_then(|b| b.last().copied())
                .is_some_and(|b| b.is_ascii())
        };
        let proven = ascii_tail(receiver)
            || m.state.assumptions.iter().any(|(test, result)| {
                let (Value::Dynamic { id, .. }, Value::Bool(true)) = (test, result) else {
                    return false;
                };
                matches!(&arena.nodes[id.0 as usize],
                Expr::Apply { op: PureOp::EndsWith, args }
                if &args[0] == receiver && ascii_tail(&args[1]))
            });
        if !proven {
            return Err("slice!(-1) requires a proved ASCII final character".into());
        }
        let size = arena.apply(PureOp::ByteSize, vec![receiver.clone()], Types::INT);
        let length = arena.apply(PureOp::Subtract, vec![size, Value::int(1)], Types::INT);
        let remaining = arena.apply(
            PureOp::Slice,
            vec![receiver.clone(), Value::int(0), length],
            Types::BYTES,
        );
        let removed = arena.apply(
            PureOp::Slice,
            vec![receiver.clone(), Value::int(-1), Value::int(1)],
            Types::BYTES,
        );
        drop(arena);
        m.replace_string_alias(receiver, remaining)?;
        return Ok(Some(removed));
    }
    if rt == Types::BYTES && matches!(name, "<<" | "concat") {
        arity(args, 1)?;
        verify(m, "String", name, implicit)?;
        verify(m, "String", "__core_string_mutable", true)?;
        verify(m, "String", "__core_string_add", true)?;
        crate::string_mutability::check_frozen(m, receiver)?;
        if expr::types(&args[0]) != Some(Types::BYTES) {
            return Err("String append requires a String".into());
        }
        if !crate::branch_facts::compatible_strings(m, receiver, &args[0]) {
            crate::string_join::check_concat(m, receiver, &args[0])?;
        }
        let mut arena = m.expressions.borrow_mut();
        let result = arena.apply(
            PureOp::Concat,
            vec![receiver.clone(), args[0].clone()],
            Types::BYTES,
        );
        drop(arena);
        m.replace_string_alias(receiver, result.clone())?;
        return Ok(Some(result));
    }
    if rt == Types::BYTES && name == "b" {
        arity(args, 0)?;
        verify(m, "String", name, implicit)?;
        let v = m.expressions.borrow_mut().fresh_copy(receiver.clone());
        return Ok(Some(m.expressions.borrow_mut().encoded(
            v,
            crate::expr::Encoding::Binary,
            Types::BYTES,
        )));
    }
    if rt == Types::BYTES && name == "dup" {
        arity(args, 0)?;
        verify(m, "String", name, implicit)?;
        verify(m, "String", "initialize_dup", true)?;
        verify(m, "String", "initialize_copy", true)?;
        return Ok(Some(m.expressions.borrow_mut().fresh_copy(receiver.clone())));
    }

    // A union method is replaced only if each possible Ruby owner has the same supported contract.
    for (t, owner) in [
        (Types::NIL, "NilClass"),
        (Types::BOOL, "TrueClass"),
        (Types::BOOL, "FalseClass"),
        (Types::INT, "Integer"),
        (Types::BYTES, "String"),
    ] {
        if rt.contains(t) {
            verify(m, owner, name, implicit)?
        }
    }
    let mut values = vec![receiver.clone()];
    values.extend_from_slice(args);
    let (op, result) = match name {
        "==="
            if rt == Types::BYTES
                && args.first().is_some_and(|v| {
                    expr::types(v).is_some_and(|ty| ty.subset(Types::OPTIONAL_BYTES))
                }) =>
        {
            arity(args, 1)?;
            verify(m, "String", "==", false)?;
            (PureOp::Equal, Types::BOOL)
        }
        "!=" if rt == Types::INT && args.len() == 1 && expr::types(&args[0]) == Some(Types::INT) => {
            verify(m, "Integer", "==", false)?;
            let equal = if let Some(value) = crate::numeric::send(m, receiver, "==", args, false)? { value }
                else { m.expressions.borrow_mut().apply(PureOp::Equal, values, Types::BOOL) };
            return Ok(Some(m.expressions.borrow_mut().apply(PureOp::Not, vec![equal], Types::BOOL)));
        }
        "===" if rt == Types::INT && args.len() == 1 && expr::types(&args[0]) == Some(Types::INT) => {
            verify(m, "Integer", "==", false)?;
            (PureOp::Equal, Types::BOOL)
        }
        // A reader can return either a number or its textual representation.
        // Use the tagged equality operation only after checking both != and
        // the == it dispatches to on every possible receiver.
        "!=" if rt.contains(Types::BYTES) && rt.subset(Types::BYTES.union(Types::INT))
            && args.first().is_some_and(|v| {
                expr::types(v).is_some_and(|ty| ty.subset(Types::OPTIONAL_BYTES.union(Types::INT)))
            }) =>
        {
            arity(args, 1)?;
            verify(m, "String", "==", false)?;
            if rt.contains(Types::INT) { verify(m, "Integer", "==", false)?; }
            if let Some(Value::Bool(same)) = known_text_test(m, &PureOp::Equal, &values) {
                return Ok(Some(Value::Bool(!same)));
            }
            let mut arena = m.expressions.borrow_mut();
            let equal = arena.apply(PureOp::Equal, values, Types::BOOL);
            return Ok(Some(arena.apply(PureOp::Not, vec![equal], Types::BOOL)));
        }
        "to_i" | "to_int" | "__to_int" if rt == Types::INT => {
            arity(args, 0)?;
            return Ok(Some(receiver.clone()));
        }
        "to_s" if rt != Types::BYTES => {
            arity(args, 0)?;
            (PureOp::ToString, Types::BYTES)
        }
        "to_str" | "to_s" if rt == Types::BYTES => {
            arity(args, 0)?;
            return Ok(Some(receiver.clone()));
        }
        "==" | "eql?" => {
            arity(args, 1)?;
            (PureOp::Equal, Types::BOOL)
        }
        "!" => {
            arity(args, 0)?;
            (PureOp::Not, Types::BOOL)
        }
        "nil?" => {
            arity(args, 0)?;
            (PureOp::IsNil, Types::BOOL)
        }
        "+" if rt == Types::BYTES => {
            arity(args, 1)?;
            if args[0] == Value::Nil {
                return crate::native_error_messages::nil_string_add(m, implicit);
            }
            if expr::types(&args[0]) != Some(Types::BYTES) {
                return Err("String addition needs nonnullable String".into());
            }
            if !crate::branch_facts::compatible_strings(m, receiver, &args[0]) {
                return Err("mixed non-ASCII String encoding needs an exception branch".into());
            }
            (PureOp::Concat, Types::BYTES)
        }
        "+" | "-" | "*" | "<" | "<=" | ">" | ">=" if rt == Types::INT => {
            arity(args, 1)?;
            if expr::types(&args[0]) != Some(Types::INT) {
                if name == "*" && expr::types(&args[0]) == Some(Types::BYTES) {
                    return Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text("can't convert String into Integer"))));
                }
                return Err("Integer operation needs Integer".into());
            }
            let op = match name {
                "+" => PureOp::Add,
                "-" => PureOp::Subtract,
                "*" => PureOp::Multiply,
                "<" => PureOp::Less,
                "<=" => PureOp::LessEqual,
                ">" => PureOp::Greater,
                _ => PureOp::GreaterEqual,
            };
            (
                op,
                if matches!(name, "<" | "<=" | ">" | ">=") {
                    Types::BOOL
                } else {
                    Types::INT
                },
            )
        }
        "bytesize" | "length" | "size" | "empty?" if rt == Types::BYTES => {
            arity(args, 0)?;
            (
                if name == "bytesize" {
                    PureOp::ByteSize
                } else if name == "empty?" {
                    PureOp::Empty
                } else {
                    if m.expressions.borrow().encoding(receiver)
                        == Some(crate::expr::Encoding::Binary)
                    {
                        PureOp::ByteSize
                    } else {
                        PureOp::CharacterLength
                    }
                },
                if name == "empty?" {
                    Types::BOOL
                } else {
                    Types::INT
                },
            )
        }
        "valid_encoding?" if rt == Types::BYTES => {
            arity(args, 0)?;
            for method in ["__core_string_binary?", "__core_string_ascii?", "__core_string_bytesize",
                           "__core_string_decode", "ascii_only?"] {
                verify(m, "String", method, true)?;
            }
            (PureOp::ValidEncoding, Types::BOOL)
        }
        "byteslice" if rt == Types::BYTES => {
            arity(args, 2)?;
            if args.iter().any(|v| expr::types(v) != Some(Types::INT)) {
                return Err("byteslice integer arguments".into());
            }
            (PureOp::Slice, Types::OPTIONAL_BYTES)
        }
        "start_with?" | "end_with?" | "include?" if rt == Types::BYTES => {
            arity(args, 1)?;
            if expr::types(&args[0]) != Some(Types::BYTES) {
                return Err("String comparison argument type".into());
            }
            (
                match name {
                    "start_with?" => PureOp::StartsWith,
                    "end_with?" => PureOp::EndsWith,
                    _ => PureOp::Include,
                },
                Types::BOOL,
            )
        }
        _ => return Err(format!("symbolic method not implemented: {rt:?}#{name}").into()),
    };
    if let Some(result) = known_text_test(m, &op, &values) {
        return Ok(Some(result));
    }
    if matches!(op, PureOp::CharacterLength | PureOp::ByteSize | PureOp::Empty)
        && expr::types(&values[0]) == Some(Types::BYTES)
    {
        if let Some(bytes) = crate::request_environment::known_ascii(m, &values[0]) {
            return Ok(Some(if matches!(op, PureOp::Empty) {
                Value::Bool(bytes.is_empty())
            } else {
                Value::int(bytes.len() as i64)
            }));
        }
    }
    let value = m.expressions.borrow_mut().apply(op, values, result);
    if op == PureOp::Include {
        verify(m, "String", "valid_encoding?", false)?;
        return crate::character_strings::checked_search(m, &args[0], value, Value::Bool(false));
    }
    Ok(Some(value))
}
