//! Optional streaming diagnostics for static compilation.
use serde_json::{json, Map, Value};
use std::{
    cell::RefCell,
    collections::{BTreeSet, HashSet},
    io::{self, Write},
    rc::Rc,
    time::{Duration, Instant},
};

const PREFIX: &str = "[chiburu.static] ";

#[derive(Clone, Copy, Debug)]
pub struct Reporter {
    started: Instant,
    interval: Duration,
}

#[derive(Clone, Debug)]
pub(crate) struct TraceLog {
    reporter: Reporter,
    origins: Rc<RefCell<HashSet<(Rc<str>, u64, u32)>>>,
    native_records: Rc<BTreeSet<u64>>,
    samples: Rc<std::cell::Cell<u64>>,
    native_calls: Rc<RefCell<HashSet<(u64, usize, u64, &'static str)>>>,
}

impl TraceLog {
    // A single inlined callback can contain a large number of child
    // queues. Sample across them, including work before their first exit.
    pub(crate) fn sample(&self, m: &crate::machine::Machine) {
        if self.native_records.is_empty() { return; }
        let visits = self.samples.get() + 1;
        self.samples.set(visits);
        if visits % 8192 != 0 || !m.stack.iter().any(|f| self.native_records.contains(&f.record.id)) { return; }
        self.reporter.event("source_sample", json!({
            "visits": visits, "frames": m.stack.iter().rev().take(14)
                .map(|frame| (frame.record.id, frame.pc)).collect::<Vec<_>>(),
            "expressions": m.expressions.borrow().nodes.len(),
        }));
    }

    pub(crate) fn representation_demand(&self, m: &crate::machine::Machine, reason: &str) {
        if !m.stack.iter().any(|frame| self.native_records.contains(&frame.record.id)) { return; }
        self.reporter.event("representation_demand", json!({
            "reason": reason,
            "frames": m.stack.iter().rev().take(12).map(|frame|
                (frame.record.id, frame.pc)).collect::<Vec<_>>(),
        }));
    }

    pub(crate) fn checkpoint(&self, row: Value) { self.reporter.event("work_checkpoint", row); }
    pub(crate) fn outline_declined(&self, caller: u64, pc: usize, callee: u64, reason: &str, visits: u64, closed: bool) {
        self.reporter.event("costly_outline_declined", json!({
            "caller": caller, "instruction_index": pc, "callee": callee,
            "reason": reason, "candidate_native_visits": visits, "kept_closed_callees": closed,
        }));
    }

    pub(crate) fn source_loop(&self, record: u64, fields: impl FnOnce() -> Value) {
        if self.native_records.contains(&record) {
            self.reporter.event("source_loop", fields());
        }
    }

    pub(crate) fn native_body(&self, record: u64, fields: impl FnOnce() -> Value) {
        if self.native_records.contains(&record) {
            self.reporter.event("native_body", fields());
        }
    }

    pub(crate) fn native_signature(&self, record: u64, fields: impl FnOnce() -> Value) {
        if self.native_records.contains(&record) {
            self.reporter.event("native_signature", fields());
        }
    }

    pub(crate) fn native_rejection(&self, call: &crate::machine::Call, reason: impl FnOnce() -> String) {
        if self.native_records.contains(&call.rid) {
            self.reporter.event("native_rejection", json!({
                "irep": call.rid, "entry": call.entry, "reason": reason(),
            }));
        }
    }

    pub(crate) fn native_call(
        &self, machine: &crate::machine::Machine, call: &crate::machine::Call,
        outcome: &'static str,
    ) {
        if !self.native_records.contains(&call.rid) {
            return;
        }
        let Some(frame) = machine.stack.last() else { return };
        if self.native_calls.borrow_mut().insert((frame.record.id, frame.pc, call.rid, outcome)) {
            self.reporter.event("native_call", json!({
                "caller": frame.record.id, "instruction_index": frame.pc,
                "callee": call.rid, "entry": call.entry, "outcome": outcome,
                "positionals": call.args.len(), "block": call.block != crate::value::Value::Nil,
                "enclosing_function": machine.native_frame.as_ref().map(|frame| frame.function),
            }));
        }
    }

    pub(crate) fn opaque_origin(&self, machine: &crate::machine::Machine, class: &Rc<str>, frames: &[String]) {
        let Some(frame) = machine.stack.last() else { return };
        let Some(instruction) = frame.record.instructions.get(frame.pc) else { return };
        let (irep, pc) = (frame.record.id, instruction.pc);
        if self.origins.borrow_mut().insert((class.clone(), irep, pc)) {
            self.reporter.event("opaque_error_origin", json!({
                "exception_class": class, "location": {"irep": irep, "pc": pc},
                "source_frames": &frames[..frames.len().min(2)],
            }));
        }
    }
}

pub(crate) struct Pass {
    reporter: Reporter,
    number: u32,
    started: Instant,
    next: Instant,
    completed_visits: u64,
    before: Value,
    pub(crate) visits: u64,
}

fn interval(value: &str) -> Result<Duration, String> {
    value.parse::<f64>().ok()
        .and_then(|seconds| Duration::try_from_secs_f64(seconds).ok())
        .filter(|duration| !duration.is_zero())
        .ok_or_else(|| "log interval must be finite and positive".into())
}

fn memory() -> Value {
    // Linux exposes both measurements in KiB, without an FFI dependency.
    let status = std::fs::read_to_string("/proc/self/status").unwrap_or_default();
    let bytes = |field| status.lines().find_map(|line| {
        let mut row = line.strip_prefix(field)?.split_whitespace();
        let value = row.next()?.parse::<u64>().ok()?;
        (row.next()? == "kB").then(|| value.saturating_mul(1024))
    });
    json!({"rss_bytes": bytes("VmRSS:"), "peak_rss_bytes": bytes("VmHWM:")})
}

impl Reporter {
    pub fn configured(enabled: Option<bool>, seconds: Option<&str>) -> Result<Option<Self>, String> {
        let configured = std::env::var("CHIBURU_STATIC_VERBOSE").ok()
            .is_some_and(|value| matches!(value.to_ascii_lowercase().as_str(), "1" | "true" | "yes"));
        // Explicit interval errors are CLI errors, even when logging is off.
        let seconds = seconds.map(interval).transpose()?;
        if !enabled.unwrap_or(configured) {
            return Ok(None);
        }
        let interval = match seconds {
            Some(value) => value,
            None => interval(&std::env::var("CHIBURU_STATIC_LOG_INTERVAL").unwrap_or_else(|_| "5".into()))?,
        };
        Ok(Some(Self { started: Instant::now(), interval }))
    }

    pub(crate) fn event(self, event: &str, fields: Value) {
        let mut row = memory();
        if let (Some(row), Value::Object(fields)) = (row.as_object_mut(), fields) {
            row.extend(fields);
            row.insert("event".into(), event.into());
            row.insert("elapsed_seconds".into(), self.started.elapsed().as_secs_f64().into());
        }
        let mut stderr = io::stderr().lock();
        let _ = writeln!(stderr, "{PREFIX}{row}").and_then(|_| stderr.flush());
    }

    pub fn phase<T, E>(self, name: &str, work: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
        let started = Instant::now();
        self.event("phase_start", json!({"phase": name}));
        let result = work();
        self.event("phase_end", json!({
            "phase": name, "outcome": if result.is_ok() { "complete" } else { "failed" },
            "seconds": started.elapsed().as_secs_f64(),
        }));
        result
    }

    pub(crate) fn begin_pass(self, number: u32, completed_visits: u64, before: Value) -> Pass {
        let started = Instant::now();
        self.event("pass_start", json!({
            "pass_number": number, "instruction_visits": 0, "total_instruction_visits": completed_visits,
        }));
        Pass { reporter: self, number, started, next: started, completed_visits, before, visits: 0 }
    }
}

pub fn phase<T, E>(reporter: Option<Reporter>, name: &str, work: impl FnOnce() -> Result<T, E>) -> Result<T, E> {
    match reporter {
        Some(reporter) => reporter.phase(name, work),
        None => work(),
    }
}

impl Pass {
    pub(crate) fn trace_log(&self) -> TraceLog {
        let native_records = std::env::var("CHIBURU_NATIVE_TRACE_IREPS").unwrap_or_default()
            .split(',').filter_map(|item| item.trim().parse().ok()).collect();
        TraceLog {
            reporter: self.reporter, origins: Default::default(), native_records: Rc::new(native_records), samples: Default::default(),
            native_calls: Default::default(),
        }
    }

    pub(crate) fn progress_due(&mut self) -> bool {
        let now = Instant::now();
        if now < self.next {
            return false;
        }
        self.next = now.checked_add(self.reporter.interval).unwrap_or(now);
        true
    }

    fn emit(&self, event: &str, mut fields: Value) {
        fields["pass_number"] = self.number.into();
        fields["pass_seconds"] = self.started.elapsed().as_secs_f64().into();
        let visits = fields["instruction_visits"].as_u64().unwrap_or_default();
        fields["total_instruction_visits"] = (self.completed_visits + visits).into();
        self.reporter.event(event, fields);
    }

    pub(crate) fn hotspots(&self, mut fields: Value) {
        fields["instruction_visits"] = fields["visits"].clone();
        self.emit("pass_profile", fields);
    }

    pub(crate) fn progress(&self, fields: Value) {
        self.emit("progress", fields);
    }

    pub(crate) fn finish(self, outcome: &str, reason: Option<String>, after: Value) {
        self.emit("pass_end", json!({
            "instruction_visits": self.visits, "outcome": outcome, "reason": reason,
            "updates": changes(&self.before, &after),
        }));
    }
}

fn changes(before: &Value, after: &Value) -> Value {
    let mut report = Map::new();
    for (name, values) in after.as_object().into_iter().flatten() {
        let changed: Vec<_> = match values {
            Value::Object(rows) => rows.iter().filter_map(|(target, value)| {
                let previous = &before[name][target];
                (previous != value).then(|| {
                    let added: Vec<_> = match value {
                        Value::Array(values) => values.iter()
                            .filter(|value| previous.as_array().is_none_or(|old| !old.contains(value)))
                            .take(5).cloned().collect(),
                        _ => vec![value.clone()],
                    };
                    json!({"target": target, "added": added})
                })
            }).collect(),
            value if &before[name] != value => vec![json!({"target": name, "added": [value]})],
            _ => Vec::new(),
        };
        if !changed.is_empty() {
            report.insert(name.clone(), json!({
                "changed_count": changed.len(), "examples": changed.into_iter().take(5).collect::<Vec<_>>(),
            }));
        }
    }
    report.into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn changes_keep_only_new_facts_and_changed_signatures() {
        let before = json!({"reads": {"2": [["a"]]}, "signatures": {"1": ["String"]}});
        let after = json!({"reads": {"2": [["a"], ["b"]]}, "signatures": {"1": ["NilClass", "String"]}});
        assert_eq!(changes(&before, &after), json!({
            "reads": {"changed_count": 1, "examples": [{"target": "2", "added": [["b"]]}]},
            "signatures": {"changed_count": 1, "examples": [{"target": "1", "added": ["NilClass"]}]},
        }));
        for invalid in ["0", "-1", "nan", "inf", "1e99", ""] {
            assert!(interval(invalid).is_err(), "{invalid}");
        }
    }
}
