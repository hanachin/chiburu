//! Track private results through straight-line register copies. Backward
//! liveness decides when an observation can disappear. Any unaccounted use
//! falls back to the ordinary representation, including element identity.
use super::{Activation, Flow, Liveness, Machine, Pipeline, PureOp, Record, Sink, Stage, Transfer, Types, Value};
use super::super::{decode, Input, Operation};
use crate::opcode::Opcode::*;

#[derive(Clone)]
enum Binding {
    Known(Value),
    Array,
    // An indexed read can be discarded only if *all* copies die unread.
    Element,
    // An already consumed result may move while aliases of the array
    // are still used for length observations.
    Result,
}

impl Binding {
    fn known(&self) -> Option<Value> {
        match self { Self::Known(v) => Some(v.clone()), _ => None }
    }
}

type Context<'a> = (&'a Machine, &'a Activation, &'a Liveness);

fn retained(regs: &[Binding], dst: usize, end: usize, active: Option<Context>) -> Option<bool> {
    // Literal plans have no moves and only consume in-place calls.
    let Some((_, _, liveness)) = active else { return Some(false); };
    let live = liveness.at_join.get(end)?;
    Some(regs.iter().enumerate().any(|(i, reg)|
        i != dst && matches!(reg, Binding::Array) && live.bit(i as u64)))
}

fn cardinality(m: &Machine, source: &Value, name: &str) -> Option<Binding> {
    if !matches!(source, Value::Dynamic { types: Types::ARRAY, .. }) { return None; }
    let (op, ty) = if name == "empty?" { (PureOp::Empty, Types::BOOL) }
        else { (PureOp::ByteSize, Types::INT) };
    Some(Binding::Known(m.expressions.borrow_mut().apply(op, vec![source.clone()], ty)))
}

fn publish(regs: &[Binding], end: usize, active: Option<Context>) -> Option<Vec<Option<Value>>> {
    if !regs.iter().any(|v| matches!(v, Binding::Result)) { return None; }
    regs.iter().enumerate().map(|(i, reg)| Some(match reg {
        Binding::Known(value) => Some(value.clone()),
        Binding::Result => None,
        Binding::Array | Binding::Element => {
            if active?.2.at_join.get(end)?.bit(i as u64) { return None; }
            Some(Value::Nil)
        }
    })).collect()
}

pub(super) fn read(r: &Record, flow: &Flow, start: usize, stop: Option<usize>,
    values: Vec<Value>, active: Option<Context>) -> Option<Transfer>
{
    if !flow.valid { return None; }
    let mut regs: Vec<_> = values.into_iter().map(Binding::Known).collect();
    let source = regs.get(*r.instructions.get(start)?.args.first()? as usize)?.known()?;
    let mut stages = Vec::new();
    let mut sink = None;
    let mut last_map = None;
    let mut preserves_length = true;
    let end = stop.unwrap_or(r.instructions.len()).min(r.instructions.len()).min(start + 32);
    for pc in start..end {
        let row = &r.instructions[pc];
        if row.core_fixed.is_some() || row.core_operation.is_some() || row.aot_jump_target.is_some()
            || flow.protection[start] != flow.protection[pc]
        { break; }
        let slot = |i: usize| usize::try_from(*row.args.get(i)?).ok();
        let dst = slot(0)?;
        if dst == 0 || dst >= regs.len() { break; }
        // All callbacks see the lexical state at entry.
        if dst < r.nlocals && active.is_none_or(|(_, _, live)| live.captured.bit(dst as u64)) { break; }
        let arg = |i: usize| regs.get(dst + i)?.known();
        let next = match row.op {
            Block if sink.is_none() => Binding::Known(active?.1.closure_literal(slot(1)?, false).ok()?),
            GetIndexZero if matches!(regs.get(slot(1)?)?, Binding::Array) => Binding::Element,
            GetIndex if matches!(regs[dst], Binding::Array) && arg(1)?.small().is_ok_and(|i| i32::try_from(i).is_ok()) => Binding::Element,
            SendBlock | Send | SendZero => {
                let name = r.symbols.get(slot(1)?)?.as_str();
                let arity = if row.op == SendZero { 0 } else { slot(2)? };
                let private = matches!(regs[dst], Binding::Array);
                let shape = matches!(name, "size" | "length" | "empty?") && row.op == SendZero;
                if shape && (!private || retained(&regs, dst, pc + 1, active)? || sink.is_some()) {
                    // Only map preserves cardinality. The original source
                    // is also safe to query between two total callbacks.
                    if private && !preserves_length || !private && arg(0)? != source { break; }
                    cardinality(active?.0, &source, name)?
                } else if private && matches!((&row.op, name, arity),
                    (SendZero, "first" | "last", 0) | (Send, "[]" | "at" | "slice", 1))
                    && (arity == 0 || arg(1)?.small().is_ok_and(|i| i32::try_from(i).is_ok()))
                {
                    Binding::Element
                } else {
                    if sink.is_some() || (pc != start && !private) { break; }
                    match (&row.op, name, arity) {
                        (SendBlock, "map" | "collect", 0) => stages.push(Stage::Map(arg(1)?)),
                        (SendBlock, "select" | "filter" | "reject", 0) => {
                            preserves_length = false;
                            stages.push(Stage::Filter { block: arg(1)?, reject: name == "reject" });
                        }
                        (SendBlock, "reduce" | "inject", 1) | (Send, "reduce" | "inject", 2) => {
                            let block = arg(2)?;
                            if !matches!((&row.op, &block),
                                (Send, Value::Symbol(_)) | (SendBlock, Value::Block { strict: false, .. }))
                            { return None; }
                            sink = Some(Sink::Fold { initial: arg(1)?, block });
                        }
                        (SendZero, "size" | "length", 0) => sink = Some(Sink::Size),
                        _ => break,
                    }
                    if sink.is_some() { Binding::Result } else {
                        // A new stage owns its input. An earlier version
                        // must have no live aliases at this transition.
                        if private && retained(&regs, dst, pc + 1, active)? { break; }
                        for reg in &mut regs {
                            if matches!(reg, Binding::Array) { *reg = Binding::Known(Value::Nil); }
                        }
                        if active.is_some() && stages.len() >= 2 && preserves_length {
                            regs[dst] = Binding::Result;
                            if let Some(registers) = publish(&regs, pc + 1, active) {
                                last_map = Some((pc + 1, registers, stages.len()));
                            }
                        }
                        Binding::Array
                    }
                }
            }
            _ => match decode(r, flow, pc, row) {
                Some(Operation::Write(_, Input::Register(src))) if active.is_some() => regs.get(src)?.clone(),
                Some(Operation::Write(_, Input::Constant(value))) => Binding::Known(value),
                _ => break,
            }
        };
        regs[dst] = next;
        if sink.is_some() {
            if let Some(registers) = publish(&regs, pc + 1, active) {
                let pipeline = Pipeline { start, end: pc + 1, stages, sink: sink? };
                return Some(Transfer { pipeline, registers });
            }
        }
    }
    let (end, registers, len) = last_map?;
    stages.truncate(len);
    let pipeline = Pipeline { start, end, stages, sink: Sink::Collect };
    Some(Transfer { pipeline, registers })
}
