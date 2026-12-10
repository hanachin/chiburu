//! Wire layout for the VM's saved Time#strftime operation.
use crate::{builtins::Failure, host, machine::Machine, returning_boundary::VmPolicy, value::Value};
use serde_json::{json, Value as J};
use std::sync::OnceLock;

const MODULE: &str = "chiburu:vm-operation/time@0.1.0+typed-buffer-core-v2";
const OPERATION: &str = "strftime";

pub(crate) fn enabled() -> bool {
    VmPolicy::configured() == VmPolicy::Experiments
        && std::env::var_os("CHIBURU_VM_TIME_FORMAT").as_deref() == Some("1".as_ref())
}

pub fn contract(imports: &[(String, String)]) -> Option<&'static J> {
    imports.iter().any(|(module, name)| module == MODULE && name == OPERATION).then(operation)
}

fn operation() -> &'static J {
    static CATALOG: OnceLock<J> = OnceLock::new();
    CATALOG.get_or_init(|| json!({
        "module": MODULE, "interface": "vm-time", "name": OPERATION,
        "params": {"seconds":{"kind":"s64"}, "offset":{"kind":"s32"}, "separator":{"kind":"u32"}},
        "result": {"kind":"result","args":[{"kind":"string"},{"kind":"string"}]}
    }))
}

pub(crate) fn invoke(
    m: &mut Machine, seconds: Value, offset: Value, separator: u8, destination: usize,
) -> Result<host::Invocation, Failure> {
    let op = operation();
    let args = [seconds, offset, Value::int(i64::from(separator))];
    let mut input = Vec::new();
    for ((_, schema), value) in op["params"].as_object().unwrap().iter().zip(&args) {
        host::argument(m, schema, value, &mut input)?;
    }
    host::invocation(m, "Time", op, input, destination)
}
