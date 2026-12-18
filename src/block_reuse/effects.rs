//! Specialize a bounded forward path to a graph of allocations and local
//! field updates. Only operand positions survive the call. One result slot
//! can feed several fields, including a reference back to the receiver.
use super::{Input, Operation};
use crate::{
    builtins::Failure, expr::Types, flow::{Flow, Record}, machine::{Call, Machine},
    opcode::Opcode::*, runtime_hashes::Action, value::Value,
};
use std::{cell::RefCell, collections::BTreeMap, rc::Rc};

#[derive(Clone, Debug, Default)]
pub(crate) struct Cache {
    paths: RefCell<BTreeMap<Entry, Rc<[Recipe]>>>,
    intervals: interval::Cache,
}

// Optional-argument defaults and a previously proven dispatch arm can
// select different starting instructions in the same IREP.
type Entry = (usize, Option<usize>);

mod plan;
pub(crate) mod interval;

const MAX_PATHS: usize = 8;

fn paths(r: &Record, flow: &Flow, argc: usize, arm: Option<usize>) -> Vec<Recipe> {
    if r.instructions.len() > 64 || !r.instructions.iter().any(|ins| match ins.op {
        SetIvar | GetIndex | SetIndex | Array | Array2 | Hash => true,
        Send | SendZero | SendSelf => ins.args.get(1).and_then(|i| r.symbols.get(*i as usize))
            .is_some_and(|s| s == "new" || s == "delete" || s == "[]" || s.ends_with('=')),
        _ => false,
    }) { return vec![]; }
    let mut paths = Vec::new();
    let mut todo = vec![Vec::new()];
    for _ in 0..MAX_PATHS {
        let Some(path) = todo.pop() else { break };
        if let Some(recipe) = Recipe::decode(r, flow, argc, arm, path, &mut todo) {
            paths.push(recipe);
        }
    }
    paths
}

#[derive(Debug)]
struct Recipe {
    nodes: Vec<Node>,
    result: usize,
    conditional: bool,
}

#[derive(Debug)]
enum Node {
    Receiver,
    Argument(usize),
    Register(usize),
    Publish { dst: usize, slot: usize, send: bool },
    Field(String),
    Integer { left: usize, selector: &'static str, right: usize },
    Equal { left: usize, right: usize },
    Literal(Value),
    String(Rc<Vec<u8>>),
    Array(Vec<usize>),
    Hash(Vec<(usize, usize)>),
    FrozenCopy(usize),
    ArrayOp { receiver: usize, selector: String },
    SumSizes { receiver: usize, map: String, reduce: String, initial: Value },
    Check { slot: usize, nil: bool, expected: bool },
    Store { field: String, value: usize },
    Constant { name: Rc<str>, namespace: Option<usize> },
    New { class: usize, args: Vec<usize> },
    Attribute { receiver: usize, name: String, implicit: bool, value: Option<usize> },
    Indexed { receiver: usize, key: usize, access: Access },
}

#[derive(Debug, Clone, Copy)]
enum Access {
    Read,
    Store(usize),
    Delete,
}

impl Recipe {
    fn decode(r: &Record, flow: &Flow, argc: usize, arm: Option<usize>,
        path: Vec<bool>, todo: &mut Vec<Vec<bool>>) -> Option<Self> {
        let enter = r.instructions.first()?;
        let [spec] = enter.args.as_ref() else { return None };
        let required = ((spec >> 18) & 31) as usize;
        let optional = ((spec >> 13) & 31) as usize;
        if enter.op != Enter || *spec < 0 || spec >> 23 != 0 || spec & 8191 != 0
            || !(required..=required + optional).contains(&argc)
            || r.nregs <= argc || !r.children.is_empty() || !r.catch_handlers.is_empty()
            || r.instructions.len() > 64 || r.instructions.iter().any(|i|
                i.aot_jump_target.is_some() || i.core_fixed.is_some() || i.core_operation.is_some())
        { return None; }
        // ENTER skips the defaults for supplied optional arguments.
        let pc = arm.unwrap_or(1 + argc - required);
        Self::compile(r, flow, pc, argc, None, path, todo)
    }

    fn compile(r: &Record, flow: &Flow, mut pc: usize, argc: usize, end: Option<usize>,
        mut path: Vec<bool>, todo: &mut Vec<Vec<bool>>) -> Option<Self>
    {
        let mut nodes = vec![Node::Receiver];
        let mut regs = vec![None; r.nregs];
        if end.is_none() {
            nodes.extend((0..argc).map(Node::Argument));
            for (i, slot) in regs.iter_mut().take(argc + 1).enumerate() { *slot = Some(i); }
        }
        let mut tests = 0;
        let mut effect = false;
        let mut frozen_copy = false;
        loop {
            if end == Some(pc) {
                return Some(Self { nodes, result: 0, conditional: false });
            }
            if end.is_some_and(|end| pc > end) { return None; }
            let ins = r.instructions.get(pc)?;
            let index = |i: usize| usize::try_from(*ins.args.get(i)?).ok();
            // Open intervals depend only on registers actually read before
            // assignment. An unrelated captured or refined value must not
            // prevent the transfer. R0 can differ from the lexical receiver.
            let mut read = |nodes: &mut Vec<Node>, i: usize| {
                let slot = regs.get_mut(i)?;
                if slot.is_none() && end.is_some() {
                    *slot = Some(nodes.len());
                    nodes.push(Node::Register(i));
                }
                *slot
            };
            let field = || r.symbols.get(index(1)?).filter(|name| name.starts_with('@')).cloned();
            let mut next = pc + 1;
            let mut put = None;
            match ins.op {
                Nop => {}
                Jump => {
                    next = flow.targets[pc]?;
                    if next <= pc { return None; }
                }
                JumpIf | JumpNot | JumpNil => {
                    let target = flow.targets[pc]?;
                    if target <= pc { return None; }
                    let slot = read(&mut nodes, index(0)?)?;
                    if tests == path.len() {
                        // Both paths must prove their own inputs. Unsupported
                        // or unvisited paths always retain the Ruby fallback.
                        let mut taken = path.clone();
                        taken.push(true);
                        todo.push(taken);
                        path.push(false);
                    }
                    let jump = path[tests];
                    tests += 1;
                    nodes.push(Node::Check { slot, nil: ins.op == JumpNil, expected: jump != (ins.op == JumpNot) });
                    if jump { next = target; }
                }
                Return | ReturnSelf | ReturnNil | ReturnTrue | ReturnFalse => {
                    if !effect && tests == 0 { return None; }
                    let result = match ins.op {
                        Return => read(&mut nodes, index(0)?)?,
                        ReturnSelf => 0,
                        _ => {
                            nodes.push(Node::Literal(match ins.op {
                                ReturnNil => Value::Nil,
                                ReturnTrue => Value::Bool(true),
                                _ => Value::Bool(false),
                            }));
                            nodes.len() - 1
                        }
                    };
                    return Some(Self { nodes, result, conditional: tests != 0 });
                }
                SetIvar => {
                    let value = read(&mut nodes, index(0)?)?;
                    nodes.push(Node::Store { field: field()?, value });
                    effect = true;
                }
                Array | Array2 | Hash => {
                    effect = true;
                    let dst = index(0)?;
                    let (start, n) = if ins.op == Array2 { (index(1)?, index(2)?) } else { (dst, index(1)?) };
                    let node = if ins.op == Hash {
                        if n > crate::hash_keys::INLINE_CAPACITY { return None; }
                        let mut pairs = Vec::new();
                        for j in 0..n {
                            let key = read(&mut nodes, start + 2 * j)?;
                            if !matches!(nodes[key], Node::String(_) | Node::Literal(Value::Symbol(_))) { return None; }
                            pairs.push((key, read(&mut nodes, start + 2 * j + 1)?));
                        }
                        Node::Hash(pairs)
                    } else {
                        let items = (start..start.checked_add(n)?).map(|i| read(&mut nodes, i)).collect::<Option<_>>()?;
                        Node::Array(items)
                    };
                    put = Some((dst, node));
                }
                AddImmediate | SubtractImmediate | AddImmediateLocal | SubtractImmediateLocal => {
                    let dst = index(0)?;
                    let selector = if matches!(ins.op, AddImmediate | AddImmediateLocal) { "+" } else { "-" };
                    let operand = *ins.args.get(if matches!(ins.op, AddImmediateLocal | SubtractImmediateLocal) { 2 } else { 1 })?;
                    let left = read(&mut nodes, dst)?;
                    let right = nodes.len();
                    nodes.push(Node::Literal(Value::int(operand)));
                    put = Some((dst, Node::Integer { left, selector, right }));
                }
                Equal => {
                    let dst = index(0)?;
                    put = Some((dst, Node::Equal { left: read(&mut nodes, dst)?, right: read(&mut nodes, dst + 1)? }));
                }
                GetIndex | SetIndex => {
                    let dst = index(0)?;
                    let access = if ins.op == SetIndex { Access::Store(read(&mut nodes, dst + 2)?) } else { Access::Read };
                    effect = true;
                    put = Some((dst, Node::Indexed { receiver: read(&mut nodes, dst)?, key: read(&mut nodes, dst + 1)?, access }));
                }
                SendBlock if index(2)? == 0 => {
                    // Only loads of the two reduction arguments may intervene.
                    // The temporary returned by map is neither copied nor spilled.
                    let dst = index(0)?;
                    let map = r.symbols.get(index(1)?)?;
                    let argument = read(&mut nodes, dst + 1)?;
                    if !matches!(map.as_str(), "map" | "collect")
                        || !matches!(&nodes[argument], Node::Literal(Value::Symbol(s)) if s.as_ref() == "bytesize")
                    { return None; }
                    let Operation::Write(a, Input::Constant(initial @ Value::Integer(_))) =
                        super::decode(r, flow, next, r.instructions.get(next)?)? else { return None };
                    let Operation::Write(b, Input::Constant(symbol @ Value::Symbol(_))) =
                        super::decode(r, flow, next + 1, r.instructions.get(next + 1)?)? else { return None };
                    let send = r.instructions.get(next + 2)?;
                    let [out, method, 2] = send.args.as_ref() else { return None };
                    let reduce = r.symbols.get(*method as usize)?;
                    if a != dst + 1 || b != dst + 2 || send.op != Send || *out != dst as i64
                        || !matches!(reduce.as_str(), "reduce" | "inject")
                        || !matches!(&symbol, Value::Symbol(s) if s.as_ref() == "+")
                    { return None; }
                    let receiver = read(&mut nodes, dst)?;
                    regs[a] = Some(nodes.len());
                    nodes.push(Node::Literal(initial.clone()));
                    regs[b] = Some(nodes.len());
                    nodes.push(Node::Literal(symbol));
                    put = Some((dst, Node::SumSizes {
                        receiver, map: map.clone(), reduce: reduce.clone(), initial,
                    }));
                    effect = true;
                    next += 3;
                }
                Send | SendZero | SendSelf | SendSelfZero => {
                    let dst = index(0)?;
                    let implicit = matches!(ins.op, SendSelf | SendSelfZero);
                    let receiver = if implicit { 0 } else { read(&mut nodes, dst)? };
                    let argc = if matches!(ins.op, SendZero | SendSelfZero) { 0 } else { index(2)? };
                    let name = r.symbols.get(index(1)?)?;
                    let node = match (name.as_str(), argc) {
                        ("+" | "-", 1) if !implicit => Node::Integer {
                            left: receiver, selector: if name == "+" { "+" } else { "-" },
                            right: read(&mut nodes, dst + 1)?,
                        },
                        ("==", 1) if !implicit => Node::Equal { left: receiver, right: read(&mut nodes, dst + 1)? },
                        ("new", 0..=14) if !implicit => {
                            let args = (1..=argc).map(|i| read(&mut nodes, dst + i)).collect::<Option<_>>()?;
                            effect = true;
                            Node::New { class: receiver, args }
                        }
                        ("dup" | "shift" | "pop", 0) if !implicit && end.is_some() =>
                            Node::ArrayOp { receiver, selector: name.clone() },
                        ("dup", 0) if !implicit && !frozen_copy => {
                            let freeze = r.instructions.get(next)?;
                            if freeze.op != SendZero || freeze.args.first() != ins.args.first()
                                || r.symbols.get(usize::try_from(*freeze.args.get(1)?).ok()?)? != "freeze"
                            { return None; }
                            let Node::Argument(_) = nodes[receiver] else { return None };
                            frozen_copy = true;
                            next += 1;
                            Node::FrozenCopy(receiver)
                        }
                        ("[]" | "delete", 1) | ("[]=", 2) if !implicit => {
                            effect = true;
                            let access = match name.as_str() {
                                "delete" => Access::Delete,
                                "[]=" => Access::Store(read(&mut nodes, dst + 2)?),
                                _ => Access::Read,
                            };
                            Node::Indexed { receiver, key: read(&mut nodes, dst + 1)?, access }
                        }
                        (_, 0) => Node::Attribute { receiver, name: name.clone(), implicit, value: None },
                        (_, 1) if name.ends_with('=') => {
                            effect = true;
                            Node::Attribute { receiver, name: name.clone(), implicit, value: Some(read(&mut nodes, dst + 1)?) }
                        }
                        _ => return None,
                    };
                    put = Some((dst, node));
                }
                _ => {
                    let Operation::Write(dst, input) = super::decode(r, flow, pc, ins)? else { return None };
                    match input {
                        Input::Register(src) => regs[dst] = Some(read(&mut nodes, src)?),
                        Input::Receiver => regs[dst] = Some(0),
                        Input::Constant(value) => put = Some((dst, Node::Literal(value))),
                        Input::String(bytes) => put = Some((dst, Node::String(bytes))),
                        Input::Ivar(field) => {
                            // Keep direct forwarding visible to prefer_inline. A
                            // nested call may write through an alias of self.
                            let previous = nodes.iter().rev().take_while(|n| !matches!(n,
                                Node::New { .. } | Node::Attribute { value: Some(_), .. })
                                && !matches!(n, Node::Store { field: f, .. } if f != field.as_ref()))
                                .find_map(|n| match n {
                                    Node::Store { field: f, value } if f == field.as_ref() => Some(*value),
                                    _ => None,
                                });
                            if let Some(slot) = previous { regs[dst] = Some(slot); }
                            else { put = Some((dst, Node::Field(field.to_string()))); }
                        }
                        Input::Namespace { name, qualified } => put = Some((dst, Node::Constant {
                            name, namespace: if qualified { Some(read(&mut nodes, dst)?) } else { None },
                        })),
                        _ => return None,
                    }
                }
            }
            if let Some((dst, node)) = put {
                *regs.get_mut(dst)? = Some(nodes.len());
                nodes.push(node);
            }
            if end.is_some() && !matches!(ins.op, Nop | SetIvar) {
                let dst = index(0)?;
                let send = matches!(ins.op, Send | SendSelf | SendZero | SendSelfZero | GetIndex | SetIndex
                    | Equal | AddImmediate | SubtractImmediate | AddImmediateLocal | SubtractImmediateLocal);
                nodes.push(Node::Publish { dst, slot: (*regs.get(dst)?)?, send });
            }
            pc = next;
        }
    }

}

fn recipes(r: &Record, flow: &Flow, argc: usize, arm: Option<usize>) -> Rc<[Recipe]> {
    flow.effects.paths.borrow_mut().entry((argc, arm))
        .or_insert_with(|| paths(r, flow, argc, arm).into()).clone()
}

/// A path that returns a fresh collection installed in a field cannot
/// supply one reference identity for an outlined join. This is only a
/// work filter. The original method still handles the unknown condition.
pub(crate) fn prefer_inline(m: &Machine, call: &Call) -> bool {
    if m.native_frame.is_some() || !matches!(call.receiver, Value::Local(_)) { return false; }
    let Some(r) = m.records.get(&call.rid) else { return false };
    let flow = m.flow_for(r);
    let cache = flow.effects.paths.borrow();
    let Some(paths) = cache.get(&(call.args.len(), None)) else { return false };
    !paths.is_empty() && paths.iter().all(|path|
        matches!(path.nodes[path.result], Node::Array(_) | Node::Hash(_))
        && path.nodes.iter().any(|n| matches!(n, Node::Store { value, .. } if *value == path.result)))
}

pub(crate) fn apply(
    m: &mut Machine, call: &Call, constructor: bool, arm: Option<usize>,
) -> Result<Option<(Value, Vec<Action>)>, Failure> {
    if !m.rack_resources || !m.source_transfers_enabled || !m.fresh_strings
        || m.native_frame.is_some() || m.projection_capture.is_some() || m.pure_array_callback
        || !matches!(call.receiver, Value::Local(_)) || call.closure != Value::Nil
        || call.block != Value::Nil || !call.keywords.is_empty()
    { return Ok(None); }
    // An adjacent transfer may already have consumed the operand loads.
    // A delegated Hash operation still has the same key and dispatch proof.
    if call.entry.as_deref().is_some_and(|entry| entry.ends_with("#delete")) {
        if let Some(plan) = plan::Plan::absent_delete(m, call) {
            let (result, stats) = plan.apply(m)?;
            m.profile_shortcut(call.rid, "absent key deletion");
            m.pure_summaries.borrow_mut().local_effects.add(stats);
            return Ok(Some(result));
        }
    }
    let Some(r) = m.records.get(&call.rid).cloned() else { return Ok(None) };
    let flow = m.flow_for(&r);
    if !flow.valid || call.args.len() > 62 { return Ok(None); }
    let arm = if arm.is_none() && matches!(r.instructions.as_slice(), [.., send, ret]
        if send.op == Send && ret.op == Return) && crate::call_operands::starts_moved_membership(&r, 1)
    {
        crate::call_prefix::guarded_path(m, call, &r, &flow).map(|(next, ..)| next)
    } else { arm };
    let recipes = recipes(&r, &flow, call.args.len(), arm);
    if let Some((plan, conditional)) = plan::Plan::prepare(m, call, constructor, &recipes) {
        let (result, stats) = plan.apply(m)?;
        let kind = if constructor { "initializer effect graph" } else { "local effect graph" };
        m.profile_shortcut(call.rid, kind);
        let mut summaries = m.pure_summaries.borrow_mut();
        let totals = &mut summaries.local_effects;
        totals.add(stats);
        totals.initializers += usize::from(constructor);
        totals.methods += usize::from(!constructor);
        totals.conditional += usize::from(conditional || arm.is_some());
        return Ok(Some(result));
    }
    Ok(None)
}

#[derive(Clone, Copy, Debug, Default, serde::Serialize)]
pub(crate) struct Stats {
    ordered_sequences: usize,
    integer_ops: usize,
    prefixes: usize,
    array_copies: usize,
    array_edits: usize,
    ordered_hashes: usize,
    ordered_cells: usize,
    intervals: usize,
    interval_instructions: usize,
    absent_deletes: usize,
    shared_reads: usize,
    predicates: usize,
    reductions: usize,
    initializers: usize,
    methods: usize,
    conditional: usize,
    field_writes: usize,
    nested_instances: usize,
    accessors: usize,
    string_identities: usize,
    hash_reads: usize,
    hash_writes: usize,
    fresh_values: usize,
}


impl Stats {
    fn add(&mut self, stats: Stats) {
        self.initializers += stats.initializers;
        self.conditional += stats.conditional;
        self.ordered_sequences += stats.ordered_sequences;
        self.integer_ops += stats.integer_ops;
        self.array_edits += stats.array_edits;
        self.array_copies += stats.array_copies;
        self.ordered_cells += stats.ordered_cells;
        self.ordered_hashes += stats.ordered_hashes;
        self.absent_deletes += stats.absent_deletes;
        self.shared_reads += stats.shared_reads;
        self.predicates += stats.predicates;
        self.reductions += stats.reductions;
        self.field_writes += stats.field_writes;
        self.fresh_values += stats.fresh_values;
        self.hash_reads += stats.hash_reads;
        self.hash_writes += stats.hash_writes;
        self.nested_instances += stats.nested_instances;
        self.accessors += stats.accessors;
        self.string_identities += stats.string_identities;
    }
}
