//! Skip the pinned Regexp search prefix when a String starts at position zero.
use crate::{
    expr::{self, Types},
    flow::Record,
    machine::{Call, Machine},
    opcode::Opcode,
    value::Value,
};

pub(crate) fn zero_offset(m: &mut Machine, call: &Call, record: &Record) -> bool {
    let subject = match call.args.as_slice() {
        [subject] => subject,
        [subject, offset] if *offset == Value::int(0) => subject,
        _ => return false,
    };
    if !m.rack_resources
        || call.entry.as_deref() != Some("Regexp#__search")
        || call.block != Value::Nil
        || call.closure != Value::Nil
        || !call.keywords.is_empty()
        || record.nregs < 5
        || expr::types(subject) != Some(Types::BYTES)
        || record.instructions.get(54).is_none_or(|instruction| {
            instruction.pc != 164 || instruction.op != Opcode::GetConstant
        })
        || m.world.snapshot["core_methods"]["Regexp#__search"].as_u64() != Some(record.id)
    {
        return false;
    }
    let Some(contracts) = m.contracts.as_mut() else {
        return false;
    };
    if contracts
        .intrinsic(&mut m.world, "Regexp", "__search", true)
        .is_err()
    {
        return false;
    }
    for name in ["Symbol", "String", "Integer"] {
        if m.world.resolve_constant(record.id, name, None) != Ok(Value::Class(name.into())) {
            return false;
        }
    }
    // These calls determine the taken prefix and compute bytesize(string[0, 0]).
    for (owner, selector) in [
        ("String", "nil?"),
        ("String", "is_a?"),
        ("Integer", "is_a?"),
        ("Integer", "<"),
        ("Integer", ">"),
        ("String", "length"),
        ("String", "[]"),
        ("String", "bytesize"),
    ] {
        if contracts
            .intrinsic(&mut m.world, owner, selector, false)
            .is_err()
        {
            return false;
        }
    }
    true
}
