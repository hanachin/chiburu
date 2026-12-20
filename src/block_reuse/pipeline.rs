//! Eliminate private Array results between total iterator callbacks. Follow
//! register copies up to a consumer and prove each earlier result dead before
//! composing the callbacks. No intermediate array is published to Ruby.
use super::{Input, Operation};
use crate::{
    arrays, builtins::Failure, dynamic::verify, expr::{self, Expr, Iteration, PureOp, Types},
    flow::{Flow, Record}, frame_liveness::Liveness, ids::ExprId, integer_limits::{MAXIMUM, MINIMUM}, machine::{Activation, Machine}, opcode::Opcode::*,
    projection_reads::dependencies::stable_dispatch, runtime_hashes::Action, value::Value,
};

#[derive(Debug)]
enum Stage {
    Map(Value),
    Filter { block: Value, reject: bool },
}

impl Stage {
    fn block(&self) -> &Value {
        match self {
            Self::Map(block) | Self::Filter { block, .. } => block,
        }
    }
}

#[derive(Debug)]
enum Sink {
    Fold { initial: Value, block: Value },
    Size,
    Collect,
}

/// Cached method plans retain only literal callbacks and the operation
/// range. Receivers and the active caller's registers are bound per call.
#[derive(Debug)]
pub(super) struct Pipeline {
    start: usize,
    pub(super) end: usize,
    stages: Vec<Stage>,
    sink: Sink,
}

struct Transfer {
    pipeline: Pipeline,
    destination: usize,
    registers: Vec<Option<Value>>,
}

fn starts(r: &Record, pc: usize) -> Option<usize> {
    let first = r.instructions.get(pc)?;
    if first.op != SendBlock || first.args.get(2) != Some(&0)
        || !matches!(r.symbols.get(*first.args.get(1)? as usize)?.as_str(),
            "map" | "collect" | "select" | "filter" | "reject")
    { return None; }
    usize::try_from(*first.args.first()?).ok()
}

// A missing register denotes the current private result. It can move to a
// named local, but no alias may outlive its consumer or be captured.
// Without a live frame, consume only literals and in-place calls.
fn read(r: &Record, flow: &Flow, start: usize, stop: Option<usize>,
    mut regs: Vec<Option<Value>>, active: Option<(&Activation, &Liveness)>) -> Option<Transfer>
{
    if !flow.valid { return None; }
    let mut stages = Vec::new();
    let mut last_map = None;
    let end = stop.unwrap_or(r.instructions.len()).min(r.instructions.len()).min(start + 32);
    for pc in start..end {
        let row = &r.instructions[pc];
        if row.core_fixed.is_some() || row.core_operation.is_some() || row.aot_jump_target.is_some()
            || flow.protection[start] != flow.protection[pc]
        { break; }
        let slot = |i: usize| usize::try_from(*row.args.get(i)?).ok();
        let dst = slot(0)?;
        if dst == 0 || dst >= regs.len() { break; }
        // All callbacks see the lexical state at entry. Evaluating an
        // argument such as reduce(d = 9) can change a captured local.
        // Only a private array alias (checked for liveness below) may
        // occupy a named register between stages.
        if dst < r.nlocals && !(row.op == Move && regs.get(slot(1)?)?.is_none()) { break; }
        if row.op == Block {
            regs[dst] = Some(active?.0.closure_literal(slot(1)?, false).ok()?);
            continue;
        }
        if !matches!(row.op, SendBlock | Send | SendZero) {
            match super::decode(r, flow, pc, row) {
                Some(Operation::Write(_, Input::Register(src))) if active.is_some() => regs[dst] = regs.get(src)?.clone(),
                Some(Operation::Write(_, Input::Constant(value))) => regs[dst] = Some(value),
                _ => break,
            }
            continue;
        }
        if pc != start && regs[dst].is_some() { break; }
        let arg = |i: usize| regs.get(dst + i)?.clone();
        let name = r.symbols.get(slot(1)?)?.as_str();
        let arity = if row.op == SendZero { 0 } else { slot(2)? };
        let sink = match (&row.op, name, arity) {
            (SendBlock, "map" | "collect", 0) => {
                stages.push(Stage::Map(arg(1)?));
                None
            }
            (SendBlock, "select" | "filter" | "reject", 0) => {
                stages.push(Stage::Filter { block: arg(1)?, reject: name == "reject" });
                None
            }
            (SendBlock, "reduce" | "inject", 1) | (Send, "reduce" | "inject", 2) => {
                let block = arg(2)?;
                if !matches!((&row.op, &block),
                    (Send, Value::Symbol(_)) | (SendBlock, Value::Block { strict: false, .. }))
                { return None; }
                Some(Sink::Fold { initial: arg(1)?, block })
            }
            (SendZero, "size" | "length", 0) => Some(Sink::Size),
            _ => break,
        };
        for (slot, reg) in regs.iter_mut().enumerate() {
            if reg.is_none() && slot != dst {
                if active?.1.at_join.get(pc + 1)?.bit(slot as u64) { return None; }
                *reg = Some(Value::Nil);
            }
        }
        regs[dst] = None;
        if let Some(sink) = sink {
            let pipeline = Pipeline { start, end: pc + 1, stages, sink };
            return Some(Transfer { pipeline, destination: dst, registers: regs });
        }
        // A chain of maps can also publish just its last array.
        if active.is_some() && stages.len() >= 2 && stages.iter().all(|s| matches!(s, Stage::Map(_))) {
            last_map = Some((dst, pc + 1, regs.clone(), stages.len()));
        }
    }
    let (destination, end, registers, len) = last_map?;
    stages.truncate(len);
    let pipeline = Pipeline { start, end, stages, sink: Sink::Collect };
    Some(Transfer { pipeline, destination, registers })
}

fn integer(m: &Machine, value: &Value) -> Option<()> {
    let (lo, hi) = m.expressions.borrow().integer_interval(value, 64)?;
    (lo >= MINIMUM && hi <= MAXIMUM).then_some(())
}

impl Pipeline {
    pub(super) fn literal(r: &Record, flow: &Flow, start: usize, block: &Value) -> Option<Self> {
        let dst = starts(r, start)?;
        if !matches!(block, Value::Symbol(_)) { return None; }
        let mut regs = vec![Some(Value::Nil); r.nregs];
        *regs.get_mut(dst + 1)? = Some(block.clone());
        Some(read(r, flow, start, None, regs, None)?.pipeline)
    }

    pub(super) fn record(&self, stats: &mut super::effects::Stats) -> usize {
        let calls = self.stages.len() + usize::from(!matches!(self.sink, Sink::Collect));
        stats.reductions += usize::from(matches!(self.sink, Sink::Fold { .. }));
        stats.fused_stages += calls;
        calls
    }

    // Effect plans can use an existing fixed array and a scalar result.
    // Creating an array or scheduling a loop snapshot needs the live frame.
    pub(super) fn bind(&self, m: &mut Machine, rid: u64, array: &Value) -> Option<Value> {
        if !matches!(array, Value::Local(_)) || matches!(self.sink, Sink::Collect)
            || m.contracts.is_none() || m.array_callback_depth != 0
            || !stable_dispatch(m) || m.expressions.borrow().scope.is_some()
        { return None; }
        let record = m.records.get(&rid)?.clone();
        self.verify(m, &record)?;
        let mut visits = 0;
        let result = self.lower(m, array, &mut visits)?;
        m.nested_analysis_visits += visits;
        if crate::predicate_values::capture(m, &result).ok()?.is_some() { return None; }
        Some(result)
    }

    fn verify(&self, m: &mut Machine, r: &Record) -> Option<()> {
        for row in &r.instructions[self.start..self.end] {
            if !matches!(row.op, Send | SendZero | SendBlock) { continue; }
            let name = r.symbols.get(row.args[1] as usize)?;
            verify(m, "Array", name, false).ok()?;
            if matches!(name.as_str(), "reduce" | "inject") {
                crate::array_symbol::verify_fold(m, name).ok()?;
            }
        }
        for (owner, name, implicit) in [
            ("Array", "block_given?", true), ("Array", "length", true), ("Array", "[]", true),
            ("Array", "<<", false), ("Integer", "<", false), ("Integer", "+", false),
        ] { verify(m, owner, name, implicit).ok()?; }
        for stage in &self.stages {
            match stage.block() {
                Value::Symbol(_) => verify(m, "Symbol", "to_proc", false).ok()?,
                Value::Block { strict: false, .. } => (),
                _ => return None,
            }
        }
        if self.stages.iter().any(|s| matches!(s, Stage::Filter { .. })) {
            for (owner, name) in [("Array", "each"), ("Array", "__svalue"), ("Array", "push"),
                ("Proc", "call"), ("Proc", "!")]
            { verify(m, owner, name, false).ok()?; }
        }
        if let Sink::Fold { initial, block } = &self.sink {
            integer(m, initial)?;
            if let Value::Symbol(op) = block {
                if !matches!(op.as_ref(), "+" | "-") { return None; }
                verify(m, "Integer", "__send__", false).ok()?;
                verify(m, "Integer", op, false).ok()?;
            }
        }
        Some(())
    }

    fn item(&self, m: &Machine, mut value: Value, carried: Value, parameter: Option<ExprId>,
        visits: &mut u64) -> Option<Value>
    {
        let mut predicates = Vec::new();
        for stage in &self.stages {
            let mapped = arrays::total_callback(m, stage.block(), std::slice::from_ref(&value), parameter, visits)?;
            match stage {
                Stage::Map(_) => {
                    if expr::types(&mapped) != Some(Types::INT) { return None; }
                    integer(m, &mapped)?;
                    value = mapped;
                }
                Stage::Filter { reject, .. } => {
                    if expr::types(&mapped) != Some(Types::BOOL) { return None; }
                    predicates.push((mapped, *reject));
                }
            }
        }
        let mut next = match &self.sink {
            Sink::Collect => return Some(value),
            Sink::Size => crate::array_symbol::add(&mut m.expressions.borrow_mut(), carried.clone(), &Value::int(1)),
            Sink::Fold { block: Value::Symbol(op), .. } => {
                integer(m, &value)?;
                let mut arena = m.expressions.borrow_mut();
                if op.as_ref() == "+" {
                    crate::array_symbol::add(&mut arena, carried.clone(), &value)
                } else {
                    arena.apply(PureOp::Subtract, vec![carried.clone(), value], Types::INT)
                }
            }
            Sink::Fold { block, .. } =>
                arrays::total_callback(m, block, &[carried.clone(), value], parameter, visits)?,
        };
        if expr::types(&next) != Some(Types::INT) { return None; }
        // Skipping an element must also skip its accumulator update.
        for (test, reject) in predicates.into_iter().rev() {
            let (yes, no) = if reject { (carried.clone(), next) } else { (next, carried.clone()) };
            next = m.expressions.borrow_mut().select(test, yes, no).ok()?;
        }
        Some(next)
    }

    fn lower(&self, m: &mut Machine, source: &Value, visits: &mut u64) -> Option<Value> {
        let initial = match &self.sink {
            Sink::Fold { initial, .. } => initial.clone(),
            _ => Value::int(0),
        };
        if let Value::Local(id) = *source {
            let array = m.state.heap.get(&id)?;
            if array.kind != "Array" || array.class != "Array" || !array.site.is_empty()
                || m.state.runtime_arrays.contains_key(&id) || array.data.len() > 512
            { return None; }
            let mut total = initial;
            let mut items = vec![];
            for value in &array.data {
                let value = m.resolve(value);
                if !matches!(expr::types(&value), Some(Types::BYTES | Types::INT))
                    || crate::heap_strings::tracked(&m.expressions.borrow(), &value)
                { return None; }
                let next = self.item(m, value, total.clone(), None, visits)?;
                integer(m, &next)?;
                if matches!(self.sink, Sink::Collect) { items.push(next); } else { total = next; }
            }
            return Some(if matches!(self.sink, Sink::Collect) { m.allocate_literal_array(items) } else { total });
        }
        // A dense runtime array supplies one formal, shared by all stages.
        let (element, encoding, valid) = {
            let arena = m.expressions.borrow();
            let (element, encoding) = arena.element(source)?;
            if element != Types::BYTES || arena.element_pair(source).is_some()
                || crate::runtime_hashes::collection_origin(m, source)
            { return None; }
            (element, encoding, arena.element_valid(source))
        };
        let (parameter, item) = arrays::formal(m, element, encoding, valid);
        let (accumulator, carried) = arrays::formal(m, Types::INT, None, false);
        let body = self.item(m, item, carried, Some(parameter), visits)?;
        let mut arena = m.expressions.borrow_mut();
        if matches!(self.sink, Sink::Collect) {
            return Some(arena.fresh(Expr::Iterate {
                array: source.clone(), parameter, body, guard: None, mode: Iteration::Map,
            }, Types::ARRAY));
        }
        let (body, bounds) = arena.bounded_fold(&initial, accumulator, &body)?;
        let result = arena.fresh(Expr::Fold {
            array: source.clone(), initial, parameter, accumulator, body: body.into(),
            halt_on_false: false, halt_on_nil: false,
        }, Types::INT);
        Some(arena.apply(bounds, vec![result], Types::INT))
    }
}

pub(crate) fn apply(m: &mut Machine, stop: Option<usize>, actions: &mut Vec<Action>,
    visits: &mut u64) -> Result<bool, Failure>
{
    if !m.source_transfers_enabled || m.contracts.is_none() || m.pure_array_callback
        || m.projection_capture.is_some() || m.handler_arrival.is_some()
    { return Ok(false); }
    let Some(frame) = m.stack.last() else { return Ok(false) };
    let Some(dst) = starts(&frame.record, frame.pc) else { return Ok(false) };
    if !frame.handled.is_empty() || !frame.exception_contexts.is_empty()
        || !stable_dispatch(m) || m.expressions.borrow().scope.is_some()
    { return Ok(false); }
    let Some(source) = frame.registers.get(dst) else { return Ok(false) };
    let array = m.resolve(source);
    if !matches!(array, Value::Local(_) | Value::Dynamic { types: Types::ARRAY, .. }) { return Ok(false); }
    let Some(live) = m.register_liveness(frame) else { return Ok(false) };
    let regs = frame.registers.iter().map(|v| Some(m.resolve(v))).collect();
    let Some(Transfer { pipeline, registers, destination }) = read(
        &frame.record, &frame.flow, frame.pc, stop, regs, Some((frame, &live)),
    ) else { return Ok(false) };
    let mut candidate = m.clone();
    if pipeline.verify(&mut candidate, &frame.record).is_none() { return Ok(false); }
    candidate.resolve_registers()?;
    candidate.flush()?;
    let Some(mut value) = pipeline.lower(&mut candidate, &array, visits) else { return Ok(false) };
    let saved = if matches!(array, Value::Dynamic { .. }) {
        Some(crate::predicate_values::snapshot(&candidate, value.clone())?)
    } else {
        crate::predicate_values::capture(&mut candidate, &value)?
    };
    if let Some((result, action)) = saved {
        value = result;
        actions.push(action);
    }
    candidate.begin_instruction()?;
    let frame = candidate.stack.last_mut().unwrap();
    frame.fresh_split = None;
    frame.registers = registers.into_iter().map(|v| v.unwrap_or(Value::Nil)).collect();
    candidate.flush()?;
    candidate.resume_value(value, destination, pipeline.end)?;
    let stages = pipeline.record(&mut candidate.pure_summaries.borrow_mut().local_effects);
    candidate.counts.calls += stages as u64;
    *m = candidate;
    Ok(true)
}
