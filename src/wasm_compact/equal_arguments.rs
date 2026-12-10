//! Remove redundant read-only parameters of private, directly called functions.
use super::binary::{indexed, type_id, Body, Module, Op, Result, Rewrite};
use serde_json::{json, Value};
use std::collections::HashMap;

// Record constants by their exact instruction bytes, including floating-point NaN payloads.
struct Inputs<'a> {
    classes: Vec<usize>,
    constants: Vec<Option<&'a [u8]>>,
    sites: usize,
}

impl<'a> Inputs<'a> {
    fn new(params: &[u8]) -> Self {
        Self { classes: params.iter().map(|&ty| ty as usize).collect(),
            constants: vec![None; params.len()], sites: 0 }
    }

    fn observe(&mut self, body: &Body<'a>, pos: usize, immutable: &[bool]) {
        let arity = self.classes.len();
        let pure_push = |op: &Op| matches!(op.code, 0x20 | 0x23 | 0x41..=0x44);
        let known = body.ops[..pos].iter().rev().take(arity).take_while(|op| pure_push(op)).count();
        let unknown = arity - known;
        let mut seen = HashMap::new();
        for (slot, class) in self.classes.iter_mut().enumerate() {
            if slot < unknown {
                *class = slot;
                self.constants[slot] = None;
            } else {
                let op = &body.ops[pos - (arity - slot)];
                // The read has no stack side effects, but its value can change.
                if op.code == 0x23 && !immutable[op.arg as usize] {
                    *class = slot;
                    self.constants[slot] = None;
                    continue;
                }
                let bytes = &body.bytes[op.range.clone()];
                *class = *seen.entry((*class, bytes)).or_insert(slot);
                let constant = (op.code != 0x20).then_some(bytes);
                if self.sites == 0 {
                    self.constants[slot] = constant;
                } else if self.constants[slot] != constant {
                    self.constants[slot] = None;
                }
            }
        }
        self.sites += 1;
    }
}

struct Projection<'a> {
    constants: Vec<Option<&'a [u8]>>,
    removed: Vec<bool>,
    locals: Vec<usize>,
    arity: usize,
}

impl<'a> Projection<'a> {
    fn new(inputs: &Inputs<'a>, body: &Body<'_>) -> Option<Self> {
        let classes = &inputs.classes;
        let mut reads = vec![0usize; classes.len()];
        let mut written = vec![false; classes.len()];
        for op in &body.ops {
            if op.code == 0x20 {
                if let Some(count) = reads.get_mut(op.arg as usize) { *count += 1; }
            } else if matches!(op.code, 0x21 | 0x22) {
                if let Some(flag) = written.get_mut(op.arg as usize) {
                    *flag = true;
                }
            }
        }
        let mut representatives = HashMap::new();
        let mut locals = Vec::new();
        let mut removed = Vec::new();
        let mut arity = 0;
        let mut constants = Vec::new();
        for (slot, class) in classes.iter().enumerate() {
            // Compare all removed pushes with the extra bytes at each use.
            // The whole-module size check also accounts for signature changes.
            let constant = inputs.constants[slot].filter(|push| !written[slot]
                && inputs.sites * push.len() > reads[slot] * push.len().saturating_sub(2));
            constants.push(constant);
            if constant.is_some() {
                locals.push(0); // Every reference to this slot is replaced with its constant.
                removed.push(true);
                continue;
            }
            let local = if written[slot] { arity } else { *representatives.entry(class).or_insert(arity) };
            let alias = local < arity;
            removed.push(alias);
            locals.push(local);
            if !alias { arity += 1; }
        }
        (arity < classes.len()).then_some(Self { removed, locals, arity, constants })
    }

    fn local(&self, slot: usize) -> usize {
        self.locals.get(slot).copied().unwrap_or_else(|| slot - self.locals.len() + self.arity)
    }
}

pub(super) fn compact(m: &Module<'_>) -> Result<(Option<Vec<u8>>, Value)> {
    let Some(pinned) = m.pinned_signatures()? else {
        return Ok((None, json!({"skipped": "initializer contains function references"})));
    };
    let mut immutable = Vec::new();
    if let Some(section) = m.section(6) {
        let globals = wasmparser::GlobalSectionReader::new(wasmparser::BinaryReader::new(section, 0))
            .map_err(|e| e.to_string())?;
        for global in globals {
            immutable.push(!global.map_err(|e| e.to_string())?.ty.mutable);
        }
    }
    let mut inputs: Vec<Option<Inputs>> = (0..m.ids.len()).map(|_| None).collect();
    for body in &m.bodies {
        for (pos, call) in body.ops.iter().enumerate().filter(|(_, op)| op.code == 0x10) {
            let target = call.arg as usize;
            let params = &m.signature(target).0;
            if !pinned[target] && !params.is_empty() {
                inputs[target].get_or_insert_with(|| Inputs::new(params)).observe(body, pos, &immutable);
            }
        }
    }
    let plans: Vec<_> = inputs.iter().enumerate().map(|(id, input)| {
        input.as_ref().and_then(|i| Projection::new(i, &m.bodies[id - m.imports]))
    }).collect();
    let functions = plans.iter().flatten().count();
    if functions == 0 {
        return Ok((None, json!({"functions": 0})));
    }

    let mut rewrite = Rewrite::new(m);
    let mut removed_arguments = 0;
    for (f, body) in m.bodies.iter().enumerate() {
        let id = f + m.imports;
        let mut omit = vec![false; body.ops.len()];
        for (pos, call) in body.ops.iter().enumerate().filter(|(_, op)| op.code == 0x10) {
            if let Some(plan) = &plans[call.arg as usize] {
                for (distance, &removed) in plan.removed.iter().rev().enumerate() {
                    if removed {
                        // All removed slots are known pushes at every call.
                        omit[pos - 1 - distance] = true;
                        removed_arguments += 1;
                    }
                }
            }
        }
        if let Some(plan) = &plans[id] {
            let (params, results) = m.signature(id);
            let kept = params.iter().zip(&plan.removed).filter_map(|(&ty, &drop)| (!drop).then_some(ty)).collect();
            rewrite.ids[f] = type_id(&mut rewrite.types, (kept, results.clone()));
        }
        for (pos, op) in body.ops.iter().enumerate() {
            if omit[pos] {
                rewrite.edits[f].push((op.range.clone(), vec![]));
            } else if let (Some(plan), Some(slot)) = (&plans[id], op.local()) {
                if let Some(Some(bytes)) = plan.constants.get(slot) {
                    rewrite.edits[f].push((op.range.clone(), bytes.to_vec()));
                    continue;
                }
                let local = plan.local(slot);
                if local != slot {
                    let mut bytes = vec![];
                    indexed(&mut bytes, op.code, local);
                    rewrite.edits[f].push((op.range.clone(), bytes));
                }
            }
        }
    }
    let constants = plans.iter().flatten().flat_map(|p| &p.constants).flatten().count();
    Ok((Some(rewrite.finish(m)?), json!({"functions": functions, "constant_parameters": constants,
        "removed_call_arguments": removed_arguments})))
}
