//! Elide a private three-element Array#dup followed by shift and pop.
//! The request plan proves the order of mutations. Check all emitted uses
//! separately, including reads introduced by lowering splats and aliases.

use crate::{
    plan::{Node, Plan},
    runtime_hashes::{Action, Allocation},
    value::Value,
    wasm_commands::{Records, Sites},
};
use std::collections::HashMap;
use wast::{
    core::{FuncKind, Instruction as I, MemArg, MemArgTarget, ModuleField, ModuleKind},
    token::{Index, Span},
    Wat,
};

fn triple(plan: &Plan, node: &Node) -> Option<u32> {
    let Node::IteratorHash { action, next } = node else { return None };
    let Action::FreshCollection { allocations } = action.as_ref() else { return None };
    let [Allocation::ArrayCopy { event, length: Some(3), .. }] = allocations.as_slice() else {
        return None;
    };
    let Node::IteratorHash { action, next } = plan.get(*next) else { return None };
    let Action::ShiftArray { array: Value::Dynamic { id: first, .. }, .. } = action.as_ref() else {
        return None;
    };
    let Action::PopArray { array: Value::Dynamic { id: last, .. }, .. } = plan.get(*next).hash_operation()? else {
        return None;
    };
    (first.0 == *event && last.0 == *event).then_some(*event)
}

enum Projection {
    Snapshot,
    First,
    Middle,
    Last,
}

impl Projection {
    // A shared header points to an immutable stack, newest element first.
    // Save its tail at dup time so later edits to the source header are safe.
    fn offsets(&self) -> &'static [u64] {
        const TAIL: u64 = 8;
        const PREVIOUS: u64 = 8;
        const ITEM: u64 = 12;
        match self {
            Self::Snapshot => &[TAIL],
            Self::First => &[PREVIOUS, PREVIOUS, ITEM],
            Self::Middle => &[PREVIOUS, ITEM],
            Self::Last => &[ITEM],
        }
    }

    fn width(&self) -> usize {
        // Middle replaces the boxed index, its payload load and array_at.
        if matches!(self, Self::Middle) { 3 } else { 1 }
    }
}

#[derive(Default)]
struct Uses {
    reads: usize,
    writes: usize,
    shifts: usize,
    pops: usize,
    escapes: bool,
    edits: Vec<(usize, usize, Projection)>,
}

impl Uses {
    fn observe(&mut self, field: usize, pos: usize, following: &[I<'_>], zero: Option<u32>) {
        let projection = match following {
            [I::call(Index::Id(n)), ..] if n.name() == "runtime_shared_array_shift" => {
                self.shifts += 1;
                Projection::First
            }
            [I::call(Index::Id(n)), ..] if n.name() == "runtime_shared_array_pop" => {
                self.pops += 1;
                Projection::Last
            }
            [I::i32_const(p), I::i64_load(mem), I::call(Index::Id(n)), ..]
                if Some(*p as u32) == zero && mem.offset == 8 && n.name() == "array_at" => {
                Projection::Middle
            }
            _ => {
                self.escapes = true;
                return;
            }
        };
        self.edits.push((field, pos, projection));
    }

    fn private(&self) -> bool {
        !self.escapes && self.reads == 1 && self.writes == 1 && self.shifts == 1 && self.pops == 1
    }
}

pub(super) fn lower(plan: &Plan, module: &mut Wat<'_>, records: &mut Records, zero: Option<u32>) -> usize {
    let mut uses: HashMap<_, _> = plan.nodes.iter().filter_map(|node| triple(plan, node))
        .map(|event| (event.to_string(), Uses::default())).collect();
    if uses.is_empty() {
        return 0;
    }
    let Wat::Module(module) = module else { return 0 };
    let ModuleKind::Text(fields) = &mut module.kind else { return 0 };

    // Before placement, event N has a private global $hrN and getter $eN.
    // Require one definition and a trivial getter. Any unrecognized use
    // keeps the entire header and its original operations intact.
    for (field, item) in fields.iter().enumerate() {
        let ModuleField::Func(f) = item else { continue };
        let FuncKind::Inline { expression, .. } = &f.kind else { continue };
        let ops = &expression.instrs;
        let Some(sites) = records.get(&f.span.offset()) else { return 0 };
        for &pos in &sites.references {
            let pos = pos as usize;
            match &ops[pos] {
                I::global_get(Index::Id(id)) => {
                    let Some(event) = id.name().strip_prefix("hr") else { continue };
                    let Some(u) = uses.get_mut(event) else { continue };
                    u.reads += 1;
                    u.escapes |= ops.len() != 1 || f.id.and_then(|n| n.name().strip_prefix('e')) != Some(event);
                }
                I::global_set(Index::Id(id)) => {
                    let Some(u) = id.name().strip_prefix("hr").and_then(|k| uses.get_mut(k)) else { continue };
                    u.writes += 1;
                    if matches!(ops[..pos].last(), Some(I::call(Index::Id(n))) if n.name() == "runtime_shared_array_copy") {
                        u.edits.push((field, pos - 1, Projection::Snapshot));
                    } else {
                        u.escapes = true;
                    }
                }
                I::call(Index::Id(id)) => {
                    if let Some(u) = id.name().strip_prefix('e').and_then(|k| uses.get_mut(k)) {
                        u.observe(field, pos + 1, &ops[pos + 1..], zero);
                    }
                }
                I::return_call(Index::Id(id)) => {
                    if let Some(u) = id.name().strip_prefix('e').and_then(|k| uses.get_mut(k)) {
                        u.escapes = true;
                    }
                }
                _ => {}
            }
        }
    }

    let mut by_field = HashMap::<usize, Vec<_>>::new();
    let mut count = 0;
    for u in uses.into_values().filter(Uses::private) {
        count += 1;
        for (field, pos, projection) in u.edits {
            by_field.entry(field).or_default().push((pos, projection));
        }
    }
    for (field, edits) in by_field {
        let ModuleField::Func(f) = &mut fields[field] else { unreachable!() };
        let FuncKind::Inline { expression, .. } = &mut f.kind else { unreachable!() };
        rewrite(&mut expression.instrs, edits);
        let mut sites = Sites::default();
        for (i, op) in expression.instrs.iter().enumerate() {
            sites.record(i, op);
        }
        records.insert(f.span.offset(), sites);
    }
    count
}

fn rewrite(instrs: &mut Box<[I<'_>]>, mut edits: Vec<(usize, Projection)>) {
    edits.sort_unstable_by_key(|(pos, _)| *pos);
    let mut result = Vec::with_capacity(instrs.len());
    let mut ops = std::mem::take(instrs).into_vec().into_iter();
    let mut cursor = 0;
    for (pos, projection) in edits {
        result.extend(ops.by_ref().take(pos - cursor));
        ops.by_ref().take(projection.width()).for_each(drop);
        cursor = pos + projection.width();
        for &offset in projection.offsets() {
            result.push(I::i32_load(MemArg {
                align: 4,
                offset,
                target: MemArgTarget::Memory(Index::Num(0, Span::from_offset(0))),
                ordering: None,
            }));
        }
    }
    result.extend(ops);
    *instrs = result.into_boxed_slice();
}
