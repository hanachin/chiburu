use crate::opcode::Opcode::{self, *};
use indexmap::IndexSet;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Instruction {
    pub pc: u32,
    pub op: Opcode,
    #[serde(default)]
    pub args: std::rc::Rc<[i64]>,
    // Retained bytecode is shared across captures. Only annotated
    // instructions pay for the payload, even when a record ID moves.
    #[serde(default)]
    pub aot_jump_target: Option<std::rc::Rc<serde_json::Value>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub core_fixed: Option<std::rc::Rc<FixedCoreCall>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub core_operation: Option<std::rc::Rc<str>>,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct FixedCoreCall {
    pub id: u64,
    pub owner: std::rc::Rc<str>,
    pub name: std::rc::Rc<str>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Handler {
    #[serde(rename = "type")]
    pub kind: u8,
    pub begin: u32,
    pub end: u32,
    pub target: u32,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Record {
    pub id: u64,
    pub nregs: usize,
    #[serde(default)]
    pub nlocals: usize,
    pub ilen: u32,
    pub instructions: Vec<Instruction>,
    #[serde(default)]
    pub catch_handlers: Vec<Handler>,
    #[serde(default)]
    pub symbols: Vec<String>,
    #[serde(default)]
    pub children: Vec<u64>,
    #[serde(default)]
    pub pool: Vec<serde_json::Value>,
}
#[derive(Clone, Debug)]
pub struct Flow {
    pub normal: Vec<IndexSet<usize>>,
    pub unwind: Vec<IndexSet<usize>>,
    pub exceptional: Vec<IndexSet<usize>>,
    pub protection: Vec<Vec<usize>>,
    pub targets: Vec<Option<usize>>,
    pub extents: BTreeMap<usize, (u32, u32)>,
    pub valid: bool,
    pub context_known: bool,
    pub indices: BTreeMap<u32, usize>,
    pub(crate) continuations: crate::block_flow::Continuations,
    pub(crate) producer_shape: std::cell::OnceCell<Option<crate::recursive_methods::ProducerShape>>,
    pub(crate) output_fields: std::cell::OnceCell<Option<u32>>,
    pub(crate) source_leaf: std::cell::OnceCell<Option<crate::source_leaf::Leaf>>,
    pub(crate) effects: crate::block_reuse::effects::Cache,
    pub(crate) guarded_store: std::cell::OnceCell<Option<crate::guarded_store::Summary>>,
    pub(crate) call_prefix: crate::call_prefix::Cache,
    pub(crate) argument_returns: std::cell::OnceCell<Option<crate::call_prefix::ArgumentReturns>>,
    pub(crate) hash_delegate_prefix: crate::hash_delegate_prefix::Cache,
    pub(crate) loop_headers: Vec<usize>,
    pub(crate) unwind_headers: Vec<usize>,
    pub(crate) loop_shapes: std::cell::OnceCell<BTreeMap<usize, crate::source_while::Shape>>,
    pub(crate) partial_evaluation: std::cell::OnceCell<crate::memo_summaries::admission::Sites>,
    context_live: std::cell::OnceCell<BTreeMap<(u32, u32), Vec<bool>>>,
}
pub fn terminal(op: &Opcode) -> bool {
    matches!(
        op,
        Return | ReturnBlock | ReturnSelf | ReturnNil | ReturnTrue | ReturnFalse | Break | Stop
    )
}
pub fn conditional(op: &Opcode) -> bool {
    matches!(op, JumpIf | JumpNot | JumpNil)
}
impl Flow {
    /// The next point where the work queue must see the original loop
    /// inputs. A batch may reach this instruction but cannot consume it.
    pub(crate) fn next_loop_header(&self, pc: usize) -> Option<usize> {
        self.loop_headers.get(self.loop_headers.partition_point(|&header| header <= pc)).copied()
    }

    pub fn decode(r: &Record) -> Self {
        let n = r.instructions.len();
        let indices: BTreeMap<_, _> = r
            .instructions
            .iter()
            .enumerate()
            .map(|(i, s)| (s.pc, i))
            .collect();
        let mut valid = r
            .catch_handlers
            .iter()
            .all(|h| h.kind <= 1 && indices.contains_key(&h.target));
        let mut context_known = true;
        let mut normal = vec![];
        let mut targets = vec![];
        let mut protection = vec![];
        let mut exceptional = vec![];
        let mut delayed = IndexSet::new();
        let mut loop_headers = Vec::new();
        let mut unwind_headers = Vec::new();
        for (i, s) in r.instructions.iter().enumerate() {
            context_known &= s.aot_jump_target.is_none() && !matches!(s.op, Unknown(_));
            let mut dest = IndexSet::from([if terminal(&s.op) { n } else { i + 1 }]);
            let mut target = None;
            if conditional(&s.op) || s.op == Jump || s.op == JumpUnwind {
                let after = r.instructions.get(i + 1).map_or(r.ilen, |x| x.pc) as i64;
                target = jump_target(s, after)
                    .and_then(|pc| indices.get(&pc).copied());
                if let Some(j) = target {
                    if !conditional(&s.op) {
                        dest.clear()
                    };
                    dest.insert(j);
                    if j < i && s.op == Jump { loop_headers.push(j); }
                    if s.op == JumpUnwind {
                        delayed.insert(j);
                        if j < i && r.catch_handlers.iter().any(|h| h.kind == 1 && h.begin <= s.pc
                            && s.pc < h.end && r.instructions[j].pc < h.begin)
                        {
                            unwind_headers.push(j);
                        }
                    }
                } else {
                    valid = false
                }
            }
            if s.op == Enter {
                if let Some(spec) = s.args.first() {
                    dest.extend(i + 1..=n.min(i + 1 + ((spec >> 13) & 31) as usize));
                } else {
                    valid = false;
                }
            }
            let p: Vec<usize> = r
                .catch_handlers
                .iter()
                .enumerate()
                .filter(|(_, h)| h.begin <= s.pc && s.pc < h.end)
                .map(|(i, _)| i)
                .collect();
            exceptional.push(
                p.iter()
                    .filter_map(|i| indices.get(&r.catch_handlers[*i].target).copied())
                    .collect(),
            );
            normal.push(dest);
            targets.push(target);
            protection.push(p);
        }
        let unwind = normal
            .iter()
            .enumerate()
            .map(|(i, d)| {
                let mut out: IndexSet<_> = d.iter().filter(|j| **j < n).copied().collect();
                if r.instructions[i].op == RaiseIf {
                    out.extend(delayed.iter().copied());
                }
                out
            })
            .collect();
        for (i, d) in normal.iter_mut().enumerate() {
            if r.instructions[i].op == RaiseIf {
                d.insert(n);
            }
        }
        let mut extents = BTreeMap::new();
        for (i, h) in r.catch_handlers.iter().enumerate() {
            if h.kind == 0 {
                if let Some(&j) = indices.get(&h.end) {
                    let row = &r.instructions[j];
                    if row.op == Jump {
                        let after = r.instructions.get(j + 1).map_or(r.ilen, |s| s.pc) as i64;
                        if let Some(upper) = jump_target(row, after).filter(|&pc| pc >= h.target) {
                            extents.insert(i, (h.target, upper));
                        }
                    }
                }
            } else if let Some(&j) = indices.get(&h.target) {
                if r.instructions[j].op == Exception {
                    for (k, s) in r.instructions.iter().enumerate() {
                        if s.pc > h.target && s.op == RaiseIf && s.args == r.instructions[j].args {
                            extents.insert(
                                i,
                                (h.target, r.instructions.get(k + 1).map_or(r.ilen, |s| s.pc)),
                            );
                            break;
                        }
                    }
                }
            }
        }
        loop_headers.sort_unstable();
        loop_headers.dedup();
        Self {
            normal,
            unwind,
            exceptional,
            protection,
            targets,
            extents,
            valid,
            context_known,
            indices,
            continuations: Default::default(),
            producer_shape: Default::default(),
            output_fields: Default::default(),
            source_leaf: Default::default(),
            effects: Default::default(),
            guarded_store: Default::default(),
            call_prefix: Default::default(),
            argument_returns: Default::default(),
            hash_delegate_prefix: Default::default(),
            loop_headers, unwind_headers,
            loop_shapes: Default::default(),
            partial_evaluation: Default::default(),
            context_live: Default::default(),
        }
    }
    pub fn handler(
        &self,
        r: &Record,
        index: usize,
        handled: &IndexSet<usize>,
        transfer: bool,
        jump: Option<usize>,
    ) -> Option<usize> {
        self.protection[index].iter().rev().copied().find(|i| {
            let h = &r.catch_handlers[*i];
            !handled.contains(i)
                && (!transfer || h.kind == 1)
                && !jump.is_some_and(|j| {
                    let pc = r.instructions[j].pc;
                    // A jump to the end lands on the normal ensure path.
                    // mruby only enters the unwind handler past that boundary.
                    h.begin <= pc && pc <= h.end
                })
        })
    }
    pub(crate) fn context_reachable(
        &self,
        r: &Record,
        index: usize,
        interval: (u32, u32),
    ) -> bool {
        self.context_live.get_or_init(|| {
            let Some(predecessors) = self.predecessors() else {
                return BTreeMap::new();
            };
            // An active exception uses its handler extent. A handled flag
            // is observable only on a path back to the protected interval.
            let intervals = self.extents.values().copied()
                .chain(r.catch_handlers.iter().map(|h| (h.begin, h.end)));
            intervals.map(|(begin, end)| {
                let mut live = vec![false; r.instructions.len()];
                let mut pending: Vec<_> = r.instructions.iter().enumerate()
                    .filter(|(_, ins)| (begin..end).contains(&ins.pc))
                    .map(|(i, _)| i)
                    .collect();
                while let Some(i) = pending.pop() {
                    if !std::mem::replace(&mut live[i], true) {
                        pending.extend(predecessors[i].iter().copied());
                    }
                }
                ((begin, end), live)
            }).collect()
        }).get(&interval).and_then(|live| live.get(index)).copied().unwrap_or(true)
    }

    pub fn predecessors(&self) -> Option<Vec<IndexSet<usize>>> {
        if !self.valid || !self.context_known {
            return None;
        }
        let mut out = vec![IndexSet::new(); self.unwind.len()];
        for i in 0..out.len() {
            for j in self.unwind[i].iter().chain(self.exceptional[i].iter()) {
                out[*j].insert(i);
            }
        }
        Some(out)
    }
}

fn jump_target(ins: &Instruction, after: i64) -> Option<u32> {
    if ins.aot_jump_target.is_some() {
        return None;
    }
    let &raw = ins.args.last()?;
    let offset = if raw >= 32768 { raw - 65536 } else { raw };
    u32::try_from(after.checked_add(offset)?).ok()
}

#[cfg(test)]
mod tests {
    use super::Instruction;
    use serde_json::json;
    use std::rc::Rc;

    #[test]
    fn cloned_instructions_share_annotations_and_preserve_the_wire_format() {
        let row = json!({
            "pc": 0, "op": "SEND", "args": [1, 0, 0], "aot_jump_target": 0,
            "core_fixed": {"id": 42, "owner": "String", "name": "length"}
        });
        let original: Instruction = serde_json::from_value(row.clone()).unwrap();
        let copy = original.clone();
        assert_eq!(serde_json::to_value(&copy).unwrap(), row);
        assert!(Rc::ptr_eq(&original.core_fixed.unwrap(), &copy.core_fixed.unwrap()));
        assert!(Rc::ptr_eq(&original.aot_jump_target.unwrap(), &copy.aot_jump_target.unwrap()));
        let plain: Instruction = serde_json::from_value(json!({"pc":0,"op":"RETURN"})).unwrap();
        assert!(plain.aot_jump_target.is_none() && plain.core_fixed.is_none());
    }
}
