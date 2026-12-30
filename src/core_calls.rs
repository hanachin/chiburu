//! Source-validated fixed calls and linked core operations.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, Types},
    flow::{FixedCoreCall, Record},
    machine::{Call, Machine, Step},
    opcode::Opcode,
    value::Value,
};
use num_traits::ToPrimitive;
use std::rc::Rc;

pub(crate) enum Link {
    Fixed(Rc<FixedCoreCall>),
    Primitive(Rc<str>),
}

pub(crate) fn validate(record: &Record) -> Result<(), String> {
    for ins in &record.instructions {
        if ins.core_fixed.is_none() && ins.core_operation.is_none() {
            continue;
        }
        if ins.core_fixed.is_some() && ins.core_operation.is_some()
            || !matches!(
                ins.op,
                Opcode::Send
                    | Opcode::SendZero
                    | Opcode::SendBlock
                    | Opcode::SendSelf
                    | Opcode::SendSelfZero
                    | Opcode::SendSelfBlock
            )
        {
            return Err(format!(
                "invalid core call link at {}:{}",
                record.id, ins.pc
            ));
        }
    }
    Ok(())
}

pub(crate) fn send(
    m: &mut Machine,
    link: Link,
    receiver: Value,
    name: &str,
    args: Vec<Value>,
    block: Value,
    keywords: Vec<(Value, Value)>,
    destination: usize,
) -> Result<Step, Failure> {
    let caller = m.stack.last().ok_or("core call caller missing")?;
    let contracts = m
        .contracts
        .as_mut()
        .ok_or("core call requires a baseline")?;
    contracts.linked_body(&m.world, caller.record.id, caller.entry.as_deref())?;
    if block != Value::Nil || !keywords.is_empty() {
        return Err("linked core call channel".into());
    }
    match link {
        Link::Fixed(target) => {
            if target.name.as_ref() != name {
                return Err("fixed core selector changed".into());
            }
            contracts.fixed_target(&m.world, &target)?;
            let receiver = m.materialize(&receiver)?;
            if expr::types(&receiver) == Some(Types::OPTIONAL_BYTES) {
                return Ok(Step::Refine {
                    value: receiver,
                    nil_test: true,
                });
            }
            let class = m.world.owner(&receiver, &m.state)?;
            if !m
                .world
                .ancestors(&class)?
                .iter()
                .any(|owner| owner == target.owner.as_ref())
            {
                return Err(Failure::Ruby(Value::error("TypeError")));
            }
            Ok(Step::Call(Call {
                rid: target.id,
                receiver,
                args,
                closure: Value::Nil,
                block: Value::Nil,
                entry: Some(format!("{}#{}", target.owner, target.name)),
                keywords,
                destination,
            }))
        }
        Link::Primitive(operation) => primitive(m, &operation, receiver, args, destination),
    }
}

fn primitive(
    m: &mut Machine,
    operation: &str,
    receiver: Value,
    args: Vec<Value>,
    destination: usize,
) -> Result<Step, Failure> {
    if operation == "__core_range_initialize" {
        return crate::ranges::initialize(m, &receiver, &args, destination);
    }
    let selector = match operation {
        "__core_nil" => "nil?",
        "__core_type" => "is_a?",
        "__core_identity" => "equal?",
        "__core_frozen" => "frozen?",
        "__core_block_given" => "block_given?",
        "__core_array_length" | "__core_string_length" => "length",
        "__core_array_get" | "__core_hash_get" | "__core_string_char_slice" => "[]",
        "__core_array_set" | "__core_hash_set" => "[]=",
        "__core_array_push" => "<<",
        "__core_array_replace" => "replace",
        "__core_array_join" => "join",
        "__core_hash_size" => "size",
        "__core_hash_keys" => "keys",
        "__core_hash_has_key" => "has_key?",
        "__core_string_bytesize" => "bytesize",
        "__core_string_empty" => "empty?",
        "__core_string_add" => "+",
        "__core_range_begin" => "begin",
        "__core_range_end" => "end",
        "__core_range_exclude" => "exclude_end?",
        "__core_symbol_text" => "__symbol_text",
        "__core_hash_delete" => "__delete",
        "__core_string_binary_copy" => "b",
        _ => return string_primitive(m, operation, receiver, &args, destination),
    };
    if let Value::Dynamic { types, .. } = &receiver {
        for (domain, _, owner) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) {
                crate::dynamic::verify(m, owner, selector, true)?;
            }
        }
    } else {
        let owner = m.world.owner(&receiver, &m.state)?;
        crate::dynamic::verify(m, &owner, selector, true)?;
    }
    m.call(
        receiver,
        selector,
        args,
        Value::Nil,
        true,
        vec![],
        destination,
    )
}

fn string_primitive(
    m: &mut Machine,
    operation: &str,
    receiver: Value,
    args: &[Value],
    destination: usize,
) -> Result<Step, Failure> {
    use crate::string_encoding;
    use crate::string_mutability;

    if matches!(operation, "__core_string_utf8_chr" | "__core_string_chr") {
        let [Value::Integer(code)] = args else {
            return Err("internal String character requires a constant Integer".into());
        };
        let character = if operation == "__core_string_chr" {
            let byte = (code & num_bigint::BigInt::from(255)).to_u8().ok_or("invalid String byte")?;
            Value::Bytes(vec![byte].into())
        } else {
            let ch = code.to_u32().and_then(char::from_u32).ok_or("invalid UTF-8 codepoint")?;
            Value::text(&ch.to_string())
        };
        let value = m.expressions.borrow_mut().fresh_copy(character);
        return returned(m, value, destination);
    }
    if operation == "__core_string_byte" {
        return crate::core_bytes::primitive(m, &receiver, args, destination);
    }
    if !matches!(
        operation,
        "__core_string_codepoint"
            | "__core_string_decode"
            | "__core_string_slice"
            | "__core_string_setbyte"
            | "__core_string_mutable"
            | "__core_string_force_encoding"
            | "__core_string_binary?"
            | "__core_string_ascii?"
            | "__core_string_replace"
            | "__core_string_split_regexp"
            | "__core_regexp_options"
            | "__core_string_succ_info"
    ) {
        return Err(format!("unsupported internal core operation: {operation}").into());
    }
    let receiver = m.materialize(&receiver)?;
    if expr::types(&receiver) == Some(Types::OPTIONAL_BYTES) {
        return Ok(Step::Refine {
            value: receiver,
            nil_test: true,
        });
    }
    if expr::types(&receiver) != Some(Types::BYTES) {
        return Err(Failure::Ruby(Value::error(match operation {
            "__core_string_mutable" | "__core_string_force_encoding" if receiver == Value::Nil => {
                "NoMethodError"
            }
            _ => "TypeError",
        })));
    }
    let value = match (operation, args) {
        // mrbc passes the literal modifiers of an interpolated regexp as
        // a separate String. Its source can still depend on runtime input.
        ("__core_regexp_options", []) => {
            let bytes = m.expressions.borrow().literal_bytes(&receiver)
                .ok_or("Regexp modifier string must be known at compile time")?;
            let mut flags = 0;
            for byte in bytes {
                flags |= match byte {
                    b'i' => 1,
                    b'x' => 2,
                    b'm' => 4,
                    unknown => {
                        let name = if unknown.is_ascii() { char::from(unknown).to_string() }
                            else { format!("\\x{unknown:02X}") };
                        return Err(Failure::Ruby(Value::error_with_message(
                            "ArgumentError", Value::text(&format!("unknown regexp option: {name}")),
                        )));
                    }
                };
            }
            Value::int(flags)
        }
        ("__core_string_slice", [start, length])
            if [start, length].iter().all(|value| expr::types(value) == Some(Types::INT)) =>
        {
            let types = if start.small() == Ok(0) && length.small().is_ok_and(|length| length >= 0) {
                Types::BYTES
            } else {
                Types::OPTIONAL_BYTES
            };
            m.expressions.borrow_mut().apply(expr::PureOp::Slice,
                vec![receiver, start.clone(), length.clone()], types)
        }
        ("__core_string_decode", [Value::Integer(offset)]) => {
            let (bytes, encoding) = m.expressions.borrow().literal_content(&receiver)
                .ok_or("core String decode needs known bytes")?;
            let (code, width) = offset.to_usize().and_then(|offset| bytes.get(offset..))
                .map_or((-1, 0), |tail| crate::string_units::decode_strict(tail, encoding));
            let (value, state) = m.state.allocate("Array", "Array", Default::default(),
                vec![Value::int(code), Value::int(width)]);
            m.state = state;
            value
        }
        ("__core_string_setbyte", _) => {
            return crate::string_edits::setbyte(m, &receiver, args, destination)?
                .ok_or("linked String setbyte needs Integer arguments".into());
        }
        ("__core_string_succ_info", [Value::Integer(code)]) => {
            let code = code.to_i64().filter(|code| (0..=0x10ffff).contains(code))
                .ok_or("invalid String successor codepoint")?;
            let mode = m.expressions.borrow().encoding(&receiver)
                .ok_or("String successor needs a known encoding")?;
            let (alnum, next, carry) = crate::string_transforms::successor_info(code, mode);
            let values = vec![Value::Bool(alnum), Value::int(next), carry.map_or(Value::Nil, Value::int)];
            let (result, state) = m.state.allocate("Array", "Array", Default::default(), values);
            m.state = state;
            result
        }
        ("__core_string_codepoint", [Value::Integer(index)]) => {
            let (bytes, encoding) = m
                .expressions
                .borrow()
                .literal_content(&receiver)
                .ok_or("core codepoint requires constant String bytes")?;
            let index = index.to_usize();
            let code = match encoding {
                Encoding::Utf8 => {
                    let text = std::str::from_utf8(&bytes)
                        .map_err(|_| "constant codepoint requires valid UTF-8")?;
                    index
                        .and_then(|index| text.chars().nth(index))
                        .map(u32::from)
                }
                Encoding::Ascii | Encoding::Binary => {
                    if encoding == Encoding::Ascii && !bytes.is_ascii() {
                        return Err("constant codepoint requires valid US-ASCII".into());
                    }
                    index
                        .and_then(|index| bytes.get(index))
                        .copied()
                        .map(u32::from)
                }
            };
            code.map_or(Value::Nil, |code| Value::int(i64::from(code)))
        }
        ("__core_string_mutable", []) => {
            string_mutability::check_frozen(m, &receiver)?;
            receiver
        }
        ("__core_string_force_encoding", [mode]) => {
            string_mutability::check_frozen(m, &receiver)?;
            let mode = match mode {
                Value::Bool(false) => Encoding::Utf8,
                Value::Bool(true) => Encoding::Binary,
                Value::Integer(value) if value == &2.into() => Encoding::Ascii,
                _ => return Err("internal String encoding mode is not finite".into()),
            };
            let (value, action) = string_mutability::change(m, &receiver, mode)?;
            return crate::string_replace::finish(m, value, action, destination)?
                .ok_or("linked String encoding continuation".into());
        }
        ("__core_string_binary?" | "__core_string_ascii?", []) => string_encoding::is_encoding(
            m,
            &receiver,
            if operation == "__core_string_binary?" {
                Encoding::Binary
            } else {
                Encoding::Ascii
            },
        ),
        ("__core_string_replace", [source]) => {
            let source = m.materialize(source)?;
            if expr::types(&source) == Some(Types::OPTIONAL_BYTES) {
                return Ok(Step::Refine {
                    value: source,
                    nil_test: true,
                });
            }
            let (value, action) = crate::string_replace::apply(m, &receiver, &source)?;
            return crate::string_replace::finish(m, value, action, destination)?
                .ok_or("linked String replace continuation".into());
        }
        ("__core_string_split_regexp", _) => {
            return crate::regexp_split::send(m, &receiver, args, &Value::Nil, true, destination)?
                .ok_or("internal Regexp split requires a represented Regexp".into());
        }
        _ => return Err(format!("invalid internal core arguments: {operation}").into()),
    };
    returned(m, value, destination)
}



fn returned(m: &mut Machine, value: Value, destination: usize) -> Result<Step, Failure> {
    crate::arrays::returning(m, value, destination)?.ok_or("linked core continuation".into())
}
