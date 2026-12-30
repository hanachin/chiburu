//! Source context for rejected admission passes. Keep diagnostics outside
//! Failure: speculative execution compares failures and can discard them.
use crate::{builtins::Failure, expr::Types, machine::{Activation, Machine}, value::Value};
use serde::Serialize;
use std::{cell::RefCell, fmt::Write, rc::Rc};

#[derive(Debug, PartialEq, Serialize)]
struct Frame {
    irep: u64,
    index: usize,
    method: Option<String>,
    file: Option<String>,
    line: Option<u64>,
}

impl Frame {
    fn capture(m: &Machine, a: &Activation) -> Self {
        let location = a.record.instructions.get(a.pc)
            .and_then(|ins| crate::backtrace_values::location(m, a.record.id, ins.pc).ok().flatten());
        Self {
            irep: a.record.id, index: a.pc,
            method: crate::continuation_boundary::method_entry(&m.state, a),
            file: location.map(|(file, _)| file.to_owned()), line: location.map(|(_, line)| line),
        }
    }
}

// Only inspect existing facts. In particular Machine::resolve would record
// additional dependencies on saved objects for an incremental build.
fn inferred(m: &Machine, value: &Value) -> String {
    let value = m.state.resolve_alias(value);
    match value {
        Value::Dynamic { types, .. } => {
            let mut names = m.world.runtime_classes.iter()
                .filter_map(|(domain, _, class)| types.contains(domain).then_some(class))
                .collect::<Vec<_>>();
            let instance;
            if types.contains(Types::INSTANCE) {
                instance = crate::arrays::objects::live::class(m, value).unwrap_or_else(|_| "instance".into());
                names.push(&instance);
            }
            if names.is_empty() { return "unknown".into(); }
            names.join(" | ")
        }
        Value::Class(name) => format!("Class<{name}>"),
        Value::Local(_) | Value::Saved(_) => m.world.owner(value, &m.state).unwrap_or_else(|_| "unknown".into()),
        _ => value.class().into(),
    }
}

#[derive(Debug, PartialEq, Serialize)]
struct Call {
    receiver: String,
    selector: String,
    arguments: Vec<String>,
}

fn call(m: &Machine, a: &Activation) -> Option<Call> {
    use crate::opcode::Opcode::*;
    let ins = a.record.instructions.get(a.pc)?;
    let q = &ins.args;
    let dest = usize::try_from(*q.first()?).ok()?;
    let reg = |i| a.registers.get(i);
    let arg = |i| reg(i).map(|v| inferred(m, v));
    let mut arguments = Vec::new();
    let (receiver, selector) = match ins.op {
        Send | SendZero | SendBlock | SendSelf | SendSelfZero | SendSelfBlock => {
            let receiver = if matches!(ins.op, SendSelf | SendSelfZero | SendSelfBlock) {
                &a.receiver
            } else { reg(dest)? };
            let name = a.record.symbols.get(*q.get(1)? as usize)?;
            let encoded = q.get(2).copied().unwrap_or(0);
            let mut slot = dest + 1;
            match encoded & 15 {
                15 => { arguments.push(format!("*{}", arg(slot)?)); slot += 1; }
                count => for _ in 0..count { arguments.push(arg(slot)?); slot += 1; },
            }
            match (encoded >> 4) & 15 {
                15 => { arguments.push(format!("**{}", arg(slot)?)); slot += 1; }
                count => for _ in 0..count {
                    arguments.push(format!("keyword {}", arg(slot + 1)?));
                    slot += 2;
                },
            }
            if matches!(ins.op, SendBlock | SendSelfBlock) {
                arguments.push(format!("&{}", arg(slot)?));
            }
            (receiver, name.as_str())
        }
        BlockCall => {
            let count = usize::try_from(*q.get(1)?).ok()?;
            let args = a.registers.get(dest + 1..(dest + 1).checked_add(count)?)?;
            let receiver = reg(dest)?;
            if let Value::Symbol(selector) = receiver {
                let (receiver, args) = args.split_first()?;
                arguments.extend(args.iter().map(|v| inferred(m, v)));
                (receiver, selector.as_ref())
            } else {
                arguments.extend(args.iter().map(|v| inferred(m, v)));
                (receiver, "call")
            }
        }
        AddImmediate | AddImmediateLocal => { arguments.push("Integer".into()); (reg(dest)?, "+") }
        SubtractImmediate | SubtractImmediateLocal => { arguments.push("Integer".into()); (reg(dest)?, "-") }
        GetIndexZero => { arguments.push("Integer".into()); (reg(*q.get(1)? as usize)?, "[]") }
        SetIndex => { arguments.extend([arg(dest + 1)?, arg(dest + 2)?]); (reg(dest)?, "[]=") }
        StringConcat => (reg(dest + 1)?, "to_s"),
        _ => {
            let name = match ins.op {
                GetIndex => "[]", Add => "+", Subtract => "-", Multiply => "*", Divide => "/", Equal => "==",
                Less => "<", LessEqual => "<=", Greater => ">", GreaterEqual => ">=", _ => return None,
            };
            arguments.push(arg(dest + 1)?);
            (reg(dest)?, name)
        }
    };
    Some(Call { receiver: inferred(m, receiver), selector: selector.into(), arguments })
}

#[derive(Debug, PartialEq, Serialize)]
struct Site {
    opcode: Option<String>,
    call: Option<Call>,
    frames: Vec<Frame>,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Trace(Rc<RefCell<Option<(String, Site)>>>);

impl Trace {
    fn take(&self, reason: &str) -> Option<Site> {
        self.0.borrow_mut().take().filter(|(saved, _)| saved == reason).map(|(_, site)| site)
    }
}

/// A caller may propagate a nested refusal or recover from a failed probe.
/// Extend only the error being propagated, and never retain a Machine.
pub(crate) fn at(m: &Machine, reason: String) -> Failure {
    let full = format!("{reason}; at {}", crate::analysis_limits::stack(m));
    let trace = &m.profile_run.refusal;
    let mut site = trace.take(&reason).unwrap_or_else(|| {
        let leaf = m.stack.last();
        Site {
            opcode: leaf.and_then(|a| a.record.instructions.get(a.pc)).map(|i| i.op.as_str().to_owned()),
            call: leaf.and_then(|a| call(m, a)),
            frames: Vec::new(),
        }
    });
    site.frames.extend(m.stack.iter().rev().map(|a| Frame::capture(m, a)));
    trace.0.replace(Some((full.clone(), site)));
    Failure::Refusal(full)
}

#[derive(Serialize)]
struct Group {
    id: usize,
    reason: String,
    site: Option<Site>,
    count: u64,
    instruction_visits: u64,
    repeated_instruction_visits: u64,
}

#[derive(Default, Serialize)]
#[serde(transparent)]
pub(crate) struct History {
    groups: Vec<Group>,
    #[serde(skip)]
    last: usize,
}

impl History {
    pub(crate) fn record(&mut self, reason: &str, trace: &Trace, visits: u64) -> usize {
        let site = trace.take(reason);
        if let Some(group) = self.groups.iter_mut().find(|g| g.reason == reason && g.site == site) {
            self.last = group.id;
            group.count += 1;
            group.instruction_visits += visits;
            group.repeated_instruction_visits += visits;
            return group.id;
        }
        let id = self.groups.len() + 1;
        self.last = id;
        self.groups.push(Group { id, reason: reason.into(), site, count: 1,
            instruction_visits: visits, repeated_instruction_visits: 0 });
        id
    }

    pub(crate) fn first(&self) -> Option<&str> { self.groups.first().map(|g| g.reason.as_str()) }

    pub(crate) fn explain(&self, error: &Failure) -> String {
        let Some(first) = self.groups.first() else { return String::new() };
        let mut text = String::new();
        if let Some(last) = self.groups.get(self.last - 1).filter(|g| g.id != first.id) {
            match error {
                Failure::Refusal(reason) if &last.reason == reason => last.describe(&mut text, "Final"),
                // A replay can exhaust its budget on an earlier path. Keep
                // the reason the previous analysis stopped visible as well.
                Failure::Budget(_) => {
                    last.describe(&mut text, "Last");
                    let _ = write!(text, "\n  {}", last.reason.escape_debug());
                }
                _ => {}
            }
        }
        first.describe(&mut text, "First");
        text
    }
}

impl Group {
    fn describe(&self, text: &mut String, label: &str) {
        let _ = write!(text, "\n{label} admission refusal (count {}, {} instruction visits, {} on repeats)",
            self.count, self.instruction_visits, self.repeated_instruction_visits);
        let Some(site) = &self.site else { return };
        if let Some(call) = &site.call {
            let _ = write!(text, "\n  {}#{}({})", call.receiver.escape_debug(), call.selector.escape_debug(), call.arguments.join(", ").escape_debug());
        } else if let Some(op) = &site.opcode {
            let _ = write!(text, "\n  {op}");
        }
        for frame in &site.frames {
            match (&frame.file, frame.line) {
                (Some(path), Some(line)) => { let _ = write!(text, "\n    from {}:{line}", path.escape_debug()); }
                _ => { let _ = write!(text, "\n    from irep {}:{}", frame.irep, frame.index); }
            }
            if let Some(method) = &frame.method { let _ = write!(text, " in {}", method.escape_debug()); }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine, world::World};
    use serde_json::json;

    fn machine() -> Machine {
        let world = World::new(json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 4, "ilen": 10, "symbols": ["fetch"],
                "debug_source_maps": [{"file": "app.rb", "points": [[0, 8], [6, 10], [9, 11]]}],
                "instructions": [
                    {"pc": 0, "op": "MOVE", "args": [1, 0]},
                    {"pc": 6, "op": "SEND", "args": [1, 0, 1]},
                    {"pc": 9, "op": "RETURN", "args": [1]}
                ]}]
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        m.enter(machine::Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil, block: Value::Nil,
            keywords: vec![], entry: Some("App#call".into()), destination: 0,
        }).unwrap();
        m.stack[0].pc = 1;
        m.stack[0].registers[1] = Value::Environment;
        m.stack[0].registers[2] = Value::text("sensitive");
        m
    }

    #[test]
    fn repeated_refusals_require_the_same_operation_types_and_path() {
        let mut m = machine();
        let mut history = History::default();
        for (value, visits, id) in [(Value::text("a"), 10, 1), (Value::int(1), 20, 2), (Value::text("b"), 5, 1)] {
            m.stack[0].registers[2] = value;
            let Failure::Refusal(reason) = at(&m, "unsupported".into()) else { panic!() };
            assert_eq!(history.record(&reason, &m.profile_run.refusal, visits), id);
        }
        assert_eq!(history.groups[0].count, 2);
        assert_eq!(history.groups[0].instruction_visits, 15);
        assert_eq!(history.groups[0].repeated_instruction_visits, 5);
        let message = history.explain(&Failure::Budget("limit".into()));
        assert!(message.contains("Hash#fetch(String)"));
        assert!(message.contains("app.rb:10 in App#call"));
    }

    #[test]
    fn exhausted_replay_shows_the_latest_distinct_refusal_once() {
        let mut history = History::default();
        let budget = Failure::Budget("limit".into());
        history.record("earlier", &Trace::default(), 2);
        assert!(!history.explain(&budget).contains("Last admission"));
        history.record("blocked write", &Trace::default(), 3);
        let message = history.explain(&budget);
        assert!(message.contains("First admission refusal"));
        assert!(message.contains("Last admission refusal"));
        assert_eq!(message.matches("blocked write").count(), 1);
        history.record("earlier", &Trace::default(), 5);
        assert!(!history.explain(&budget).contains("Last admission"));
    }

    #[test]
    fn nested_failure_keeps_leaf_and_discarded_probe_cannot_describe_another_failure() {
        let mut m = machine();
        let Failure::Refusal(inner) = at(&m, "unsupported".into()) else { panic!() };
        m.stack[0].pc = 0;
        let Failure::Refusal(outer) = at(&m, inner) else { panic!() };
        let site = m.profile_run.refusal.take(&outer).unwrap();
        assert_eq!(site.call.as_ref().unwrap().selector, "fetch");
        assert_eq!(site.frames.iter().map(|f| f.line).collect::<Vec<_>>(), [Some(10), Some(8)]);
        assert!(!serde_json::to_string(&site).unwrap().contains("sensitive"));
        let _ = at(&m, "discarded".into());
        assert!(m.profile_run.refusal.take("other").is_none());
    }
}
