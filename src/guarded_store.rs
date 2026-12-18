//! A guarded assignment returns the very object installed in the receiver.
//! Record source continuations rather than allocating an object in a proof:
//! a conversion send, a fresh Array and SETIV retain their original Ruby sites.
use crate::{
    flow::{Flow, Record}, machine::{Call, Machine}, opcode::Opcode::*, value::Value,
};
use std::rc::Rc;

#[derive(Clone, Copy, Debug)]
enum Stored {
    Argument,
    Singleton { first: usize },
}

#[derive(Clone, Copy, Debug)]
struct Arm {
    start: usize,
    value: Stored,
}

#[derive(Clone, Debug)]
pub(crate) struct Summary {
    field: usize,
    store: usize,
    register: usize,
    arms: Vec<Arm>,
}

#[derive(Clone, Copy)]
pub(crate) struct Selection {
    pub(crate) start: usize,
    value: Stored,
    field: usize,
    store: usize,
    register: usize,
}

impl Selection {
    pub(crate) fn bind(self, registers: &mut [Value], arg: &Value) -> usize {
        registers[1] = arg.clone();
        registers[self.register] = arg.clone();
        match self.value { Stored::Argument => self.store, Stored::Singleton { first } => first }
    }

    /// Set the postcondition on normal edges only. The original call produces
    /// the wrapper and performs the write; never replay either in the caller.
    pub(crate) fn native_result(self, m: &Machine, call: &Call, invocation: &mut crate::recursive_methods::Invocation) -> bool {
        use crate::{binding_postconditions::Stored as Cell, runtime_hashes::Action};
        let Some(Action::NativeCall { function, args, .. }) = &invocation.action else { return false };
        let registry = m.recursive_methods.borrow();
        let function = &registry.functions[*function];
        if !function.whole_source(call.rid) { return false; }
        let Some(result) = &mut invocation.result else { return false };
        let direct = matches!(self.value, Stored::Argument);
        if direct {
            *result = m.resolve(&call.args[0]);
        }
        // Private projected bindings are already set to the normal result by
        // schedule_native. For a shared field keep the same reference in the
        // ordered read cache, which invalidates on an alias write or join.
        if invocation.binding.is_some() || !function.shares_receiver_fields() { return direct; }
        let name = &m.records[&call.rid].symbols[self.field];
        let pointer = m.state.object(&call.receiver).ok().and_then(|o| o.ivars.get(name))
            .and_then(crate::request_environment::shared).map(|(p, _)| p.clone());
        if let Some(pointer) = pointer.filter(|p| args.contains(p)) {
            invocation.normal_binding_writes.push((pointer, Cell::Exact(result.clone())));
            return true;
        }
        direct
    }
}

pub(crate) fn candidate(r: &Record) -> bool {
    matches!(r.instructions.as_slice(), [_, .., write, ret] if write.op == SetIvar && ret.op == Return)
}

impl Summary {
    pub(crate) fn decode(r: &Record, flow: &Flow) -> Option<Self> {
        let rows = &r.instructions;
        let [entry, .., write, ret] = rows.as_slice() else { return None };
        if entry.op != Enter || entry.args.as_ref() != [1 << 18] || write.op != SetIvar
            || ret.op != Return || !flow.valid || !r.children.is_empty() || !r.catch_handlers.is_empty()
            || rows.iter().any(|i| i.aot_jump_target.is_some() || i.core_operation.is_some() || i.core_fixed.is_some())
        { return None; }
        let [dst, field] = write.args.as_ref() else { return None };
        let register = usize::try_from(*dst).ok()?;
        let field = usize::try_from(*field).ok()?;
        if ret.args.as_ref() != [*dst] || register <= 2 || register >= r.nregs
            || !r.symbols.get(field)?.starts_with('@')
        { return None; }
        let store = rows.len() - 2;
        let mut arms = Vec::new();
        for (start, copy) in rows[..store].iter().enumerate() {
            if copy.op != Move || copy.args.as_ref() != [*dst, 1] { continue; }
            let first = start + 1;
            let mut pc = first;
            let converted = rows[pc].op == SendZero;
            if converted {
                let [slot, method] = rows[pc].args.as_ref() else { continue };
                if slot != dst || usize::try_from(*method).ok().and_then(|s| r.symbols.get(s)).is_none() { continue; }
                pc += 1;
            }
            let wrapped = rows[pc].op == Array && rows[pc].args.as_ref() == [*dst, 1];
            if converted && !wrapped { continue; }
            if wrapped { pc += 1; }
            if pc != store && !(rows[pc].op == Jump && flow.targets[pc] == Some(store)) { continue; }
            arms.push(Arm { start, value: if wrapped { Stored::Singleton { first } } else { Stored::Argument } });
        }
        arms.iter().any(|a| matches!(a.value, Stored::Singleton { .. }))
            .then_some(Self { field, store, register, arms })
    }

    fn select(&self, m: &mut Machine, r: &Rc<Record>, flow: &Flow, arg: &Value) -> Option<Selection> {
        let mut pc = 1;
        loop {
            if let Some(arm) = self.arms.iter().find(|arm| arm.start == pc) {
                return Some(Selection { start: arm.start, field: self.field, store: self.store, value: arm.value, register: self.register });
            }
            let setup = m.world.constant_call_setup(r, flow, pc)?;
            let next = setup.argument_case_target(m, arg)?;
            if next <= pc { return None; }
            pc = next;
        }
    }
}

pub(crate) fn select(m: &mut Machine, c: &Call, r: &Rc<Record>, flow: &Flow) -> Option<Selection> {
    if !m.source_transfers_enabled || m.contracts.is_none() || c.entry.is_none() ||
        !c.keywords.is_empty() || c.block != Value::Nil || c.closure != Value::Nil { return None; }
    let [arg] = c.args.as_slice() else { return None };
    let summary = flow.guarded_store.get_or_init(|| Summary::decode(r, flow)).as_ref()?;
    summary.select(m, r, flow, &m.resolve(arg))
}
