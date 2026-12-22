//! Predict which operands the next interval needs. Only the guards and
//! recorded field accesses in the proof can authorize replay.
use super::{Demand, Path};
use crate::{expr::Types, ivar_getter, machine::{Activation, Machine}, opcode::Opcode::*, value::Value};

impl Path {
    fn resolve<'a>(&self, m: &'a Machine, frame: &'a Activation) -> Option<&'a Value> {
        let mut value = frame.registers.get(self.0)?;
        for field in &self.1 {
            value = if let Some(row) = m.state.world_ivars.get(value) {
                row.get(field)?
            } else {
                m.state.object(value).ok()?.ivars.get(field)?
            };
        }
        Some(value)
    }
}

// A source method can use a sparse receiver: its own instructions will
// encounter the same guard. Require the subsequent dispatch to agree.
pub(super) fn source(m: &Machine, receiver: &Value, name: &str, implicit: bool) -> Option<u64> {
    if !matches!(receiver, Value::Local(_) | Value::Saved(_)) { return None; }
    let owner = m.world.owner(receiver, &m.state).ok()?;
    let (rid, closure, entry) = m.world.clone().lookup(&owner, name, implicit, true, false, None).ok()??;
    (closure.is_null() && m.world.snapshot["core_methods"][entry].as_u64() != Some(rid)).then_some(rid)
}

pub(super) fn reader(m: &Machine, rid: u64) -> Option<&str> {
    let ivar_getter::Reader::Instance(symbol) = m.ivar_readers.get(&rid)? else { return None };
    Some(m.records.get(&rid)?.symbols.get(*symbol)?)
}

impl Demand {
    // Propagate operand origins along short forward paths. This estimates
    // the demands in one pass, without re-running a whole prefix per field.
    // At an ambiguous join a missing origin only loses a hint: the proof
    // checks every observation independently on both arms.
    pub(super) fn seed(m: &Machine, frame: &Activation, limit: usize) -> Self {
        let mut demand = Self::default();
        let start = frame.pc;
        let end = limit.min(start + 48);
        let count = frame.registers.len();
        let mut incoming = vec![None; end - start];
        incoming[0] = Some((0..count).map(|i| Some(Path(i, vec![]))).collect::<Vec<_>>());
        for pc in start..end {
            let Some(mut origins) = incoming[pc - start].take() else { continue; };
            let ins = &frame.record.instructions[pc];
            if crate::flow::terminal(&ins.op) || matches!(ins.op, GetConstant | JumpUnwind | Exception | Rescue | RaiseIf)
                || frame.flow.protection[pc] != frame.flow.protection[start] { continue; }
            let (uses, defs) = crate::frame_liveness::operands(ins, count);
            if ins.op != Move {
                for (i, origin) in origins.iter().enumerate() {
                    if let Some(path) = origin {
                        if uses.bit(i as u64) && path.0 != 0 { demand.registers.insert(path.0); }
                    }
                }
            }
            let dst = ins.args.first().copied().unwrap_or_default() as usize;
            let symbol = || ins.args.get(1).and_then(|i| frame.record.symbols.get(*i as usize));
            let root = Path(0, vec![]);
            let output = match ins.op {
                LoadSelf => Some(root),
                Move => ins.args.get(1).and_then(|i| origins.get(*i as usize)?.clone()),
                GetIvar | SetIvar => symbol().map(|key| demand.field(root, key)),
                SendZero | SendSelfZero | Send | SendSelf if ins.args.get(2).copied().unwrap_or_default() == 0 => {
                    let implicit = matches!(ins.op, SendSelf | SendSelfZero);
                    let path = if implicit { Some(root) } else { origins.get(dst).cloned().flatten() };
                    path.and_then(|path| {
                        let value = path.resolve(m, frame)?;
                        if let Some(rid) = source(m, value, symbol()?, implicit) {
                            if let Some(field) = reader(m, rid) {
                                return Some(demand.field(path, field));
                            }
                            for op in m.records.get(&rid)?.instructions.iter().take(32) {
                                if matches!(op.op, GetIvar | SetIvar) {
                                    let key = m.records[&rid].symbols.get(*op.args.get(1)? as usize)?;
                                    demand.field(path.clone(), key);
                                }
                            }
                            return None;
                        }
                        if m.state.object(value).is_ok_and(|o| o.kind == "Instance"
                            && o.ivars.len() <= 8 && o.ivars.values().all(|v| matches!(v,
                                Value::Nil | Value::Bool(_) | Value::Integer(_) |
                                Value::Dynamic { types: Types::INT | Types::BOOL, .. })))
                        {
                            // Only predict a complete layout for a small
                            // scalar record. Never expand an unknown graph.
                            demand.whole.insert(path.clone());
                        }
                        None
                    })
                }
                _ => None,
            };
            for (i, slot) in origins.iter_mut().enumerate() {
                if defs.bit(i as u64) { *slot = if i == dst { output.clone() } else { None }; }
            }
            for &next in &frame.flow.normal[pc] {
                if next <= pc || next >= end { continue; }
                let target = &mut incoming[next - start];
                if let Some(prior) = target {
                    for (old, new) in prior.iter_mut().zip(&origins) {
                        if old != new { *old = None; }
                    }
                } else { *target = Some(origins.clone()); }
            }
        }
        demand
    }

    fn field(&mut self, mut path: Path, name: &str) -> Path {
        self.fields.entry(path.clone()).or_default().insert(name.to_owned());
        path.1.push(name.to_owned());
        path
    }
}
