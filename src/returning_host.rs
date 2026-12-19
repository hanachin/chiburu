//! Typed calls from the full AOT graph into a saved Ruby operation.
use crate::{
    builtins::Failure, expr::{self, Encoding, Types}, host, machine::{Machine, Step},
    returning_boundary::VmPolicy, value::Value,
};
use serde_json::{json, Value as J};
use std::sync::OnceLock;

const MODULE: &str = "chiburu:returning/string@0.1.0+typed-buffer-core-v2";
const OPERATION: &str = "swapcase";

pub fn string_contract(imports: &[(String, String)]) -> Option<&'static J> {
    imports.iter().any(|(module, name)| module == MODULE && name == OPERATION).then(operation)
}

fn operation() -> &'static J {
    static CATALOG: OnceLock<J> = OnceLock::new();
    CATALOG.get_or_init(|| json!({
        "module": MODULE, "interface": "returning-string", "name": OPERATION,
        "params": {"input":{"kind":"list","args":[{"kind":"u8"}]}, "encoding":{"kind":"u32"}},
        "result": {"kind":"result","args":[{"kind":"record","fields":{
            "valid":{"kind":"bool"},"output":{"kind":"list","args":[{"kind":"u8"}]}
        }},{"kind":"string"}]}
    }))
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str,
    args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if !m.building_graph() || owner != "String" || name != OPERATION || !args.is_empty()
        || expr::types(receiver) != Some(Types::BYTES)
        || VmPolicy::configured() != VmPolicy::Experiments
        || std::env::var_os("CHIBURU_RETURNING_STRING").as_deref() != Some("1".as_ref())
    {
        return Ok(None);
    }
    let (wire_mode, mode) = match m.expressions.borrow().encoding(receiver) {
        Some(Encoding::Utf8) => (0, Encoding::Utf8),
        Some(Encoding::Binary) => (4, Encoding::Binary),
        _ => return Ok(None),
    };
    let Some(contracts) = &mut m.contracts else { return Ok(None); };
    // The fixed helper initializes two flags and iterates an empty argument
    // Array before applying case conversion. Check the calls it still makes.
    for (class, selector, implicit) in [
        ("String", name, implicit), ("Array", "length", false), ("Array", "each", false),
        ("Integer", ">", false), ("Integer", "+", false),
    ] {
        if contracts.intrinsic(&mut m.world, class, selector, implicit).is_err() {
            return Ok(None);
        }
    }
    let op = operation();
    let mut input = Vec::new();
    host::argument(m, &op["params"]["input"], receiver, &mut input)?;
    host::argument(m, &op["params"]["encoding"], &Value::int(wire_mode), &mut input)?;
    let mut call = host::invocation(m, "String", op, input, destination)?;
    let [valid, output] = &call.outputs[..] else {
        return Err("returning String operation result schema changed".into());
    };
    call.result = m.expressions.borrow_mut().encoded(output.value.clone(), mode, Types::BYTES);
    if mode == Encoding::Utf8 {
        call.continue_with = Some(Box::new(host::ContinueWith::ArgumentError {
            valid: valid.value.clone(),
            message: Value::text("input string invalid"),
        }));
    }
    Ok(Some(Step::Host(call)))
}
