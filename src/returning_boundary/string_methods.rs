use crate::wasm_commands::Code;
use crate::{admission::Contracts, flow::{Instruction, Record}, opcode::Opcode::*, world::World};
use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
enum Body {
    Receiver,
    ByteSize,
    Empty,
    GetByte,
}

impl Body {
    fn arity(&self) -> usize {
        usize::from(matches!(self, Self::GetByte))
    }
}

#[derive(Serialize)]
pub(super) struct Method {
    irep: u32,
    selector: String,
    body: Body,
    arity: usize,
}

fn forwards_integer_index(tail: &[Instruction], symbols: &[String]) -> bool {
    let [copy, convert, read, result] = tail else { return false };
    let [register, symbol, 1] = *read.args else { return false };
    let [argument, to_int] = *convert.args else { return false };
    read.op == SendSelf && read.core_operation.as_deref() == Some("__core_string_byte") &&
        usize::try_from(symbol).ok().and_then(|i| symbols.get(i)).is_some() &&
        convert.op == SendZero && convert.core_operation.is_none() &&
        usize::try_from(to_int).ok().and_then(|i| symbols.get(i)).is_some_and(|name| name == "__to_int") &&
        register.checked_add(1) == Some(argument) && copy.op == Move && *copy.args == [argument, 1] &&
        copy.core_operation.is_none() && result.op == Return && *result.args == [register] &&
        result.core_operation.is_none()
}

/// Select a body only after the open-dispatch and exact core body checks.
/// Native operation metadata pins the implicit send to its intrinsic.
pub(super) fn select(world: &mut World, contracts: &mut Contracts) -> Vec<Method> {
    let exact_integer = contracts.intrinsic(world, "Integer", "__to_int", false).is_ok();
    world.snapshot["core_methods"].as_object().into_iter().flatten()
        .filter_map(|(entry, value)| {
            let selector = entry.strip_prefix("String#")?;
            let irep = u32::try_from(value.as_u64()?).ok()?;
            let record = world.records.get(&u64::from(irep))?;
            let record: Record = serde_json::from_value((**record).clone()).ok()?;
            if !record.children.is_empty() || !record.catch_handlers.is_empty() ||
                record.instructions.iter().any(|ins| ins.core_fixed.is_some() || ins.aot_jump_target.is_some()) {
                return None;
            }
            let (entry_ins, tail) = record.instructions.split_first()?;
            if entry_ins.op != Enter || entry_ins.core_operation.is_some() {
                return None;
            }
            let body = match (&*entry_ins.args, tail) {
                ([arity], tail) if *arity == (1 << 18) && exact_integer &&
                    forwards_integer_index(tail, &record.symbols) => Body::GetByte,
                ([0], [result]) if result.op == ReturnSelf && result.args.is_empty() && result.core_operation.is_none() => {
                    Body::Receiver
                }
                ([0], [send, result]) if send.op == SendSelfZero && result.op == Return &&
                    send.args.len() == 2 && &*result.args == [send.args[0]] && result.core_operation.is_none() => {
                    match send.core_operation.as_deref()? {
                        "__core_string_bytesize" => Body::ByteSize,
                        "__core_string_empty" => Body::Empty,
                        _ => return None,
                    }
                }
                _ => return None,
            };
            contracts.source_entry(world, u64::from(irep), entry).ok()?;
            Some(Method { irep, selector: selector.into(), arity: body.arity(), body })
        })
        .collect()
}

#[chiburu_wasm_templates::lower]
pub(super) fn emit(methods: &[Method]) -> Code {
    if methods.is_empty() {
        return Code::new();
    }
    let mut wat = Code::from(
        "(func (export \"__chiburu_aot_string_method\") (param $irep i32) (param $bytes i32)
          (param $data i32) (param $argument i64) (result i32 i32)\n",
    );
    for method in methods {
        // The result is a kind and an unboxed payload. A returned receiver is
        // reconstructed as the original VM reference, including its identity.
        let (kind, value) = match method.body {
            Body::Receiver => (1, "(i32.const 0)"),
            Body::ByteSize => (2, "(local.get $bytes)"),
            Body::Empty => (3, "(i32.eqz (local.get $bytes))"),
            Body::GetByte => {
                // Keep the signed Ruby Integer at i64 width until after checking
                // the bounds. A negative index is relative to the byte length.
                writeln!(wat, "(if (i32.eq (local.get $irep) (i32.const {})) (then
                  (if (i64.lt_s (local.get $argument) (i64.const 0))
                    (then (local.set $argument (i64.add (local.get $argument) (i64.extend_i32_u (local.get $bytes))))))
                  (if (i64.ge_u (local.get $argument) (i64.extend_i32_u (local.get $bytes)))
                    (then (return (i32.const 4) (i32.const 0))))
                  (if (i32.eqz (call $returning_slice (local.get $data) (local.get $bytes)))
                    (then (return (i32.const 0) (i32.const 0))))
                  (return (i32.const 2)
                    (i32.load8_u (i32.add (local.get $data) (i32.wrap_i64 (local.get $argument)))))))",
                    method.irep).unwrap();
                continue;
            }
        };
        writeln!(wat, "(if (i32.eq (local.get $irep) (i32.const {})) (then (return (i32.const {kind}) {value})))",
            method.irep).unwrap();
    }
    wat.push_str("(i32.const 0) (i32.const 0))\n");
    wat
}
