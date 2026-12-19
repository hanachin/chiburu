//! Bind the operands of a Hash delegation from an initialized key table or
//! a proved unchanged callback key. Only a verified built-in Hash target
//! can bypass the frame that normally executes `super`.
use crate::{flow::{Flow, Record}, machine::{Call, Machine}, opcode::Opcode::*, value::Value};
use std::{cell::OnceCell, rc::Rc};

#[derive(Clone, Debug)]
pub(crate) struct Prefix {
    pc: usize,
    key_slot: usize,
    key: Lookup,
}

#[derive(Clone, Debug)]
enum Lookup {
    Table(String),
    Method(String),
}

fn plain(record: &Record) -> bool {
    record.catch_handlers.is_empty() && record.children.is_empty()
        && record.instructions.iter().all(|row|
            row.aot_jump_target.is_none() && row.core_operation.is_none() && row.core_fixed.is_none())
}

fn symbol(record: &Record, index: i64) -> Option<&str> {
    record.symbols.get(usize::try_from(index).ok()?).map(String::as_str)
}

fn lookup(record: &Record, start: usize, dest: i64) -> Option<&str> {
    let [table, copy, send, branch] = record.instructions.get(start..start + 4)? else { return None };
    let ([slot, name], [base, selector, 1]) = (table.args.as_ref(), send.args.as_ref()) else { return None };
    (table.op == GetConstant && *slot == dest && copy.op == Move && copy.args.as_ref() == [dest + 1, 1]
        && send.op == Send && *base == dest && symbol(record, *selector)? == "[]"
        && branch.op == JumpIf && branch.args.len() == 2 && branch.args[0] == dest)
        .then_some(symbol(record, *name)?)
}

impl Prefix {
    fn decode(record: &Record, flow: &Flow) -> Option<Self> {
        if !plain(record) || !flow.valid || !(5..=24).contains(&record.instructions.len()) { return None; }
        let [enter, middle @ .., delegate, ret] = record.instructions.as_slice() else { return None };
        let [result, arity @ (1 | 2)] = delegate.args.as_ref() else { return None };
        let key_slot = *result + 1;
        if enter.op != Enter || enter.args.as_ref() != [*arity << 18] || delegate.op != Super
            || ret.op != Return || ret.args.as_ref() != [*result] || *result <= *arity + 1
            || usize::try_from(key_slot + *arity).ok()? >= record.nregs { return None; }
        let key = if *arity == 1 {
            let [copy, normalize, block] = middle else { return None };
            let [dest, name, 1] = normalize.args.as_ref() else { return None };
            if copy.op != Move || copy.args.as_ref() != [key_slot + 1, 1]
                || normalize.op != SendSelf || *dest != key_slot
                || block.op != Move || block.args.as_ref() != [key_slot + 1, 2] { return None; }
            Lookup::Method(symbol(record, *name)?.into())
        } else {
            let table = lookup(record, 1, key_slot)?;
            let [.., value, block] = middle else { return None };
            if flow.targets[4] != Some(record.instructions.len() - 4) || middle.len() < 6
                || value.op != Move || value.args.as_ref() != [key_slot + 1, 2]
                || block.op != Move || block.args.as_ref() != [key_slot + 2, 3] { return None; }
            Lookup::Table(table.into())
        };
        Some(Self { pc: record.instructions.len() - 2, key_slot: key_slot as usize, key })
    }
}

#[derive(Clone, Debug)]
pub(crate) struct Normalizer {
    table: String,
    guard: Option<(&'static str, String)>,
}

fn decode_normalizer(record: &Record) -> Option<Normalizer> {
    if !plain(record) || !(6..=24).contains(&record.instructions.len())
        || record.instructions[0].op != Enter || record.instructions[0].args.as_ref() != [1 << 18] {
        return None;
    }
    let slot = *record.instructions[1].args.first()?;
    let slot_usize = usize::try_from(slot).ok()?;
    if slot <= 2 || slot_usize + 1 >= record.nregs { return None; }
    let (start, guard) = if record.instructions[1].op == GetConstant {
        (1, None)
    } else {
        let [copy, constant, class_test, miss] = record.instructions.get(1..5)? else { return None };
        let ([target, class_index], [dest, selector, 1]) = (constant.args.as_ref(), class_test.args.as_ref()) else { return None };
        if copy.op != Move || copy.args.as_ref() != [slot, 1]
            || constant.op != GetConstant || *target != slot + 1 || *dest != slot || class_test.op != Send
            || miss.op != JumpNot || miss.args.len() != 2 || miss.args[0] != slot { return None; }
        let selector = match symbol(record, *selector)? {
            "is_a?" => "is_a?",
            "kind_of?" => "kind_of?",
            _ => return None,
        };
        (5, Some((selector, symbol(record, *class_index)?.into())))
    };
    let table = lookup(record, start, slot)?.into();
    let flow = Flow::decode(record);
    if !flow.valid { return None; }
    let branch = start + 3;
    let hit = flow.targets[branch]?;
    if hit <= branch { return None; }
    let hit = if record.instructions[hit].op == Jump {
        flow.targets[hit].filter(|target| *target > hit)?
    } else { hit };
    let ret = &record.instructions[hit];
    if ret.op != Return || ret.args.as_ref() != [slot] { return None; }
    Some(Normalizer { table, guard })
}

fn normalizer(m: &mut Machine, class: &str, name: &str, key: &Value) -> Option<Value> {
    let (rid, closure, entry) = m.world.lookup(class, name, true, true, false, None).ok()??;
    if !closure.is_null() || m.world.snapshot["core_methods"][entry].as_u64() == Some(rid) { return None; }
    let record = m.records.get(&rid)?;
    let proof = m.pure_summaries.borrow_mut().hash_key_normalizers.entry(rid)
        .or_insert_with(|| decode_normalizer(record).map(Rc::new)).clone()?;
    if let Some((selector, name)) = &proof.guard {
        let target = m.world.resolve_constant(rid, name, None).ok()?;
        if !matches!(target, Value::Class(_))
            || crate::dynamic::builtin_kind_of(m, key, selector, &target) != Some(Value::Bool(true)) { return None; }
    }
    lookup_hit(m, rid, &proof.table, key)
}

fn callback_identity(m: &mut Machine, receiver: &Value, name: &str, key: &Value) -> Option<Value> {
    let class = m.world.owner(receiver, &m.state).ok()?;
    let (rid, closure, entry) = m.world.lookup(&class, name, true, true, false, None).ok()??;
    if !closure.is_null() || m.world.snapshot["core_methods"][&entry].as_u64() == Some(rid) { return None; }
    crate::call_prefix::guarded_result(m, &Call {
        rid, receiver: receiver.clone(), args: vec![key.clone()], block: Value::Nil,
        closure: Value::Nil, entry: Some(entry), keywords: vec![], destination: 0,
    })
}

fn lookup_hit(m: &mut Machine, record: u64, name: &str, key: &Value) -> Option<Value> {
    let table = m.world.resolve_constant(record, name, None).ok()?;
    let value = m.saved_hash_lookup(&table, key, false).ok()??;
    (value.truth_known() == Some(true)).then_some(value)
}

/// Keep the source frame when the superclass could invoke a callback or
/// raise on a write. In particular, a Hash default can observe its caller.
pub(crate) fn direct_receiver(m: &Machine, receiver: &Value, selector: &str) -> bool {
    let Value::Local(id) = receiver else { return false };
    let Some(object) = m.state.heap.get(id) else { return false };
    if object.kind != "Hash" || m.iterator_append_target.is_some() || m.hash_callback
        || crate::hash_keys::custom(object) || object.default != Value::Nil
    { return false; }
    let storage = m.state.runtime_hashes.get(id);
    selector == "[]" || (selector != "delete" || storage.is_some())
        && crate::runtime_hashes::mutable(m, receiver).is_ok()
        && storage.is_none_or(|hash| crate::runtime_hashes::check_frozen(m, hash, "Hash").is_ok())
}

/// Prove the *entire* delegation for a lookup in a partially evaluated
/// method. Unlike apply(), this skips the super send, so verify the method
/// owner, original selector (including aliases) and built-in implementation.
/// A miss, an extra ancestor or a user hook leaves the source call intact.
pub(crate) fn access_key(m: &mut Machine, class: &str, selector: &str, key: &Value) -> Option<Value> {
    if m.native_frame.is_some() || !crate::projection_reads::dependencies::stable_dispatch(m)
        || crate::expr::types(key) != Some(crate::expr::Types::BYTES)
    {
        return None;
    }
    let (rid, closure, entry) = m.world.lookup(class, selector, false, true, false, None).ok()??;
    let (owner, name) = entry.split_once('#')?;
    let definition = m.world.snapshot["method_definition_names"][&entry].as_str().unwrap_or(name);
    if !closure.is_null() || owner != class || definition != selector { return None; }
    let record = m.records.get(&rid)?.clone();
    let flow = m.flow_for(&record);
    let prefix = flow.hash_delegate_prefix.get_or_init(|| Prefix::decode(&record, &flow)).as_ref()?;
    let chain = m.world.ancestor_chain(class).ok()?;
    let rest = chain.get(1..)?;
    if rest.first()?.as_str() != "Hash"
        || m.world.lookup(class, selector, true, true, true, Some(rest)).ok()?.is_some()
    {
        return None;
    }
    crate::dynamic::verify(m, "Hash", selector, true).ok()?;
    if selector == "[]" && !crate::exception_union::intrinsic(m, class, "default", false).ok()? {
        return None;
    }
    let normalized = match (selector, &prefix.key) {
        ("[]" | "delete", Lookup::Method(name)) => normalizer(m, class, name, key)?,
        ("[]=", Lookup::Table(table)) => lookup_hit(m, rid, table, key)?,
        _ => return None,
    };
    if m.world.owner(&normalized, &m.state).ok()? != "String" { return None; }
    if selector == "delete" { crate::dynamic::verify(m, class, "__delete", true).ok()?; }
    Some(normalized)
}

/// Skip only the hit path. A miss can execute arbitrary Ruby code.
pub(crate) fn apply(m: &mut Machine, call: &Call, record: &Record, flow: &Flow, registers: &mut [Value]) -> Option<usize> {
    let callback = m.region_materializations.is_some();
    if m.contracts.is_none() || !m.source_transfers_enabled || m.stack.is_empty() || m.native_frame.is_some()
        || !m.world.dispatch_unchanged()
        || m.world.request_constants_changed || !m.world.request_lexical.is_empty() || !m.world.request_classes.is_empty()
        || callback && (!m.hash_callback || m.iterator_hash_source.is_none()
            || std::env::var_os("CHIBURU_HASH_CALLBACK_DELETE_PREFIX").as_deref() == Some("0".as_ref()))
        || !(1..=2).contains(&call.args.len()) || call.closure != Value::Nil
        || call.block != Value::Nil || !call.keywords.is_empty() { return None; }
    let prefix = flow.hash_delegate_prefix.get_or_init(|| Prefix::decode(record, flow)).as_ref()?;
    let entry = call.entry.as_deref()?;
    let (_, selector) = entry.split_once('#')?;
    let selector = m.world.snapshot["method_definition_names"][entry].as_str().unwrap_or(selector);
    if callback && (selector != "delete" || call.args.len() != 1)
        || !callback && !matches!((selector, call.args.len()), ("[]", 1) | ("[]=" | "store", 2)) {
        return None;
    }
    let key = m.resolve(&call.args[0]);
    let normalized = match (&prefix.key, call.args.len()) {
        (Lookup::Method(name), 1) if callback => {
            let value = callback_identity(m, &call.receiver, name, &key)?;
            m.profile_shortcut(call.rid, "Hash callback delete with unchanged key");
            value
        }
        (Lookup::Table(name), 2) => lookup_hit(m, record.id, name, &key)?,
        (Lookup::Method(name), 1) => {
            let class = m.world.owner(&call.receiver, &m.state).ok()?;
            normalizer(m, &class, name, &key)?
        }
        _ => return None,
    };
    registers[1..1 + call.args.len()].clone_from_slice(&call.args);
    registers[prefix.key_slot] = normalized;
    if let Some(value) = call.args.get(1) { registers[prefix.key_slot + 1] = value.clone(); }
    Some(prefix.pc)
}

pub(crate) type Cache = OnceCell<Option<Prefix>>;

/// A read and a write that both delegate the first argument through the
/// same Ruby method are candidates for the shared subclass tag. This is
/// a storage choice only. It cannot justify skipping either conversion.
pub(crate) fn paired(read: &Record, write: &Record) -> bool {
    let Some(Prefix { key: Lookup::Method(key), .. }) = Prefix::decode(read, &Flow::decode(read))
        else { return false };
    let [enter, copy, send, .., delegate, ret] = write.instructions.as_slice() else { return false };
    let (Super, [dst, 2]) = (&delegate.op, delegate.args.as_ref()) else { return false };
    let (SendSelf, [slot, selector, 1]) = (&send.op, send.args.as_ref()) else { return false };
    plain(write) && enter.op == Enter && enter.args.as_ref() == [2 << 18]
        && copy.op == Move && slot.checked_add(1).is_some_and(|src| copy.args.as_ref() == [src, 1])
        && dst.checked_add(1) == Some(*slot) && symbol(write, *selector) == Some(key.as_str())
        && ret.op == Return && ret.args.as_ref() == [*dst]
}
