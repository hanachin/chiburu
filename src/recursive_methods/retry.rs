//! Keep the completed parts of a solve when its caller needs more fields.
//! Each child owns a consecutive range of native IDs. Cross-range reads
//! additionally name the exact published functions they observed. A fresh
//! call must still bind the current pointers and exception context.
use super::{Function, Machine, Registry, restart};
use crate::{expr, heap_strings, ids::ExprId, native_admission};
use std::{cell::RefCell, collections::BTreeMap, rc::Rc};

const MIN_VISITS: u64 = 1024;
const MAX_EXPRESSIONS: usize = 32_768;

#[derive(Clone, Debug, Default)]
pub(super) struct Groups(BTreeMap<usize, Rc<Group>>);

#[derive(Clone, Debug, Default)]
struct External {
    observed: BTreeMap<usize, u64>,
    unstable: bool,
}

impl External {
    fn note(&mut self, f: &Function) {
        self.unstable |= f.body.is_none()
            || *self.observed.entry(f.id).or_insert(f.incarnation) != f.incarnation;
    }
}

#[derive(Clone, Debug)]
pub(super) struct Scope {
    owner: usize,
    start: usize,
    recording: Option<(usize, RefCell<External>)>,
    saved: Groups,
    pinned: bool,
}

impl Scope {
    pub(super) fn new(owner: usize, start: usize, saved: Option<Groups>) -> Self {
        Self { owner, start, recording: None, saved: saved.unwrap_or_default(), pinned: false }
    }

    pub(super) fn take(self) -> Option<Groups> {
        self.pinned.then_some(self.saved)
    }
}

// Observe calls even if their results fold away. Enclosing captures must
// see transitive reads, including dependencies of a replayed group.
pub(super) fn observe_call(registry: &Registry, callee: usize) {
    let function = &registry.functions[callee];
    if function.body.is_none() && crate::load_hints::inputs::active() && restart::initial_result(function) {
        crate::load_hints::inputs::pending(callee, function.incarnation, function.rid);
    } else {
        crate::load_hints::inputs::native(callee, function.body.as_ref());
    }
    for scope in &registry.retries {
        if let Some((first, reads)) = &scope.recording {
            if callee < *first { reads.borrow_mut().note(&registry.functions[callee]); }
        }
    }
}

fn live(functions: &[Function], dependencies: &BTreeMap<usize, u64>) -> bool {
    dependencies.iter().all(|(&id, &incarnation)| functions.get(id)
        .is_some_and(|f| f.incarnation == incarnation && f.body.is_some()))
}

// Retain storage, not reachability. New calls republish each range
// independently. Everything after the last surviving range is disposable.
pub(super) fn rollback(m: &Machine, id: usize, start: usize) -> bool {
    let mut registry = m.recursive_methods.borrow_mut();
    let Registry { retries, functions, .. } = &mut *registry;
    let Some(scope) = retries.last_mut().filter(|s| s.owner == id) else { return false };
    scope.saved.0.retain(|&first, group| {
        (group.start == start || group.end <= start)
            && live(functions, &group.dependencies)
            && functions.get(first..first + group.functions.len()).is_some_and(|current|
                current.iter().zip(&group.functions).all(|(a, b)| a.incarnation == b.incarnation))
    });
    let Some(last) = scope.saved.0.values().max_by_key(|g| g.end) else { return false };
    let mut arena = m.expressions.borrow_mut();
    arena.truncate(start.max(last.end));
    arena.isolate_retry(ExprId(last.start as u32), ExprId(last.end as u32), &last.facts);
    scope.pinned = true;
    true
}

#[derive(Debug)]
struct Group {
    functions: Vec<Function>,
    dependencies: BTreeMap<usize, u64>,
    source: Option<crate::load_hints::inputs::Inputs>,
    start: usize,
    escapes: BTreeMap<ExprId, bool>,
    end: usize,
    facts: expr::PrefixFacts,
    input: heap_strings::Facts,
    output: heap_strings::Facts,
    admission: native_admission::Pass,
    speculation: restart::Speculation,
    reads: restart::Reads,
    options: restart::Options,
    producer_dependent: bool,
    rejections: usize,
    visits: u64,
}

pub(super) struct Capture {
    scope: usize,
    start: usize,
    revision: u64,
    rejections: usize,
    input: heap_strings::Facts,
    speculation: restart::Speculation,
    producers: u64,
}

fn scope(registry: &Registry, m: &Machine, first: usize) -> Option<usize> {
    let owner = m.native_frame.as_ref()?.function;
    if owner >= first || registry.functions.len() != first + 1 { return None; }
    registry.retries.iter().rposition(|s| s.owner == owner)
}

impl Capture {
    pub(super) fn start(m: &Machine, first: usize) -> Option<Self> {
        let mut registry = m.recursive_methods.borrow_mut();
        let index = scope(&registry, m, first)?;
        if registry.retries[index].recording.is_some() { return None; }
        let f = &registry.functions[first];
        if !f.environment || f.receiver_kind.is_some()
            || !crate::projection_reads::dependencies::stable_dispatch(m) { return None; }
        let scope = &mut registry.retries[index];
        scope.recording = Some((first, RefCell::default()));
        let start = scope.start;
        let pass = m.native_admission.borrow();
        m.expressions.borrow_mut().begin_escape_reads(ExprId(start as u32));
        Some(Self {
            start, scope: index,
            revision: pass.revision, rejections: registry.rejected_projections.len(),
            speculation: restart::Speculation::capture(&pass),
            input: m.heap_strings.borrow().clone(),
            producers: registry.value_producer_observations,
        })
    }

    pub(super) fn finish(mut self, m: &Machine, visits: u64, complete: bool, source: Option<crate::load_hints::inputs::Inputs>) {
        let escapes = m.expressions.borrow_mut().end_escape_reads();
        let mut registry = m.recursive_methods.borrow_mut();
        let index = self.scope;
        let (first, external) = registry.retries[index].recording.take().unwrap();
        if !complete || visits < MIN_VISITS { return; }
        let pass = m.native_admission.borrow();
        let arena = m.expressions.borrow();
        let end = arena.nodes.len();
        let functions = &registry.functions[first..];
        if end.saturating_sub(self.start) > MAX_EXPRESSIONS
            || registry.rejected_projections.len() != self.rejections
            || pass.revision != self.revision || !self.speculation.seal(&pass)
            || !(first..registry.functions.len()).all(|id|
                native_admission::proven(id, &m.records, &registry.functions, false))
        { return; }
        let mut external = external.into_inner();
        for f in functions {
            let Some(body) = &f.body else { return };
            for id in native_admission::calls(body).into_iter().filter(|&id| id < first) {
                external.note(&registry.functions[id]);
            }
        }
        let dependencies = external.observed;
        if external.unstable || !live(&registry.functions, &dependencies)
            || dependencies.keys().any(|&id| !native_admission::proven(id, &m.records, &registry.functions, false))
        { return; }
        let mut reads = restart::Reads::recorded(m);
        reads.admission.extend(functions.iter().map(|f| f.rid));
        let group = Group {
            source, dependencies, functions: functions.to_vec(), start: self.start, end, escapes,
            facts: arena.retry_facts(ExprId(self.start as u32), ExprId(end as u32)),
            speculation: self.speculation,
            input: self.input, output: m.heap_strings.borrow().clone(), admission: pass.clone(),
            reads, options: restart::Options::current(m),
            producer_dependent: !registry.independent_of_value_producers_since(self.producers),
            rejections: self.rejections, visits,
        };
        registry.retries[index].saved.0.insert(first, Rc::new(group));
    }
}

pub(super) fn restore(m: &Machine, first: usize, formals: usize) -> bool {
    let mut registry = m.recursive_methods.borrow_mut();
    let Some(index) = scope(&registry, m, first) else { return false };
    let scope = &registry.retries[index];
    // Only the next attempt can consume a pinned group. In particular,
    // speculative siblings in the original attempt cannot see it.
    let Some(saved) = scope.saved.0.get(&first).filter(|g| g.end <= scope.start).cloned() else { return false };
    let mut arena = m.expressions.borrow_mut();
    let pass = m.native_admission.borrow();
    let reason = if !restart::same_inputs(&registry.functions[first], &saved.functions[0]) {
        Some("signature")
    } else if !live(&registry.functions, &saved.dependencies) {
        Some("callee")
    } else if !crate::projection_reads::dependencies::stable_dispatch(m)
        || saved.options != restart::Options::current(m)
        || saved.reads.discovered.iter().any(|(id, found)| m.discovered_native_methods.contains(id) != *found) {
        Some("dispatch")
    } else if !saved.speculation.accounted_for(&pass) {
        Some("continuation_replay")
    } else if pass.binding_error_shapes != saved.admission.binding_error_shapes
        || !pass.satisfies_transfer(&saved.admission, &saved.reads.admission, saved.source.as_ref()) {
        Some("admission")
    } else if registry.rejected_projections.len() != saved.rejections {
        Some("rejections")
    } else if *m.heap_strings.borrow() != saved.input {
        Some("heap")
    } else if !arena.matches_escapes(&saved.escapes) {
        Some("escapes")
    } else if formals < saved.end ||
        arena.retry_facts(ExprId(saved.start as u32), ExprId(saved.end as u32)) != saved.facts {
        Some("arena")
    } else { None };
    if let Some(reason) = reason {
        *registry.reuse.retry.misses.entry(reason).or_default() += 1;
        return false;
    }
    crate::load_hints::inputs::inherit(saved.source.as_ref());
    for &id in saved.dependencies.keys() { observe_call(&registry, id); }
    saved.reads.forward(m);
    if saved.producer_dependent {
        registry.value_producer_observations += 1;
    }
    // The new actuals precede this suffix. Use the original formals named
    // in the retained body and build a fresh call with those actuals.
    arena.truncate(formals);
    arena.forward_escape_reads(&saved.escapes);
    registry.functions.truncate(first);
    registry.functions.extend_from_slice(&saved.functions);
    *m.heap_strings.borrow_mut() = saved.output.clone();
    if first > registry.retries[index].owner + 1 { registry.reuse.retry.later_hits += 1; }
    registry.reuse.retry.hits += 1;
    registry.reuse.retry.recorded_visits += saved.visits;
    registry.reuse.instruction_visits_saved += saved.visits;
    m.profile_run.restart_build(saved.functions[0].rid, "restored in caller retry", saved.visits);
    true
}
