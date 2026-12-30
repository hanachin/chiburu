//! A development compiler keeps the entry state of editable Ruby calls.
//! Each revision starts from the same closed graph and immutable call inputs.
mod tail;
pub(crate) use tail::continuation;
mod splice;
use super::{Call, Machine, ReturnTo};
use crate::{application::Application, ids::NodeId, plan::Node, residual_cfg::Graph};
use serde_json::Value;
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet},
    rc::Rc,
};

#[derive(Debug)]
pub(crate) struct Entry {
    machine: Machine,
    first_expression: usize,
    invocation: Option<(Call, ReturnTo)>,
}

// Several Ruby calls and snapshots can precede one residual node.
// Keep the call frontier as well as the expression allocation frontier.
struct Point {
    slot: NodeId,
    machine: Rc<Machine>,
    calls: usize,
    first_expression: usize,
}

#[derive(Default)]
struct Journal {
    targets: BTreeSet<u64>,
    calls: BTreeMap<u64, usize>,
    cuts: Vec<(NodeId, Rc<Entry>)>,
    positions_read: BTreeSet<u64>,
    sites: BTreeSet<(u64, usize, usize)>,
    opaque: BTreeSet<u64>,
    observes_trace: bool,
    captured: BTreeSet<u64>,
    dispatch: Option<(u64, usize, usize)>,
    reached: BTreeMap<u64, BTreeMap<u32, usize>>,
    points: BTreeMap<u64, BTreeMap<usize, Vec<Point>>>,
    saved: BTreeMap<u64, usize>,
    truncated: BTreeSet<(u64, usize)>,
}

thread_local! {
    static JOURNAL: RefCell<Journal> = RefCell::default();
    static ACTIVE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

pub(crate) fn begin(m: &Machine) {
    if std::env::var_os("CHIBURU_EDIT_WORKER").is_none() || m.stack.len() != 1 {
        return;
    }
    let targets = m.world.snapshot["edit_records"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_u64)
        .collect();
    let mut journal = Journal {
        targets,
        ..Default::default()
    };
    if let Some((call, _)) = m.edit_entry.as_ref().and_then(|e| e.invocation.as_ref()) {
        journal.calls.insert(call.rid, 1);
    }
    JOURNAL.replace(journal);
    ACTIVE.set(true);
}

// The solver may try a proof on a clone of the caller, then inline the
// same send. Both are covered by the pre-dispatch input. Count it once,
// even if a speculative activation is thrown away before its first step.
pub(crate) struct Dispatch(Option<(u64, usize, usize)>);

impl Drop for Dispatch {
    fn drop(&mut self) {
        JOURNAL.with_borrow_mut(|j| j.dispatch = self.0);
    }
}

pub(crate) fn dispatch(slot: NodeId, m: &Machine, call: &Call) -> Option<Dispatch> {
    if !ACTIVE.get() {
        return None;
    }
    let caller = m.stack.last()?;
    let entry = enter(m, call, &ReturnTo::Caller, false)?;
    let key = (call.rid, Rc::as_ptr(&caller.identity) as usize, caller.pc);
    JOURNAL.with_borrow_mut(|j| {
        j.cuts.push((slot, entry));
        Some(Dispatch(j.dispatch.replace(key)))
    })
}

pub(crate) fn enter(m: &Machine, call: &Call, return_to: &ReturnTo, residual: bool) -> Option<Rc<Entry>> {
    // A Rack adapter can run another call on an empty stack while it
    // finishes the response. Only the original entry owns a root checkpoint.
    let entry = matches!(return_to, ReturnTo::RackResponse)
        || (matches!(return_to, ReturnTo::Caller)
            && m.entry_result == Some(crate::application::EntryResult::Text));
    if entry && m.stack.is_empty() {
        if std::env::var_os("CHIBURU_EDIT_WORKER").is_some()
            && m.world.snapshot["edit_records"]
                .as_array()
                .is_some_and(|ids| ids.iter().any(|id| *id == call.rid))
        {
            return Some(Rc::new(Entry {
                machine: m.clone(),
                first_expression: m.expressions.try_borrow().ok()?.nodes.len(),
                invocation: Some((call.clone(), return_to.clone())),
            }));
        }
        return None;
    }
    if !ACTIVE.get() {
        return None;
    }
    JOURNAL.with_borrow_mut(|j| {
        if !j.targets.contains(&call.rid) {
            return None;
        }
        if !m.building_graph() && m.stack.is_empty() {
            return None;
        }
        if let Some(caller) = m.stack.last() {
            let key = (call.rid, Rc::as_ptr(&caller.identity) as usize, caller.pc);
            if j.dispatch == Some(key) {
                return None;
            }
            j.sites.insert(key);
        }
        *j.calls.entry(call.rid).or_default() += 1;
        if residual || !m.at_entry() || !m.building_graph() {
            return None;
        }
        Some(Rc::new(Entry {
            machine: m.clone(),
            first_expression: m.expressions.try_borrow().ok()?.nodes.len(),
            invocation: Some((call.clone(), return_to.clone())),
        }))
    })
}

// Some sends are discharged without pushing a frame. A shortcut must
// belong to a recorded dispatch, or the regular solver must run.
pub(super) fn shortcut(m: &Machine, id: u64) {
    if !ACTIVE.get() || !m.building_graph() {
        return;
    }
    JOURNAL.with_borrow_mut(|j| {
        if !j.targets.contains(&id) {
            return;
        }
        if !m.stack.last().is_some_and(|caller| {
            j.sites
                .contains(&(id, Rc::as_ptr(&caller.identity) as usize, caller.pc))
        }) {
            j.opaque.insert(id);
        }
    });
}

pub(crate) fn editable(id: u64) -> bool {
    ACTIVE.get() && JOURNAL.with_borrow(|j| j.targets.contains(&id))
}

pub(crate) fn observe_trace() {
    if ACTIVE.get() {
        JOURNAL.with_borrow_mut(|j| j.observes_trace = true);
    }
}

// Constructing a trace for an exception does not itself expose it to
// Ruby. Conversely, reading a trace cannot observe frames never captured.
pub(crate) fn capture_position(id: u64) {
    if ACTIVE.get() {
        JOURNAL.with_borrow_mut(|j| {
            j.captured.insert(id);
        });
    }
}

pub(crate) fn read_position(id: u64) {
    if ACTIVE.get() {
        JOURNAL.with_borrow_mut(|j| {
            j.positions_read.insert(id);
        });
    }
}

// Coordinates are in the original graph. A new suffix may only replace a
// complete set of incoming paths, never the first path to a shared node.
pub(crate) fn position(slot: NodeId, m: &Machine) {
    if !ACTIVE.get() {
        return;
    }
    let Some(frame) = m.stack.last() else { return };
    let id = frame.record.id;
    JOURNAL.with_borrow_mut(|j| {
        if !j.targets.contains(&id) || !frame.record.children.is_empty() || !frame.record.catch_handlers.is_empty()
        {
            return;
        }
        let pc = frame.pc;
        let maximum = j.reached.entry(id).or_default().entry(slot.0).or_default();
        *maximum = (*maximum).max(pc);
        // Keep every potential join in short bodies. In larger methods
        // prefer boundaries of calls, branch targets, and returns.
        if pc < 2
            || frame.record.instructions.len() > 40
                && !frame
                    .record
                    .instructions
                    .get(pc - 1)
                    .is_some_and(|i| i.op.as_str().contains("SEND"))
                && !frame.flow.targets.contains(&Some(pc))
                && !frame
                    .record
                    .instructions
                    .get(pc)
                    .is_some_and(|i| i.op.as_str().contains("SEND") || i.op.as_str().starts_with("RET"))
        {
            return;
        }
        // Cap speculative interior snapshots independently of entry coverage.
        if *j.saved.get(&id).unwrap_or(&0) < 512 && j.saved.len() <= 64 {
            j.points.entry(id).or_default().entry(pc).or_default().push(Point {
                slot,
                machine: Rc::new(m.clone()),
                calls: j.cuts.len(),
                first_expression: m.expressions.borrow().nodes.len(),
            });
            *j.saved.entry(id).or_default() += 1;
        } else if j.points.get(&id).is_some_and(|positions| positions.contains_key(&pc)) {
            // A partial set is still useful as a destination. It cannot
            // replace every incoming edge to start a revision.
            j.truncated.insert((id, pc));
        }
    });
}

fn prefix_cuts(
    j: &Journal,
    graph: &Graph,
    raw: &Value,
    length: usize,
    changed: &BTreeSet<u64>,
) -> Option<BTreeMap<u32, Rc<Entry>>> {
    use crate::flow::Flow;
    let id = raw["id"].as_u64()?;
    let positions = j.points.get(&id)?;
    let reached = j.reached.get(&id)?;
    let (body, _) = Machine::decode_record(id, raw).ok()?;
    let flow = Flow::decode(&body);
    if !flow.valid || !body.catch_handlers.is_empty() || !body.children.is_empty() {
        return None;
    }
    let mut parents = vec![Vec::new(); graph.edges.len()];
    for (at, edges) in graph.edges.iter().enumerate() {
        for next in edges.ordered() {
            parents[next].push(at);
        }
    }
    'candidate: for (&pc, points) in positions.range(..=length).rev() {
        let first = &points.first()?.machine;
        let old = first.stack.last()?;
        if j.truncated.contains(&(id, pc)) || pc >= body.instructions.len() || old.record.nlocals != body.nlocals {
            continue;
        }
        // No previous alternative may jump over the checkpoint, nor may a
        // back edge enter the retained prefix. A live register in the new
        // suffix must have survived every spill along the old prefix.
        let separates = |f: &Flow| {
            f.normal.iter().enumerate().all(|(i, successors)| {
                successors
                    .iter()
                    .all(|&n| if i < pc { n <= pc && n > i } else { n >= pc })
            })
        };
        if !separates(&old.flow) || !separates(&flow) {
            continue;
        }
        let Some(prior) = first.register_liveness(old) else {
            continue;
        };
        let Some(next) = crate::frame_liveness::analyze(&first.records, &body, &flow) else {
            continue;
        };
        if (&prior.before[pc] & &next.before[pc]) != next.before[pc] {
            continue;
        }
        let mut covered = vec![false; parents.len()];
        for Point { slot, .. } in points {
            covered[slot.0 as usize] = true;
        }
        for (n, incoming) in parents.iter().enumerate() {
            if !incoming.is_empty() && incoming.iter().all(|&p| covered[p]) {
                covered[n] = true;
            }
        }
        if reached.iter().any(|(&at, &end)| end >= pc && !covered[at as usize]) {
            continue;
        }
        let mut selected = BTreeMap::new();
        for Point {
            slot,
            machine: state,
            first_expression: first,
            ..
        } in points
        {
            if !Rc::ptr_eq(&state.stack.last()?.record, &old.record) {
                return None;
            }
            let mut machine = state.as_ref().clone();
            let flow = machine.flow_for(&body);
            let frame = machine.stack.last_mut()?;
            frame.record = body.clone();
            frame.flow = flow;
            frame.registers.resize(body.nregs, crate::value::Value::Nil);
            machine.flush().ok()?;
            if selected
                .insert(
                    slot.0,
                    Rc::new(Entry {
                        machine,
                        invocation: None,
                        first_expression: *first,
                    }),
                )
                .is_some()
            {
                continue 'candidate;
            }
        }
        if !independent(j, graph, changed, id, &selected) {
            continue;
        }
        if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
            eprintln!("edit prefix {id} {pc}/{length} paths {}", points.len());
        }
        return Some(selected);
    }
    None
}

// Moving the restart point inside one method must not bypass another
// edited call or enter a caller suspended in its old body. Mark the arms
// reached by each side, including multiple calls at the same residual node.
fn independent(
    j: &Journal,
    graph: &Graph,
    changed: &BTreeSet<u64>,
    id: u64,
    points: &BTreeMap<u32, Rc<Entry>>,
) -> bool {
    if changed.len() == 1 {
        return true;
    }
    let mut reached = vec![0u8; graph.edges.len()];
    for (at, entry) in &j.cuts {
        let rid = entry.invocation.as_ref().unwrap().0.rid;
        if changed.contains(&rid) {
            reached[at.0 as usize] |= if rid == id { 1 } else { 2 };
        }
    }
    for (i, edges) in graph.edges.iter().enumerate() {
        for next in edges.ordered() {
            reached[next] |= reached[i];
        }
    }
    points.keys().all(|&at| reached[at as usize] == 1)
        && j.cuts.iter().all(|(at, entry)| {
            !changed.contains(&entry.invocation.as_ref().unwrap().0.rid) || reached[at.0 as usize] != 3
        })
}

pub(crate) fn record(slot: NodeId, entry: Rc<Entry>, main: bool) {
    // Re-entering the application's root during replay must not append
    // a checkpoint to the baseline used by the following revision.
    if main && ACTIVE.get() {
        JOURNAL.with_borrow_mut(|j| j.cuts.push((slot, entry)));
    }
}

fn private<T: Clone>(cell: &Rc<RefCell<T>>) -> Rc<RefCell<T>> {
    Rc::new(RefCell::new(cell.borrow().clone()))
}

fn bind_expressions(plan: &mut crate::plan::Plan, base: &Application) {
    // The emitter verifies that every expression ID belongs to a single arena.
    // Old function bodies refer only to its unchanged prefix.
    for function in &mut plan.native_functions {
        if let Some(body) = &mut function.body {
            if Rc::ptr_eq(&body.expressions, &base.plan.expressions) {
                Rc::make_mut(body).expressions = plan.expressions.clone();
            }
        }
    }
}

pub enum Revision {
    Changed(Application),
    Original { visits: u64, program: Option<String> },
}

pub fn resume(base: &Application, command: &Value) -> Result<Revision, String> {
    ACTIVE.set(false);
    let _texts = crate::value::TextScope::new();
    let records = command["records"].as_array().ok_or("missing records")?;
    let mut changed = records
        .iter()
        .map(|r| r["id"].as_u64().ok_or("missing id"))
        .collect::<Result<BTreeSet<_>, _>>()?;
    let moved: BTreeMap<_, _> = command["locations"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_u64)
        .filter_map(|id| records.iter().find(|r| r["id"] == id).map(|r| (id, r)))
        .collect();
    let graph = Graph::application(&base.plan)?;
    let cuts = JOURNAL.with_borrow(|j| {
        for &id in moved.keys() {
            if j.positions_read.contains(&id) {
                if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
                    eprintln!(
                        "edit position {id} direct {} trace {}",
                        j.positions_read.contains(&id),
                        j.observes_trace
                    );
                }
                return Err("observed source location");
            }
            // An exposed backtrace can see this location only along
            // paths that actually entered the body. Recompute those paths.
            if !j.observes_trace || !j.captured.contains(&id) {
                changed.remove(&id);
            }
        }
        let mut cuts = BTreeMap::new();
        let mut seen = BTreeMap::new();
        for (slot, entry) in &j.cuts {
            let rid = entry.invocation.as_ref().unwrap().0.rid;
            *seen.entry(rid).or_insert(0usize) += 1;
            if changed.contains(&rid) {
                cuts.entry(slot.0).or_insert_with(|| entry.clone());
            }
        }
        if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
            eprintln!(
                "edit records {changed:?}, paths {}, unrecorded {:?}",
                cuts.len(),
                j.opaque
            );
        }
        if changed
            .iter()
            .any(|rid| j.opaque.contains(rid) || !seen.contains_key(rid) || seen.get(rid) != j.calls.get(rid))
        {
            return Err("incomplete call coverage");
        }
        for raw in records {
            let id = raw["id"].as_u64().unwrap();
            if !changed.contains(&id) {
                continue;
            }
            let Some(length) = command["prefixes"][id.to_string()].as_u64() else {
                continue;
            };
            if let Some(points) = prefix_cuts(j, &graph, raw, length as usize, &changed) {
                cuts.retain(|_, entry| entry.invocation.as_ref().is_none_or(|(call, _)| call.rid != id));
                cuts.extend(points);
            }
        }
        Ok(cuts)
    })?;
    let mut app = base.clone();
    app.plan.expressions = private(&base.plan.expressions);
    crate::backtrace_values::relink(&mut app.plan.expressions.borrow_mut(), &moved);
    if changed.is_empty() {
        app.plan.instruction_visits = 0;
        app.plan.outlined_visits = 0;
        bind_expressions(&mut app.plan, base);
        return Ok(Revision::Changed(app));
    }
    let mut cuts = cuts;
    // Replay starts at the earliest affected call. A path may rejoin
    // only past the last edited call, including those covered here.
    let mut kept = vec![false; graph.edges.len()];
    kept[graph.root] = true;
    for (id, edges) in graph.edges.iter().enumerate() {
        if !kept[id] {
            cuts.remove(&(id as u32));
        } else if !cuts.contains_key(&(id as u32)) {
            for target in edges.ordered() {
                kept[target] = true;
            }
        }
    }
    let first = &cuts.values().next().ok_or("no entered body")?.machine;
    // Generated code may already have occupied the next ID after the
    // snapshot. Allocate descendants with the same allocator used by eval.
    let added = command["added"].as_array().map_or(&[][..], |v| v.as_slice());
    let mut linked = records.clone();
    if !added.is_empty() {
        let start = first
            .generated_code
            .borrow_mut()
            .reserve(first, added.len())
            .map_err(|e| format!("{e:?}"))?;
        let mut mapping = BTreeMap::new();
        for (i, child) in added.iter().enumerate() {
            let from = child["id"].as_u64().ok_or("missing child record")?;
            mapping.insert(from, start + i as u64);
        }
        linked.extend_from_slice(added);
        for row in &mut linked {
            if let Some(&to) = mapping.get(&row["id"].as_u64().ok_or("missing record id")?) {
                row["id"] = to.into();
            }
            for child in row["children"].as_array_mut().into_iter().flatten() {
                if let Some(&to) = mapping.get(&child.as_u64().ok_or("invalid child")?) {
                    *child = to.into();
                }
            }
        }
    }
    app.source_records += added.len();
    let plan = &mut app.plan;
    if !Rc::ptr_eq(&first.expressions, &base.plan.expressions) {
        return Err("different expression arena".into());
    }
    let registry = private(&first.recursive_methods);
    let admission = private(&first.native_admission);
    let heap = private(&first.heap_strings);
    let regexp = private(&first.world.literal_regexp);
    plan.rack_responses = std::mem::take(&mut app.responses);
    let old_root = plan.root;
    plan.instruction_visits = 0;
    plan.outlined_visits = 0;
    let mut branches = crate::analysis_limits::Branches::default();
    let mut verified = None;
    let mut program = None;
    // Proofs may depend on the replaced instructions. Let paths share
    // new proofs within this revision, without mutating the baseline.
    let summaries: Rc<RefCell<crate::pure_summaries::Summaries>> = Rc::default();
    if first.pure_summaries.borrow().memos.is_some() {
        summaries.borrow_mut().memos = Some(Default::default());
    }
    let prefixes = crate::call_prefix::guards::Cache::default();
    let before = registry.borrow().visits;
    let budget = first.node_budget;
    let mut redirects = BTreeMap::new();
    let old_nodes = plan.nodes.len();
    for (slot, entry) in cuts {
        let mut m = entry.machine.clone();
        m.expressions = plan.expressions.clone();
        m.recursive_methods = registry.clone();
        m.heap_strings = heap.clone();
        m.native_admission = admission.clone();
        m.world.literal_regexp = regexp.clone();
        m.request_work = None;
        m.trace_log = None;
        m.profile_run = Default::default();
        m.restart_reuse = None;
        m.method_resume = None;
        m.argument_prefixes = prefixes.clone();
        m.pure_summaries = summaries.clone();
        // Replacing a record invalidates dispatch caches, including the
        // fast paths for methods that have not changed. Start a fresh cache
        // for the new program only if the original dispatch scope was intact.
        // A request-local modification must still disable these shortcuts.
        let stable = m.world.dispatch_unchanged();
        for row in &linked {
            let id = row["id"].as_u64().ok_or("invalid record")?;
            let (body, reader) = Machine::decode_record(id, row)?;
            m.world.link_generated(&body, Rc::new(row.clone()));
            m.records.insert(id, body);
            m.ivar_readers.remove(&id);
            if let Some(reader) = reader {
                m.ivar_readers.insert(id, reader);
            }
        }
        if stable {
            m.world.cache_analysis();
            if let Some(contracts) = &mut m.contracts {
                contracts.cache_analysis(&m.world);
            }
        }
        verified = Some(m.records.clone());
        if plan.pure_summaries.is_some() && program.is_none() {
            program = Some(m.world.initialized_program_sha256()?);
        }
        if let Some((call, return_to)) = entry.invocation.clone() {
            m.enter_with(call, return_to).map_err(|e| format!("{e:?}"))?;
            m.begin_graph();
        }
        let root = plan.push(Node::Response);
        redirects.insert(slot, root);
        let _scope = JOURNAL.with_borrow(|j| tail::prepare(j, &graph, &changed, slot, entry.first_expression, &m));
        plan.root = Some(root);
        crate::symbolic::analyze_work(plan, root, m, &mut None, &mut branches, None)
            .map_err(|e| format!("{e:?}"))?;
        if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
            eprintln!("edit slot {slot} visits {}", plan.instruction_visits);
        }
        if branches.deferred != 0 || admission.borrow().dirty || crate::load_hints::pending() {
            return Err("needs discovery".into());
        }
    }
    plan.root = old_root;
    // Do not renumber the entire suffix if all paths have retained the
    // original continuation without leaving any observable action.
    let unchanged = moved.is_empty()
        && added.is_empty()
        && splice::identity(plan, old_nodes, &redirects, base.plan.expressions.borrow().nodes.len());
    if unchanged {
        plan.nodes.truncate(old_nodes);
    } else if plan.nodes[old_nodes..]
        .iter()
        .any(|n| matches!(n, Node::Jump(next) if (next.0 as usize)<old_nodes))
    {
        splice::connect(plan, old_nodes, &redirects)?;
    } else {
        for (slot, root) in redirects {
            plan.nodes[slot as usize] = Node::Jump(root);
            plan.rack_responses.remove(&(slot as usize));
        }
    }
    plan.native_functions = registry.borrow().functions.clone();
    crate::native_admission::verify(plan, &verified.ok_or("no records")?).map_err(|e| format!("{e:?}"))?;
    bind_expressions(plan, base);
    if let Some(report) = &mut plan.pure_summaries {
        report["initialized_program_sha256"] = program.clone().into();
    }
    plan.instruction_visits += registry.borrow().visits.saturating_sub(before);
    if plan.instruction_visits > budget {
        return Err("edit exceeds analysis budget".into());
    }
    if !crate::row_map::stable_encodings(plan) {
        return Err("changed row encoding".into());
    }
    heap.borrow().validate().map_err(|e| format!("{e:?}"))?;
    plan.ordered_hash_iterations = crate::hash_iteration::validate(plan).map_err(|e| format!("{e:?}"))?;
    app.responses = std::mem::take(&mut plan.rack_responses);
    app.regexp_definitions = regexp.borrow().definitions();
    if unchanged
        && command["original"] == true
        && plan.native_functions.len() == base.plan.native_functions.len()
        && app.regexp_definitions == base.regexp_definitions
    {
        let current = plan.expressions.borrow();
        let original = base.plan.expressions.borrow();
        if current.optional_request_fields == original.optional_request_fields
            && current.required_request_fields == original.required_request_fields
            && current.request_field_names == original.request_field_names
            && current.request_fields_utf8 == original.request_fields_utf8
        {
            if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
                eprintln!("edit wasm original graph");
            }
            return Ok(Revision::Original {
                visits: plan.instruction_visits,
                program,
            });
        }
    }
    Ok(Revision::Changed(app))
}
