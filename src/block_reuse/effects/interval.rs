//! An interval binds the current registers and facts, never the values
//! seen on an earlier visit. A call, control edge or handler can resume at
//! any PC. A failed guard also leaves a usable prefix before that operation.
use super::{plan::Plan, Action, Failure, Flow, Machine, Recipe, Record};
use crate::{opcode::Opcode::*, projection_reads::dependencies::stable_dispatch};
use std::{cell::{OnceCell, RefCell}, collections::BTreeMap, rc::Rc};

type Entries = OnceCell<Vec<OnceCell<Option<Interval>>>>;

#[derive(Debug, Clone, Default)]
pub(super) struct Cache {
    native: Entries,
    read_only: Entries,
    ordinary: Entries,
}

#[derive(Debug, Clone)]
struct Interval {
    stops: Vec<usize>,
    recipes: RefCell<BTreeMap<usize, Option<Rc<Recipe>>>>,
}

impl Interval {
    fn decode(r: &Record, flow: &Flow, start: usize, native: bool, read_only: bool) -> Option<Self> {
        let mut stops = Vec::new();
        let mut interesting = false;
        // Chunk at the plan's binding budget. The following chunk starts
        // at the next PC with the state produced by this one.
        let mut budget = 256usize.checked_sub(r.nregs + 1)?;
        for (pc, row) in r.instructions.iter().enumerate().skip(start) {
            if budget < 2 || flow.protection[pc] != flow.protection[start] || row.core_fixed.is_some()
                || row.core_operation.is_some() || row.aot_jump_target.is_some()
            { break; }
            budget -= 2;
            let mut last = false;
            match row.op {
                GetIvar => { interesting = true; continue; }
                SendZero | SendSelfZero if !native || row.op == SendZero => {
                    let name = r.symbols.get(*row.args.get(1)? as usize)?;
                    last = matches!(name.as_str(), "shift" | "pop");
                    if native && last { break; }
                    interesting = true;
                }
                Equal => last = true,
                SetIvar if !read_only => interesting = true,
                Send | SendSelf => {
                    let name = r.symbols.get(*row.args.get(1)? as usize)?;
                    let arithmetic = !read_only && matches!(name.as_str(), "+" | "-");
                    let access = !native && (matches!(name.as_str(), "new" | "[]" | "[]=" | "delete")
                        || name.ends_with('='));
                    last = name == "==";
                    if !last && !arithmetic && !access { break; }
                    interesting = true;
                }
                _ if native && matches!(row.op, Move | StringLiteral) => continue,
                _ if native => break,
                GetConstant | GetQualifiedConstant => continue,
                SetIndex | GetIndex | AddImmediate | AddImmediateLocal
                | SubtractImmediate | SubtractImmediateLocal => interesting = true,
                Array | Array2 | Hash if !interesting => { interesting = true; continue; }
                Array | Array2 | Hash => {}
                _ if row.op != Nop && crate::register_spans::pure(&row.op) => continue,
                _ => break,
            }
            if pc > start { stops.push(pc + 1); }
            if last { break; }
        }
        (!stops.is_empty()).then(|| Self { stops, recipes: RefCell::default() })
    }
}

fn recipe(m: &Machine, start: usize, cut: usize, native: bool, read_only: bool) -> Option<(usize, Rc<Recipe>)> {
    let frame = m.stack.last()?;
    let cache = &frame.flow.effects.intervals;
    let entries = if read_only { &cache.read_only } else if native { &cache.native } else { &cache.ordinary };
    let entries = entries.get_or_init(||
        (0..frame.record.instructions.len()).map(|_| OnceCell::new()).collect());
    let interval = entries[start].get_or_init(||
        Interval::decode(&frame.record, &frame.flow, start, native, read_only)).as_ref()?;
    let mut recipes = interval.recipes.borrow_mut();
    for &end in interval.stops.iter().rev().filter(|&&end| end <= cut) {
        let path = recipes.entry(end).or_insert_with(||
            Recipe::compile(&frame.record, &frame.flow, start, 0, Some(end), vec![], &mut vec![]).map(Rc::new));
        if let Some(path) = path { return Some((end, path.clone())); }
    }
    None
}

pub(crate) fn apply(m: &mut Machine, stop: Option<usize>, effects: bool, actions: &mut Vec<Action>)
    -> Result<bool, Failure>
{
    let Some(frame) = m.stack.last() else { return Ok(false) };
    let pc = frame.pc;
    let native = m.native_frame.is_some();
    if !native && (!effects || !m.fresh_strings || m.pure_array_callback)
        || !m.source_transfers_enabled || !m.rack_resources || !frame.flow.valid || frame.fresh_split.is_some()
        || m.projection_capture.is_some() || m.handler_arrival.is_some()
        || !frame.handled.is_empty() || !frame.exception_contexts.is_empty()
        || !frame.record.instructions.get(pc).is_some_and(|row| matches!(row.op,
            Move | GetIvar | GetConstant | SendSelfZero | SendZero | StringLiteral | LoadSelf
            | Hash | Array | Array2 | SetIvar
            | AddImmediate | SubtractImmediate | AddImmediateLocal | SubtractImmediateLocal)
            || crate::register_spans::pure(&row.op))
    { return Ok(false); }
    let rid = frame.record.id;
    let Some((mut end, path)) = recipe(m, pc, stop.unwrap_or(usize::MAX), native, !effects) else { return Ok(false) };
    if m.contracts.is_none() || !stable_dispatch(m) { return Ok(false); }
    let mut prefix = false;
    let plan = match Plan::interval(m, &path) {
        Ok(plan) => plan,
        Err(done) if done >= 2 && pc + done < end => {
            let Some((cut, path)) = recipe(m, pc, pc + done, native, !effects) else { return Ok(false) };
            let Ok(plan) = Plan::interval(m, &path) else { return Ok(false) };
            prefix = true;
            end = cut;
            plan
        }
        _ => return Ok(false),
    };
    let ((_, ordered), stats) = plan.apply(m)?;
    *actions = ordered;
    m.stack.last_mut().unwrap().pc = end;
    if native {
        let mut cache = m.source_transfers.borrow_mut();
        let counts = cache.intervals.entry((rid, pc)).or_default();
        counts.0 += 1;
        counts.1 += end - pc;
    }
    if effects && (!native || stats.ordered_cells != 0 || stats.field_writes != 0 || stats.integer_ops != 0) {
        let mut summaries = m.pure_summaries.borrow_mut();
        let totals = &mut summaries.local_effects;
        totals.add(stats);
        totals.prefixes += usize::from(prefix);
        totals.intervals += 1;
        totals.interval_instructions += end - pc;
    }
    Ok(true)
}
