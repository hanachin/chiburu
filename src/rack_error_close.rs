//! Admit the optional Rack Errors#close extension without widening the adapter.
use crate::{flow::Record, opcode::Opcode::*, world::World};
use serde::Deserialize;
use serde_json::Value as J;

pub(crate) fn validate(world: &mut World, rid: &J) -> Result<(), String> {
    const OWNER: &str = "Host::Rack::Errors";
    const KEY: &str = "Host::Rack::Errors#close";
    let rid = rid.as_u64().ok_or("Rack Errors#close method id")?;
    let raw = world.records.get(&rid).ok_or("Rack Errors#close body")?;
    let record = Record::deserialize(raw.as_ref()).map_err(|e| e.to_string())?;
    let nil_return = match record.instructions.as_slice() {
        [enter, nil, ret] => {
            enter.op == Enter
                && enter.args.as_ref() == [0]
                && nil.op == LoadNil
                && ret.op == Return
                && nil.args == ret.args
                && matches!(nil.args.as_ref(), [slot] if *slot >= 1 && *slot < record.nregs as i64)
        }
        [enter, ret] => {
            enter.op == Enter
                && enter.args.as_ref() == [0]
                && ret.op == ReturnNil
                && ret.args.is_empty()
        }
        _ => false,
    };
    if !nil_return
        || !record.children.is_empty()
        || !record.catch_handlers.is_empty()
        || !record.pool.is_empty()
        || !record.symbols.is_empty()
        || world.snapshot["method_visibility"][KEY]
            .as_str()
            .unwrap_or("public")
            != "public"
    {
        return Err("Rack Errors#close must return nil without effects".into());
    }
    let Some((actual, closure, entry)) = world.lookup(OWNER, "close", true, false, false, None)?
    else {
        return Err("Rack Errors#close dispatch missing".into());
    };
    if actual != rid || !closure.is_null() || entry != KEY {
        return Err("Rack Errors#close dispatch changed".into());
    }
    Ok(())
}
