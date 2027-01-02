//! Static work queue. Its input contains symbols and type domains, never requests.
mod scheduler;
pub(crate) use scheduler::{join, span::Span};
use crate::return_region::{self, Region, Target};
use crate::{
    analysis_limits::{self, Branches, DiscoveryEdge},
    builtins::Failure,
    ids::{LoopId, NodeId},
    join_diagnostics::Status,
    machine::{Call, Completion, Machine, Step},
    plan::{Effect, Exit, Node, Plan},
    value::Value,
};
use std::rc::Rc;
type R<T> = Result<T, Failure>;
fn pointer_field(kind: &str, pending: &Value) -> Value {
    Value::Pointer {
        id: Box::new(Value::Record(kind.into(), Rc::new(vec![pending.clone()]))),
        domain: None,
    }
}
pub fn error_from_pointer(class: &str, pending: &Value) -> Value {
    Value::Error {
        class: class.into(),
        message: Box::new(pointer_field("exception_message", pending)),
        identity: Box::new(pending.clone()),
        backtrace: Box::new(pointer_field("exception_backtrace", pending)),
        cause: Box::new(pointer_field("exception_cause", pending)),
        cause_explicit: true,
    }
}
fn finish(
    plan: &mut Plan,
    slot: NodeId,
    mut m: Machine,
    completion: Completion,
    region: &mut Option<&mut Region<'_>>,
) -> R<()> {
    let index = slot.0 as usize;
    if m.source_loop.is_some() && (m.world.request_dispatch_changed || m.world.request_constants_changed) {
        return Err("Ruby loop changes method or constant definitions".into());
    }
    // A source region returns to the same activation and keeps its
    // exception's runtime slots. Let the receiving handler inspect the
    // alternatives; the region's exit does not need a class of its own.
    if region.is_none() && m.array_callback_depth != 0 {
        if let Completion::Raise(error) = &completion {
            if m.native_frame.is_some() && m.array_callback_depth == 1 {
                if let Some(forwarded) = crate::exception_union::shared_return(&m, error) {
                    return crate::recursive_methods::finish(plan, slot, m, Completion::Raise(forwarded));
                }
            }
            if let Some(alternatives) = crate::exception_union::Alternatives::exception(error) {
                let mut variants = alternatives.possible(&m).into_iter().peekable();
                let mut tail = slot;
                while let Some((code, error)) = variants.next() {
                    let concrete = Completion::Raise(error.clone());
                    if variants.peek().is_none() {
                        return finish(plan, tail, m, concrete, region);
                    }
                    let test = alternatives.test(&m, vec![code]);
                    let yes = plan.push(Node::Response);
                    let no = plan.push(Node::Response);
                    plan.nodes[tail.0 as usize] = Node::Branch { test: test.clone(), yes, no };
                    let mut branch = m.clone();
                    branch.state.assume(test.clone(), true);
                    finish(plan, yes, branch, concrete, region)?;
                    m.state.assume(test, false);
                    tail = no;
                }
                return Err("empty exception alternatives at boundary".into());
            }
        }
    }
    if let Some(region) = region {
        return region.finish(plan, slot, m, completion);
    }
    if m.native_frame.is_some() && m.array_callback_depth == 1 {
        return crate::recursive_methods::finish(plan, slot, m, completion);
    }
    if m.at_entry() && m.entry_result == Some(crate::application::EntryResult::Text) {
        if !m.effects.is_empty() {
            return Err("export effects not lowered".into());
        }
        plan.nodes[index] = match completion {
            Completion::Return(value) => {
                let value = m.materialize(&value)?;
                if crate::expr::types(&value) != Some(crate::expr::Types::BYTES) {
                    return Err("Chiburu.export must return a String".into());
                }
                Node::TextResult(Some(value))
            }
            Completion::Raise(_) => Node::TextResult(None),
            Completion::Control(_) => return Err("unhandled export control transfer".into()),
        };
        return Ok(());
    }
    if let Some(mode) = crate::rack_response::mode(&m) {
        return crate::rack_response::finish(plan, slot, m, mode, completion);
    }
    if m.array_callback_depth != 0 {
        if let Some(materializations) = m.region_materializations {
            plan.iterator_materializations
                .insert(index, materializations);
        }
    }
    plan.nodes[index] = Node::Exit(std::rc::Rc::new(Exit {
        completion,
        state: m.state,
        effects: m.effects,
    }));
    Ok(())
}
/// Branch successors are installed by index; no recursive Rust continuation stack.
pub fn analyze(initial: Machine) -> R<Plan> {
    analyze_with_log(initial, &mut None, &mut 0)
}

pub(crate) fn analyze_with_log(
    initial: Machine, log: &mut Option<crate::analysis_log::Pass>, visits: &mut u64,
) -> R<Plan> {
    analyze_plan(initial, log, visits, None)
}

pub(crate) fn analyze_loop(initial: Machine, frontier: Option<&mut crate::source_while::Frontier<'_>>,
    visits: &mut u64) -> R<Plan> {
    analyze_plan(initial, &mut None, visits, frontier)
}

fn analyze_plan(
    mut initial: Machine, log: &mut Option<crate::analysis_log::Pass>, visits: &mut u64,
    frontier: Option<&mut crate::source_while::Frontier<'_>>,
) -> R<Plan> {
    initial.begin_graph();
    let native_registry = initial.recursive_methods.clone();
    let summaries = initial.pure_summaries.clone();
    let transfers = initial.source_transfers.clone();
    let records = initial.records.clone();
    let native_body = initial.native_frame.is_some();
    let count_native_body = native_body && initial.array_callback_depth == 1;
    let entry = initial.at_entry();
    if entry { crate::machine::edits::begin(&initial); }
    if entry { native_registry.borrow_mut().budget = initial.node_budget; }
    let mut profile = entry
        .then(|| crate::analysis_profile::Profile::configured(log.take(), initial.profile_run.clone()))
        .flatten();
    let mut plan = Plan::default();
    plan.runtime_classes = initial.world.runtime_classes.clone();
    plan.expressions = initial.expressions.clone();
    plan.analysis_limits = Some(analysis_limits::limits(&initial));
    plan.analysis_diagnostics = entry.then(crate::analysis_details::Details::configured).flatten();
    let placeholder = || Node::Response;
    let root = plan.push(placeholder());
    plan.root = Some(root);
    let limits = analysis_limits::QueueLimits::for_machine(&initial);
    let node_limit = limits.total;
    let meter = initial.request_work.clone();
    let native_profile = count_native_body.then(|| initial.stack.last().map(|f| (initial.profile_run.clone(), f.record.id))).flatten();
    let native_trace = count_native_body.then(|| {
        let frame = initial.stack.last()?;
        Some((initial.trace_log.clone()?, frame.record.id, frame.entry.clone()))
    }).flatten();
    let mut branches = Branches::default();
    let mut result = run_queue(&mut plan, root, initial, &mut profile, &mut branches, None, frontier);
    // Never publish a sampled entry or use its refusal as a final diagnostic.
    // Preserve explicit representation demands and enforce the ordinary budget.
    if branches.deferred != 0 && matches!(result, Ok(_) | Err(Failure::Refusal(_))) {
        result = Err(Failure::DiscoveryBranches(branches.deferred));
    }
    if entry {
        if let Some(work) = &meter {
            if let Err(error) = work.borrow().check() { result = Err(error); }
        }
    }
    if let Some((trace, record, entry)) = native_trace {
        trace.native_body(record, || serde_json::json!({
            "irep": record, "entry": entry, "instruction_visits": plan.instruction_visits,
            "branch_forks": branches.total, "graph_nodes": plan.nodes.len(),
            "outcome": result.as_ref().err().map(|error| format!("{error:?}")),
        }));
    }
    if let Some((run, rid)) = native_profile { run.native_body(rid, plan.instruction_visits); }
    // Charge expansions even when this body fails or gets discarded.
    // Callback plans have their own fork counters. Their instruction
    // visits already flow into the parent plan via nested_analysis_visits.
    {
        let mut registry = native_registry.borrow_mut();
        registry.branch_forks += branches.total as u64;
        if count_native_body {
            registry.visits += plan.instruction_visits;
            registry.body_analyses += 1;
        }
    }
    let total_visits = plan.instruction_visits + if entry { native_registry.borrow().visits } else { 0 };
    *visits = total_visits;
    if result.is_ok() && plan.instruction_visits - plan.outlined_visits > limits.direct {
        result = Err(Failure::Budget(format!("static body budget after {} direct visits (limit {})", plan.instruction_visits - plan.outlined_visits, limits.direct)));
    }
    if result.is_ok() && total_visits > node_limit {
        result = Err(Failure::Budget(format!(
            "static analysis total-work budget after {total_visits} instruction visits (limit {node_limit})"
        )));
    }
    if let Some(profile) = &mut profile {
        profile.rack_rejections = native_registry.borrow().rack_rejections.clone();
        profile.pure_summaries = Some(summaries.borrow().report());
        profile.complete(&result, total_visits, plan.instruction_visits, branches.total, plan.nodes.len(), meter.as_deref());
        *log = profile.take_log();
        if let Some(log) = log {
            log.visits = plan.instruction_visits + native_registry.borrow().visits;
        }
    }
    result?;
    if entry {
        plan.pure_summaries = Some(match &profile {
            Some(profile) => profile.pure_summaries.clone().unwrap_or_default(),
            None => summaries.borrow().report(),
        });
    }
    if let Some(report) = &mut plan.pure_summaries {
        report["source_intervals"] = transfers.borrow().interval_report();
    }
    plan.instruction_visits = total_visits;
    plan.analysis_function_branches = branches.report(root);
    if !native_body {
        let registry = native_registry.borrow();
        plan.native_functions = registry.functions.clone();
        plan.native_body_reuse = entry.then(|| serde_json::json!(registry.reuse));
        if entry {
            crate::native_admission::verify(&plan, &records)?;
        }
    }
    Ok(plan)
}

fn schedule_array_each(
    plan: &mut Plan,
    work: &mut Vec<(NodeId, Machine)>,
    slot: NodeId,
    root: NodeId,
    mut m: Machine,
    step: crate::host_each::EachStep,
    forks: &mut Branches,
    region: &mut Option<&mut Region<'_>>,
    unwind: &impl Fn(&mut Machine, Completion) -> R<Option<Completion>>,
) -> R<()> {
    let crate::host_each::EachStep { versions, before, iteration, exits, receiver, destination, after } = step;
    m.array_facts.empty_collectors(&before, &iteration);
    let (_, fields) = crate::arrays::objects::field_versions::loop_summary(
        &m.expressions.borrow(), &before, &iteration, exits.len(),
    );
    let mut slot = slot;
    for action in before {
        let next = plan.push(Node::Response);
        plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next };
        slot = next;
    }
    crate::string_scanner::forget_matches(&mut m);
    crate::string_mutability::forget_runtime_frozen(&mut m);
    crate::runtime_hashes::forget_frozen_checks(&mut m);
    let uncaught = region.is_none() && crate::rack_response::uncaught_error(&m);
    // An iterator still executes its effects and selects an exit at runtime.
    // Uncaught errors need no additional Ruby activation or symbolic state.
    let resumable = exits.iter().filter(|exit| {
        !uncaught || !matches!(exit, crate::host_each::EachExit::Raise(..))
    }).count();
    forks.expand(root, &m, resumable)?;
    let next = plan.push(Node::Response);
    let failure = (resumable < exits.len()).then(|| plan.rack_failure());
    let source_loop = iteration.source_loop_initial().is_some();
    let mut failures = Vec::with_capacity(exits.len());
    for (index, exit) in exits.into_iter().enumerate() {
        if let Some(target) = failure {
            if matches!(exit, crate::host_each::EachExit::Raise(..)) {
                failures.push(target);
                continue;
            }
        }
        let target = plan.push(Node::Response);
        let mut branch = m.clone();
        if let Some(v) = &versions {
            v.header.install(&mut branch.state, v.interrupted.clone());
        }
        if let Some(summary) = fields.get(index) {
            branch.array_facts.fields.install(summary);
        }
        if source_loop && !matches!(exit, crate::host_each::EachExit::Resume { .. }) {
            // The child has unwound the entire activation, including any
            // ensure protecting the latch. Do not run those handlers again.
            let frame = branch.stack.last_mut().unwrap();
            frame.handled.extend(frame.flow.protection[frame.pc].iter().copied());
        }
        // A source loop can transfer control out of the method. Restore the
        // selected edge's writes to captured locals and objects before unwinding.
        let writes = match &exit {
            crate::host_each::EachExit::Resume { writes, .. }
            | crate::host_each::EachExit::Return { writes, .. }
            | crate::host_each::EachExit::Raise(_, writes) => writes.as_slice(),
            crate::host_each::EachExit::Break(_) => &[],
        };
        for (location, value) in writes {
            location.write(&mut branch.state, value.clone())?;
        }
        match exit {
            crate::host_each::EachExit::Resume { pc, registers, .. } => {
                let frame = branch.stack.last_mut().unwrap();
                frame.pc = pc;
                for (i, value) in registers { frame.registers[i] = value; }
                work.push((target, branch));
            }
            crate::host_each::EachExit::Raise(error, _) => {
                if let Some(completion) = unwind(&mut branch, Completion::Raise(error))? {
                    finish(plan, target, branch, completion, region)?;
                } else {
                    work.push((target, branch));
                }
            }
            crate::host_each::EachExit::Break(value) => {
                crate::host_each::result(&mut branch, value, destination)?;
                work.push((target, branch));
            }
            crate::host_each::EachExit::Return { home, value, .. } => {
                let transfer = Completion::Control(Value::Transfer {
                    kind: "nonlocal_return".into(),
                    value: Box::new(value),
                    target: Box::new(home),
                });
                if let Some(completion) = unwind(&mut branch, transfer)? {
                    finish(plan, target, branch, completion, region)?;
                } else {
                    work.push((target, branch));
                }
            }
        }
        failures.push(target);
    }
    if let Some(v) = versions {
        v.header.install(&mut m.state, v.complete);
    }
    plan.nodes[slot.0 as usize] = Node::ArrayEach {
        iteration: Rc::new(iteration),
        next,
        failures,
    };
    if let Some(after) = after {
        schedule_after_each(plan, work, next, root, m, after, (receiver, destination), forks, region, unwind)?;
    } else if !source_loop {
        crate::host_each::result(&mut m, receiver, destination)?;
        work.push((next, m));
    } else {
        plan.nodes[next.0 as usize] = Node::RegionExit(usize::MAX);
    }
    Ok(())
}

fn schedule_after_each(
    plan: &mut Plan,
    work: &mut Vec<(NodeId, Machine)>,
    slot: NodeId,
    root: NodeId,
    mut m: Machine,
    after: crate::host_each::AfterEach,
    result: (Value, usize),
    forks: &mut Branches,
    region: &mut Option<&mut Region<'_>>,
    unwind: &impl Fn(&mut Machine, Completion) -> R<Option<Completion>>,
) -> R<()> {
    let uncaught = region.is_none() && crate::rack_response::uncaught_error(&m);
    let yes = if uncaught {
        plan.rack_failure()
    } else {
        forks.expand(root, &m, 1)?;
        let target = plan.push(Node::Response);
        let mut failure = m.clone();
        failure.state.assume(after.test.clone(), true);
        if let Some(completion) = unwind(&mut failure, Completion::Raise(after.error))? {
            finish(plan, target, failure, completion, region)?;
        } else {
            work.push((target, failure));
        }
        target
    };
    let no = plan.push(Node::Response);
    // The pending error belongs to the send. Advancing the caller first
    // can skip a rescue whose protected range ends at that instruction.
    crate::host_each::result(&mut m, result.0, result.1)?;
    m.state.assume(after.test.clone(), false);
    plan.nodes[slot.0 as usize] = Node::Branch { test: after.test, yes, no };
    work.push((no, m));
    Ok(())
}

// Preserve program order even when several snapshots or mutations
// were obtained in one transfer. Rejoin the queue only after the last.
fn append_actions(plan: &mut Plan, mut slot: NodeId, actions: Vec<crate::runtime_hashes::Action>) -> NodeId {
    for action in actions {
        let next = plan.push(Node::Response);
        plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next };
        slot = next;
    }
    slot
}

fn schedule_native(
    plan: &mut Plan,
    work: &mut Vec<(NodeId, Machine)>,
    slot: NodeId,
    root: NodeId,
    mut machine: Machine,
    destination: usize,
    invocation: crate::recursive_methods::Invocation,
    source_call: Call,
    forks: &mut Branches,
    region: &mut Option<&mut Region<'_>>,
    unwind: &impl Fn(&mut Machine, Completion) -> R<Option<Completion>>,
) -> R<()> {
    let Some(action) = invocation.action else {
        let value = invocation.result.ok_or("pure native call has no scalar result")?;
        crate::arrays::returning(&mut machine, value, destination)?;
        work.push((slot, machine));
        return Ok(());
    };
    let mut errors = invocation.errors;
    let terminal_errors = !errors.is_empty() && region.is_none() && crate::rack_response::uncaught_error(&machine);
    let error_forks = if terminal_errors { 0 } else { errors.len() };
    forks.expand(
        root, &machine, error_forks + invocation.throws.len() + invocation.normal_causes.len().saturating_sub(1),
    )?;
    crate::string_mutability::forget_runtime_frozen(&mut machine);
    crate::runtime_hashes::forget_frozen_checks(&mut machine);
    let first = plan.push(Node::Response);
    plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next: first };
    let mut tail = first;
    for (frame, index, pointer, domain) in invocation.reload {
        let (target, cell) = crate::capture::slot(&machine.state, frame, 0, index)?.ok_or("missing capture home")?;
        let (value, action) = crate::request_environment::read_cell(&machine, pointer, domain);
        crate::capture::write(&mut machine.state, &target, index, cell, value)?;
        if machine.stack.last().is_some_and(|f| f.frame == target) { machine.reload()?; }
        let next = plan.push(Node::Response);
        plan.nodes[tail.0 as usize] = Node::IteratorHash { action: action.into(), next };
        tail = next;
    }
    if terminal_errors {
        let mut tests = errors.drain(..).map(|(test, _, _)| test);
        let initial = tests.next().expect("at least one native error");
        let mut arena = machine.expressions.borrow_mut();
        let test = tests.try_fold(initial, |test, next| arena.select(test, Value::Bool(true), next))?;
        drop(arena);
        let yes = plan.rack_failure();
        let no = plan.push(Node::Response);
        plan.nodes[tail.0 as usize] = Node::Branch { test: test.clone(), yes, no };
        machine.state.assume(test, false);
        tail = no;
    }
    let raised = errors.into_iter().map(|(test, error, writes)| (test, Completion::Raise(error), writes));
    let transfers = invocation.throws.into_iter().map(|(test, value)| (test, Completion::Control(value), vec![]));
    for (test, completion, cause_writes) in raised.chain(transfers) {
        let yes = plan.push(Node::Response);
        let no = plan.push(Node::Response);
        plan.nodes[tail.0 as usize] = Node::Branch { test: test.clone(), yes, no };
        let mut branch = machine.clone();
        branch.state.assume(test.clone(), true);
        machine.state.assume(test, false);
        for (target, cause) in cause_writes {
            branch.state.exception_causes.insert(target, cause);
        }
        if let Some(completion) = unwind(&mut branch, completion)? {
            finish(plan, yes, branch, completion, region)?;
        } else {
            work.push((yes, branch));
        }
        tail = no;
    }
    if let Some(result) = invocation.result {
        if invocation.normal_causes.len() > 1
            && (invocation.assignment.is_some()
                || invocation.binding.is_some())
        {
            return Err("native continuation cannot publish multiple exception cause cases".into());
        }
        for (test, writes) in invocation.normal_causes {
            let Some(test) = test else {
                machine.state.exception_causes.extend(writes);
                break;
            };
            let yes = plan.push(Node::Response);
            let no = plan.push(Node::Response);
            plan.nodes[tail.0 as usize] = Node::Branch { test: test.clone(), yes, no };
            let mut branch = machine.clone();
            branch.state.assume(test.clone(), true);
            machine.state.assume(test, false);
            branch.state.exception_causes.extend(writes);
            branch.iterator_hash_reads.install_bindings(&invocation.normal_binding_writes);
            branch.iterator_hash_reads.install(invocation.normal_hash_writes.clone());
            crate::arrays::returning(&mut branch, result.clone(), destination)?;
            work.push((yes, branch));
            tail = no;
        }
        if let Some(test) = invocation.first_normal_status {
            machine.state.assume(test, true);
        }
        machine.iterator_hash_reads.install_bindings(&invocation.normal_binding_writes);
        machine.iterator_hash_reads.install(invocation.normal_hash_writes);
        if let Some(prefix) = invocation.assignment {
            machine.enter(source_call)?;
            let frame = machine.stack.last_mut().ok_or("missing assignment continuation")?;
            frame.pc = prefix.end;
            frame.registers[prefix.value] = result;
            machine.flush()?;
            work.push((tail, machine));
            return Ok(());
        }
        if let Some(binding) = invocation.binding {
            machine.state = binding.store(&machine.state, result.clone())?;
        }
        crate::arrays::returning(&mut machine, result, destination)?;
        work.push((tail, machine));
    } else {
        plan.nodes[tail.0 as usize] = Node::RegionExit(usize::MAX);
    }
    Ok(())
}

pub(crate) fn analyze_work(
    plan: &mut Plan,
    root: NodeId,
    initial: Machine,
    profile: &mut Option<crate::analysis_profile::Profile>,
    forks: &mut Branches,
    region: Option<&mut Region<'_>>,
) -> R<()> {
    run_queue(plan, root, initial, profile, forks, region, None)
}

fn run_queue(
    plan: &mut Plan, root: NodeId, initial: Machine,
    profile: &mut Option<crate::analysis_profile::Profile>, forks: &mut Branches,
    region: Option<&mut Region<'_>>, frontier: Option<&mut crate::source_while::Frontier<'_>>,
) -> R<()> {
    let mut promotions = crate::arrays::objects::tree::Promotions::default();
    let mut stores = scheduler::stores::Stores::default();
    let result = drain_queue(plan, root, initial, profile, forks, region, frontier, &mut promotions, &mut stores);
    promotions.finish(stores.finish(result))
}

fn drain_queue(
    plan: &mut Plan, root: NodeId, initial: Machine,
    profile: &mut Option<crate::analysis_profile::Profile>, forks: &mut Branches,
    mut region: Option<&mut Region<'_>>, mut frontier: Option<&mut crate::source_while::Frontier<'_>>,
    promotions: &mut crate::arrays::objects::tree::Promotions,
    stores: &mut scheduler::stores::Stores,
) -> R<()> {
    let first_expression = initial.expressions.borrow().nodes.len();
    let limits = analysis_limits::QueueLimits::for_machine(&initial);
    let budget = limits.total;
    let native = initial.native_frame.is_some() && initial.array_callback_depth == 1;
    let native_queue = native && region.is_none() && plan.root == Some(root);
    let mut native_entry = native_queue;
    let learning = initial.native_frame.as_ref().filter(|_| native_entry)
        .and_then(|frame| frame.environment_learning.clone());
    let meter = initial.request_work.clone().filter(|_| native || initial.at_entry());
    let entry_queue = region.is_none() && initial.at_entry()
        && plan.root == Some(root);
    let general_known_branch = std::env::var_os("CHIBURU_GENERAL_KNOWN_BRANCH").as_deref() != Some("0".as_ref());
    let forward_jumps = std::env::var_os("CHIBURU_CONTINUE_FORWARD_JUMPS").as_deref() != Some("0".as_ref());
    let combine_array_reads = std::env::var_os("CHIBURU_COMBINE_ARRAY_READS").as_deref() != Some("0".as_ref());
    let continue_yield_blocks = std::env::var_os("CHIBURU_CONTINUE_YIELD_BLOCKS").as_deref() != Some("0".as_ref());
    let continue_instance_writes = std::env::var_os("CHIBURU_CONTINUE_IVAR_WRITES").as_deref() != Some("0".as_ref());
    let continue_integer_ops = std::env::var_os("CHIBURU_CONTINUE_INTEGER_OPS").as_deref() != Some("0".as_ref());
    let continue_closure_literals = std::env::var_os("CHIBURU_CONTINUE_CLOSURE_LITERALS").as_deref() != Some("0".as_ref());
    let continue_rescue_matches = std::env::var_os("CHIBURU_CONTINUE_RESCUE_MATCHES").as_deref() != Some("0".as_ref());
    let followups = crate::source_followups::Followups::configured();
    let leaf_results = crate::source_leaf::Enabled::configured();
    let source_pairs = crate::source_pairs::Pairs::configured();
    let chained = std::env::var("CHIBURU_CHAINED_SOURCE_FOLLOWUPS").unwrap_or_else(|_| "all".to_owned());
    let chain_enabled = |name| chained == "all" || chained.split(',').any(|candidate| candidate == name);
    let collection_literals = crate::block_reuse::AdjacentLiterals {
        arrays: std::env::var_os("CHIBURU_CONTINUE_ARRAY_LITERALS").as_deref() != Some("0".as_ref()),
        hashes: std::env::var_os("CHIBURU_CONTINUE_HASH_LITERALS").as_deref() != Some("0".as_ref()),
    };
    let writes = crate::block_reuse::AdjacentWrites {
        copies: std::env::var_os("CHIBURU_COMBINE_REGISTER_MOVES").as_deref() != Some("0".as_ref()),
        literals: std::env::var_os("CHIBURU_COMBINE_REGISTER_LITERALS").as_deref() != Some("0".as_ref()),
        constants: std::env::var_os("CHIBURU_COMBINE_REGISTER_CONSTANTS").as_deref() != Some("0".as_ref()),
        references: std::env::var_os("CHIBURU_COMBINE_REGISTER_REFERENCES").as_deref() != Some("0".as_ref()),
        copies_before_constants: chain_enabled("move-before-constant"),
    };
    let chained_writes = crate::block_reuse::AdjacentWrites {
        copies: writes.copies && chain_enabled("moves"),
        literals: writes.literals && chain_enabled("literals"),
        constants: false,
        references: writes.references && chain_enabled("references"),
        copies_before_constants: writes.copies_before_constants,
    };
    let continue_source_returns = std::env::var_os("CHIBURU_CONTINUE_SOURCE_RETURNS").as_deref() != Some("0".as_ref());
    let mut domains = initial.native_frame.as_ref().filter(|frame| frame.environment)
        .map(|frame| crate::request_environment::DemandBatch::new(frame.function));
    forks.enter(root);
    let boundary = region.as_ref().map_or_else(|| initial.source_loop.as_ref()
        .filter(|stop| initial.stack.last().is_some_and(|frame| frame.frame == stop.frame))
        .map_or(0, |stop| stop.boundary), |region| region.boundary);
    let unwind =
        |machine: &mut Machine, completion| machine.unwind_to(completion, boundary);
    let combined_visits = |count: usize| {
        if let Some(meter) = &meter {
            let mut meter = meter.borrow_mut();
            for _ in 0..count { meter.record_combined_visit(); }
        }
    };
    let finish_followups = |machine: &mut Machine, (rid, previous): (u64, usize), depth, stop, after_transfer,
                            profile: &mut Option<crate::analysis_profile::Profile>| -> R<(usize, Option<Completion>)> {
        let mut count = 0;
        // Keep long stretches of straight-line code subject to queue limits.
        while count < 8 {
            let site = (rid, previous + count);
            let next = followups.next(machine, site, depth, stop, after_transfer)?;
            let next = if next.is_none() && count != 0 && continue_integer_ops
                && crate::block_reuse::finish_integer_op(machine, site, depth, stop)?
            {
                Some(("continued_integer_op", None))
            } else {
                next
            };
            let Some((name, completion)) = next else { break };
            combined_visits(1);
            if let Some(profile) = profile { profile.join((rid, site.1 + 1), name, 0); }
            count += 1;
            if completion.is_some() { return Ok((count, completion)); }
        }
        Ok((count, None))
    };
    let bind_yield_block = |machine: &mut Machine, site, depth, stop,
                            profile: &mut Option<crate::analysis_profile::Profile>| -> R<bool> {
        if !continue_yield_blocks || !crate::block_reuse::finish_yield_block(machine, site, depth, stop)? {
            return Ok(false);
        }
        combined_visits(1);
        if let Some(profile) = profile { profile.join((site.0, site.1 + 1), "continued_yield_block", 0); }
        Ok(true)
    };
    let finish_instance_writes = |machine: &mut Machine, site, depth, stop,
                                  profile: &mut Option<crate::analysis_profile::Profile>| -> R<usize> {
        if !continue_instance_writes { return Ok(0); }
        let count = crate::block_reuse::finish_instance_writes(machine, site, depth, stop)?;
        if count != 0 {
            combined_visits(count);
            if let Some(profile) = profile { profile.join((site.0, site.1 + 1), "continued_instance_writes", 0); }
        }
        Ok(count)
    };
    let finish_collection_literals = |machine: &mut Machine, site, depth, stop,
                                      profile: &mut Option<crate::analysis_profile::Profile>| -> R<usize> {
        let (arrays, hashes) = crate::block_reuse::finish_collection_literals(machine, site, depth, stop, collection_literals)?;
        let count = arrays + hashes;
        if count != 0 {
            combined_visits(count);
            if let Some(profile) = profile {
                if arrays != 0 { profile.join((site.0, site.1 + 1), "continued_array_literals", 0); }
                if hashes != 0 { profile.join((site.0, site.1 + 1), "continued_hash_literals", 0); }
            }
        }
        Ok(count)
    };
    let finish_integer_op = |machine: &mut Machine, site, depth, stop,
                             profile: &mut Option<crate::analysis_profile::Profile>| -> R<bool> {
        if !continue_integer_ops || !crate::block_reuse::finish_integer_op(machine, site, depth, stop)? {
            return Ok(false);
        }
        combined_visits(1);
        if let Some(profile) = profile { profile.join((site.0, site.1 + 1), "continued_integer_op", 0); }
        Ok(true)
    };
    let finish_closure_literal = |machine: &mut Machine, site, depth, stop,
                                  profile: &mut Option<crate::analysis_profile::Profile>| -> R<bool> {
        if !continue_closure_literals || !crate::block_reuse::finish_closure_literal(machine, site, depth, stop)? {
            return Ok(false);
        }
        combined_visits(1);
        if let Some(profile) = profile { profile.join((site.0, site.1 + 1), "continued_closure_literal", 0); }
        Ok(true)
    };
    let finish_chained = |machine: &mut Machine, (rid, previous): (u64, usize), depth, stop,
                          profile: &mut Option<crate::analysis_profile::Profile>| -> R<usize> {
        let (moves, literals, _, references) =
            crate::block_reuse::finish_writes(machine, (rid, previous), depth, stop, chained_writes)?;
        let count = moves + literals + references;
        combined_visits(count);
        if let Some(profile) = profile {
            for (applied, name) in [(moves, "chained_moves"), (literals, "chained_literals"),
                (references, "chained_references")]
            {
                if applied != 0 { profile.join((rid, previous + 1), name, 0); }
            }
        }
        Ok(count)
    };
    let after_chained_writes = |machine: &mut Machine, (rid, previous): (u64, usize), depth, stop,
                                after_transfer, profile: &mut Option<crate::analysis_profile::Profile>|
        -> R<(usize, bool, Option<Completion>)> {
        let mut total = 0;
        let mut continued = false;
        // A finished send can expose another register setup. Bound the
        // number of alternations before the queue checks the next site.
        for _ in 0..2 {
            let writes = finish_chained(machine, (rid, previous + total), depth, stop, profile)?;
            if writes == 0 { break; }
            total += writes;
            let (count, completion) = finish_followups(
                machine, (rid, previous + total), depth, stop, after_transfer, profile,
            )?;
            total += count;
            continued |= count != 0;
            if completion.is_some() { return Ok((total, continued, completion)); }
            if count == 0 { break; }
        }
        Ok((total, continued, None))
    };
    // Return true when the queue must reconsider the destination before any tail operation.
    let finish_branch = |machine: &mut Machine, site, depth, stop,
                         profile: &mut Option<crate::analysis_profile::Profile>| -> R<Option<bool>> {
        let Some(continuation) = crate::branch_reuse::finish(
            machine, site, depth, stop, general_known_branch, forward_jumps,
        )? else { return Ok(None) };
        combined_visits(1);
        use crate::branch_reuse::Continuation::*;
        let decision = match continuation {
            Direct => None,
            General => Some("general_known_branch"),
            Handler => Some("continued_handler_branch"),
            ForwardJump => Some("continued_forward_jump"),
        };
        if let (Some(profile), Some(decision)) = (profile, decision) {
            profile.join(site, decision, 0);
        }
        Ok(Some(continuation != Direct))
    };
    let finish_adjacent = |machine: &mut Machine, site: (u64, usize), mut previous: usize,
                           depth, stop, profile: &mut Option<crate::analysis_profile::Profile>|
        -> R<(Option<Completion>, bool)> {
        let pair = machine.stack.last().filter(|frame| frame.record.id == site.0 && frame.pc == previous + 1)
            .and_then(|frame| source_pairs.at(frame, previous));
        if let (Some(pair), Some(profile)) = (pair, profile.as_mut()) { profile.source_pair(pair, "dynamically_adjacent"); }
        let mut combined = false;
        let (copied, loaded, constants, references) = crate::block_reuse::finish_writes(
            machine, (site.0, previous), depth, stop, writes,
        )?;
        let count = copied + loaded + constants + references;
        if count != 0 {
            combined_visits(count);
            if let Some(profile) = profile {
                if copied != 0 { profile.join(site, "continued_register_moves", 0); }
                if loaded != 0 { profile.join(site, "continued_register_literals", 0); }
                if constants != 0 { profile.join(site, "continued_register_constants", 0); }
                if references != 0 { profile.join(site, "continued_register_references", 0); }
            }
            previous += count;
            combined = true;
        }
        let literals = finish_collection_literals(machine, (site.0, previous), depth, stop, profile)?;
        previous += literals;
        combined |= literals != 0;
        let stores = finish_instance_writes(machine, (site.0, previous), depth, stop, profile)?;
        previous += stores;
        combined |= stores != 0;
        if finish_integer_op(machine, (site.0, previous), depth, stop, profile)? {
            previous += 1;
            combined = true;
        }
        if finish_closure_literal(machine, (site.0, previous), depth, stop, profile)? {
            previous += 1;
            combined = true;
        }
        let (count, completion) = finish_followups(machine, (site.0, previous), depth, stop, false, profile)?;
        if completion.is_some() { return Ok((completion, true)); }
        previous += count;
        combined |= count != 0;
        if combined {
            let (count, _, completion) = after_chained_writes(
                machine, (site.0, previous), depth, stop, false, profile,
            )?;
            if completion.is_some() { return Ok((completion, true)); }
            previous += count;
        }
        if bind_yield_block(machine, (site.0, previous), depth, stop, profile)? {
            return Ok((None, true));
        }
        if let Some(pair) = pair.filter(|_| !combined) {
            if crate::source_pairs::reader(machine, (site.0, previous), depth, stop)? {
                combined_visits(1);
                if let Some(profile) = profile { profile.source_pair(pair, "continued_reader"); }
                previous += 1;
                combined = true;
            }
        }
        if let Some(resume_queue) = finish_branch(machine, (site.0, previous), depth, stop, profile)? {
            if resume_queue { return Ok((None, true)); }
            previous = machine.stack.last().unwrap().pc - 1;
            combined = true;
        }
        let completion = machine.finish_tail_return(site.0, previous, depth, stop)?;
        if completion.is_some() || combined { return Ok((completion, combined)); }
        if let Some(pair) = pair {
            if pair == "send-jmpnot" && crate::source_pairs::known_branch(machine, (site.0, previous), depth, stop)? {
                combined_visits(1);
                if let Some(profile) = profile { profile.source_pair(pair, "continued_branch"); }
                return Ok((None, true));
            }
            if matches!(pair, "send-return" | "ssend-return") {
                if let Some(completion) = crate::source_pairs::protected_return(machine, (site.0, previous), depth, stop)? {
                    if let Some(profile) = profile { profile.source_pair(pair, "continued_protected_return"); }
                    return Ok((Some(completion), true));
                }
            }
        }
        Ok((None, false))
    };
    let continues_after_return = |op: &crate::opcode::Opcode| {
        use crate::opcode::Opcode::*;
        writes.starts_at(op) || continue_yield_blocks && *op == BlockPush
            || collection_literals.permits(op)
            || continue_integer_ops && matches!(op, Less | LessEqual | Greater | GreaterEqual
                | AddImmediate | SubtractImmediate | AddImmediateLocal | SubtractImmediateLocal)
            || continue_closure_literals && matches!(op, Block | Lambda)
            || followups.may_continue(op)
    };
    let unwind_returns = |plan: &mut Plan, slot: &mut NodeId, machine: &mut Machine,
                          mut completion,
                          cuts: &[crate::effect_join::Boundary],
                          source_entry: bool,
                          profile: &mut Option<crate::analysis_profile::Profile>| -> R<Option<Completion>> {
        loop {
            let caller = source_entry
                .then(|| return_resume(machine, &completion, continue_source_returns, continues_after_return, source_pairs))
                .flatten();
            let mut emit = |action: crate::runtime_hashes::Action| {
                let next = plan.push(Node::Response);
                plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next };
                *slot = next;
            };
            if let Some(result) = machine.unwind_with_effect(completion, boundary, Some(&mut emit))? {
                return Ok(Some(result));
            }
            let Some(caller) = caller else { return Ok(None); };
            let cut = cuts.iter().filter_map(|join| join.stop(machine)).min();
            let (record, pc) = caller.site;
            let next = if caller.tail {
                if let Some(pair) = caller.constructor {
                    let Some(frame) = crate::branch_reuse::adjacent_in_protection(machine, caller.site, caller.depth, cut)
                        .filter(|frame| Rc::ptr_eq(&frame.identity, &caller.identity)) else { return Ok(None); };
                    debug_assert_eq!(frame.pc, pc + 1);
                    let completion = machine.finish_tail_return(record, pc, caller.depth, cut)?;
                    let completion = match completion {
                        Some(completion) => Some(completion),
                        None => crate::source_pairs::protected_return(machine, caller.site, caller.depth, cut)?,
                    };
                    if completion.is_some() {
                        if let Some(profile) = profile { profile.source_pair(pair, "continued_constructor_return"); }
                    }
                    completion
                } else {
                    machine.finish_tail_return(record, pc, caller.depth, cut)?
                }
            } else {
                let Some(frame) = crate::branch_reuse::adjacent_in_protection(machine, caller.site, caller.depth, cut)
                    .filter(|frame| Rc::ptr_eq(&frame.identity, &caller.identity)
                        && (frame.exception_contexts.is_empty() && frame.handled.is_empty()
                            || frame.record.instructions.get(frame.pc).is_some_and(|row| followups.may_continue(&row.op))))
                else { return Ok(None); };
                debug_assert_eq!(frame.pc, pc + 1);
                let (next, combined) = finish_adjacent(machine, caller.site, pc, caller.depth, cut, profile)?;
                if combined || next.is_some() {
                    if let Some(profile) = profile { profile.join(caller.site, "continued_source_return", 0); }
                }
                next
            };
            let Some(next) = next else { return Ok(None); };
            combined_visits(1);
            completion = next;
        }
    };
    let trial = entry_queue.then(|| std::env::var("CHIBURU_TRIAL_CALL_CUT").ok()).flatten()
        .and_then(|s| {
            let mut parts = s.split(':');
            let site: (u64, usize) = (parts.next()?.parse().ok()?, parts.next()?.parse().ok()?);
            let target: usize = parts.next()?.parse().ok()?;
            parts.next().is_none().then_some((site, target))
        });
    let shapes = entry_queue.then(|| profile.as_ref()?.shapes.clone()).flatten();
    let _shape_scope = shapes.as_ref().map(crate::observed_shapes::Method::scope);
    // An unresolved input can surface either at the recursive call or
    // when an iterator containing it returns. During store discovery,
    // discard just this path and let its siblings propose a representation.
    // No result from this queue can be used until every path is verified.
    let discovering = initial.source_loop.as_ref().is_some_and(|s| s.store_discovery.is_some());
    // Only the queue owned by this source loop may sample a selector.
    // Nested calls and regions can publish summaries independently.
    let retry = initial.source_loop.as_ref().filter(|stop|
        region.is_none() && plan.root == Some(root)
            && initial.stack.last().is_some_and(|frame| frame.frame == stop.frame))
        .and_then(|s| s.store_discovery.as_ref()?.take());
    let mut deferred = None;
    let mut entering_loop = initial.source_loop.is_some();
    let base = if entry_queue && root.0 != 0 { 1 } else { initial.stack.len() };
    let mut schedule = scheduler::Scheduler::new(base, entry_queue, native_queue);
    schedule.configure()?;
    schedule.collect(&initial);
    let mut work = vec![(root, initial)];
    let placeholder = || Node::Response;
    // Only a committed successor can supply inputs to another proof.
    // Keep pending control joins and the effect's exceptional edges intact.
    let resume_effect = |m: &mut Machine, plan: &mut Plan, cuts: &[crate::effect_join::Boundary]| {
        // The continuation can start on the header itself. Give the loop
        // its input before a memoized MOVE sequence consumes the guard.
        let header = m.stack.last().and_then(|frame| {
            let headers = &frame.flow.loop_headers;
            headers.get(headers.partition_point(|&pc| pc < frame.pc)).copied()
        });
        let stop = cuts.iter().filter_map(|b| b.stop(m)).chain(header).min();
        crate::memo_summaries::after_effect(m, stop, &mut plan.instruction_visits);
    };
    loop {
        let Some((mut slot, mut m, pending)) = schedule.next(&mut work, plan, profile)? else {
            if let Some(waiting) = frontier.take() {
                waiting.release(plan, &mut work)?;
                if !work.is_empty() { continue; }
            }
            break;
        };
        if let Some(test) = pending {
            schedule.expand((slot, m), test, root, plan, &mut work, forks, profile)?;
            continue;
        }
        let mut measured = if entry_queue {
            profile.as_mut().and_then(|p| p.census.as_mut())
                .and_then(|c| c.begin(slot)).map(|row| (row, plan.instruction_visits))
        } else {
            None
        };
        loop {
            if let Some(entry) = m.edit_entry.take() {
                crate::machine::edits::record(slot, entry, entry_queue);
            }
            if let Some((row, _)) = &mut measured {
                row.step(&m);
            }
            if let Some(frame) = m.stack.last_mut() {
                crate::control_context::normalize(frame);
            }
            if let Some(handler) = m.handler_arrival.take() {
                if region.is_none() && (m.at_entry() || m.capture_iterator_backtrace) {
                    plan.handler_arrivals += 1;
                    if let Some((queue, producer)) = schedule.handler(&m, handler) {
                        if let (Some(profile), Some(frame)) = (profile.as_mut(), m.stack.last()) {
                            profile.join((frame.record.id, frame.pc), "suspended_handler", 0);
                        }
                        queue.suspend(slot, handler, producer, m);
                        break;
                    }
                }
            }
            if let Some(join) = schedule.arrival(&m) {
                let policy = m.block_versions;
                join.suspend(slot, m);
                join.compact(policy, plan, profile);
                break;
            }
            // A suspended input is not the state consumed by the continuation.
            if entry_queue {
                crate::machine::edits::position(slot, &m);
                if let Some(next) = crate::machine::edits::continuation(&m, plan, slot) {
                    plan.nodes[slot.0 as usize] = Node::Jump(next);
                    break;
                }
            }
            if let Some(waiting) = frontier.as_mut().filter(|split| split.waits(&m)) {
                waiting.suspend(slot, m);
                break;
            }
            if let Some(result) = m.source_loop.as_ref().and_then(|stop| stop.result(&m, std::mem::take(&mut entering_loop))).transpose()? {
                finish(plan, slot, m, Completion::Return(result), &mut region)?;
                break;
            }
            // A nested call still owns its entire loop activation. Its
            // continuations return to the enclosing proof just like an
            // iterator's. Keep the region's own return boundary intact.
            if region.as_ref().is_none_or(|r| m.stack.len() > r.boundary + 1) {
                let mut cost = 0;
                let step = crate::source_while::outline(&mut m, budget.saturating_sub(plan.instruction_visits), &mut cost);
                plan.instruction_visits += cost;
                plan.outlined_visits += cost;
                if let Err(failure) = &step { scheduler::remember_demand(&m, failure); }
                if let Some(step) = step? {
                    schedule_array_each(plan, &mut work, slot, root, m, step, forks, &mut region, &unwind)?;
                    break;
                }
            } else if crate::source_while::cursor_header(&m) {
                // Decline this speculative join before unrolling the scanner.
                // The ordinary call can schedule its backedges together.
                return Err("cursor loop needs its own return boundary".into());
            }
            let prefix = m.native_frame.as_ref()
                .and_then(|native| native.assignment.as_ref().map(|(prefix, _)| *prefix))
                .filter(|_| m.stack.len() == 1);
            if let Some(prefix) = prefix {
                let frame = m.stack.last().ok_or("missing native assignment computation")?;
                if frame.pc == prefix.end {
                    let value = m.resolve(&frame.registers[prefix.value]);
                    finish(plan, slot, m, Completion::Return(value), &mut region)?;
                    break;
                }
            }
            if crate::load_hints::pending() { return Err("capture interrupted".into()); }
            let visits = plan.instruction_visits + if m.at_entry() {
                m.recursive_methods.borrow().visits
            } else { 0 };
            if let Some(profile) = profile {
                profile.progress(&m, plan.instruction_visits, forks.total, plan.nodes.len());
            }
            if let Some(meter) = &meter {
                meter.borrow_mut().observe(
                    &m, plan.instruction_visits, native, plan.nodes.len(), forks.total,
                    entry_queue.then_some(&|| schedule.pending()),
                )?;
            }
            // A new binding makes the current body provisional. Collect nearby
            // demands, but never spend the rest of the proof budget exploring
            // paths that will be discarded even on success.
            if forks.total >= 128 && learning.as_ref().is_some_and(|batch| !batch.borrow().keys.is_empty()) {
                return Err("request input discovery needs another pass".into());
            }
            if budget > limits.direct && plan.instruction_visits - plan.outlined_visits >= limits.direct {
                // The next proof will have to recheck the entire callback.
                // Stop collecting before optional work exhausts its direct budget.
                if stores.pending() { return Ok(()); }
                return Err(Failure::Budget(format!(
                    "static body budget after {} direct visits (limit {}, {} total); at {}",
                    plan.instruction_visits - plan.outlined_visits, limits.direct, plan.instruction_visits, analysis_limits::stack(&m)
                )));
            }
            if visits >= budget {
                return Err(Failure::Budget(format!(
                    "static analysis total-work budget after {} instruction visits (limit {budget}, {} graph nodes, {} branch forks); at {}",
                    visits, plan.nodes.len(), forks.total, analysis_limits::stack(&m)
                )));
            }
            let frame = m.stack.last().ok_or("missing activation")?;
            let transfer_rid = frame.record.id;
            // Give the loop analysis its entry state before a straight-line
            // transfer can read the guard and specialize the first iteration.
            let loop_entry = frame.flow.next_loop_header(frame.pc);
            let region_stop = m.source_loop.as_ref().and_then(|stop| stop.next(m.stack.last()?)).into_iter()
                .chain(loop_entry)
                .chain(prefix.map(|prefix| prefix.end))
                .chain(m.iterator_return.and_then(|(frame, stop, _)| {
                    (m.stack.last()?.frame == Value::Local(frame)).then_some(stop)
                })).min();
            let mut pipeline_stop = region_stop;
            let mut transfer_stop = region_stop;
            for join in schedule.boundaries() {
                if let Some(pc) = join.stop(&m) {
                    transfer_stop = Some(transfer_stop.map_or(pc, |end| end.min(pc)));
                    if !join.retry() {
                        pipeline_stop = Some(pipeline_stop.map_or(pc, |end| end.min(pc)));
                    }
                }
            }
            // A cached call prefix may already have executed ENTER.
            // Otherwise leave arity checks and binding to the machine.
            let entry = native_entry && m.stack.last().is_some_and(|frame|
                frame.record.instructions[frame.pc].op != crate::opcode::Opcode::Enter);
            if entry { native_entry = false; }
            if crate::memo_summaries::at_linear(&mut m, transfer_stop, entry, &mut plan.instruction_visits).is_some() {
                continue;
            }
            let array_reads = if combine_array_reads {
                crate::block_reuse::project_array_reads(&mut m, transfer_stop)?
            } else { 0 };
            let mut actions = Vec::new();
            let mut alternate = None;
            let transferred = if array_reads != 0 {
                combined_visits(array_reads - 1);
                if let Some(profile) = profile {
                    let start = m.stack.last().unwrap().pc - array_reads;
                    profile.join((transfer_rid, start), "projected_local_array_reads", 0);
                }
                1
            } else if (leaf_results.effects && region.is_none()
                && crate::block_reuse::pipeline::apply(
                    &mut m, pipeline_stop, &mut actions, &mut plan.instruction_visits, &mut alternate,
                )?)
                || crate::call_operands::run(&mut m, transfer_stop)?
                || crate::block_reuse::effects::interval::apply(
                    &mut m, transfer_stop, leaf_results.effects && region.is_none(), &mut actions,
                )?
                || crate::block_reuse::project(&mut m, transfer_stop)?
            {
                1
            } else {
                // An unsuccessful probe can consume the remaining budget.
                let count = crate::block_reuse::analyze(
                    &mut m, budget.saturating_sub(plan.instruction_visits).min(limits.direct.saturating_sub(plan.instruction_visits - plan.outlined_visits)).min(32) as usize, transfer_stop,
                ).map_err(|error| match error {
                    Failure::Refusal(message) => crate::analysis_refusal::at(&m, message),
                    other => other,
                })?;
                if count != 0 {
                    plan.source_transfer_instructions += count as u64;
                    plan.source_transfer_batches += 1;
                }
                count
            };
            if transferred != 0 {
                plan.instruction_visits += transferred as u64;
                let depth = m.stack.len();
                if let Some(profile) = profile {
                    for _ in 0..transferred { profile.visit(transfer_rid, depth); }
                }
                if let Some((test, other)) = alternate {
                    forks.expand(root, &m, 1)?;
                    let tail = append_actions(plan, slot, actions);
                    let yes = plan.push(placeholder());
                    let no = plan.push(placeholder());
                    plan.nodes[tail.0 as usize] = Node::Branch { test, yes, no };
                    work.push((no, other));
                    work.push((yes, m));
                    break;
                }
                if !actions.is_empty() {
                    let tail = append_actions(plan, slot, actions);
                    resume_effect(&mut m, plan, schedule.boundaries());
                    work.push((tail, m));
                    break;
                }
                // The transfer stays inside this activation. Give the queue
                // control again if a forward jump reached or passed a cut.
                let end = m.stack.last().unwrap().pc;
                if end > 0 && transfer_stop.is_none_or(|stop| stop > end) {
                    let transfer_end = end;
                    let end = end + finish_collection_literals(&mut m, (transfer_rid, end - 1), depth, transfer_stop, profile)?;
                    let end = end + finish_instance_writes(&mut m, (transfer_rid, end - 1), depth, transfer_stop, profile)?;
                    let end = end + usize::from(finish_integer_op(&mut m, (transfer_rid, end - 1), depth, transfer_stop, profile)?);
                    let end = end + usize::from(finish_closure_literal(&mut m, (transfer_rid, end - 1), depth, transfer_stop, profile)?);
                    let (count, mut completion) = finish_followups(&mut m, (transfer_rid, end - 1), depth, transfer_stop, true, profile)?;
                    let mut end = end + count;
                    let mut continued = count != 0;
                    if completion.is_none() && end > transfer_end {
                        let (rest, followed_writes, result) = after_chained_writes(
                            &mut m, (transfer_rid, end - 1), depth, transfer_stop, true, profile,
                        )?;
                        end += rest;
                        continued |= followed_writes;
                        completion = result;
                    }
                    if let Some(completion) = completion {
                        if let Some(result) = unwind_returns(plan, &mut slot, &mut m, completion, schedule.boundaries(),
                            region.is_none(), profile)? {
                            finish(plan, slot, m, result, &mut region)?;
                            break;
                        }
                        continue;
                    }
                    if bind_yield_block(&mut m, (transfer_rid, end - 1), depth, transfer_stop, profile)? {
                        continue;
                    }
                    if continued {
                        match finish_branch(&mut m, (transfer_rid, end - 1), depth, transfer_stop, profile)? {
                            Some(true) => continue,
                            Some(false) => end = m.stack.last().unwrap().pc,
                            None => {},
                        }
                    }
                    if let Some(completion) = m.finish_tail_return(transfer_rid, end - 1, depth, transfer_stop)? {
                        if let Some(result) = unwind_returns(plan, &mut slot, &mut m, completion, schedule.boundaries(),
                            region.is_none(), profile)? {
                            finish(plan, slot, m, result, &mut region)?;
                            break;
                        }
                    }
                }
                continue;
            }
            let a = m.stack.last().ok_or("missing activation")?;
            let ins = a
                .record
                .instructions
                .get(a.pc)
                .ok_or("missing instruction")?;
            let site = (a.record.id, a.pc);
            if let Some(profile) = profile {
                profile.interpret(site, m.stack.len());
            }
            if crate::flow::conditional(&ins.op) {
                use crate::opcode::Opcode::*;
                let (value, known) = branch_value(&m, a, ins)?;
                if known.is_some() {
                    crate::observed_shapes::guard(&m, site, known);
                }
                if known.is_none() {
                    let op = ins.op.clone();
                    let (test, yes_pc, no_pc) = branch_edges(&m, a, &op, &value)?;
                    plan.instruction_visits += 1;
                    let truth = crate::branch_facts::known(&m, &test);
                    crate::observed_shapes::guard(&m, site, truth);
                    if let Some(truth) = truth {
                        plan.implied_branches += 1;
                        refine(&mut m, &value, &test, op == JumpNil, truth);
                        m.stack.last_mut().unwrap().pc = if truth { yes_pc } else { no_pc };
                        continue;
                    }
                    if let Some(result) = schedule.common_exit(&m, transfer_stop, yes_pc, no_pc) {
                        if let Some(p) = profile { p.scheduling.common_exits += 1; }
                        plan.merged_returns += 1;
                        if let Some(completion) = unwind(&mut m, Completion::Return(result))? {
                            finish(plan, slot, m, completion, &mut region)?;
                            break;
                        }
                        continue;
                    }
                    if region.is_none() {
                        if let Some(replacement) = crate::block_reuse::conditional_array::join(&mut m, &test, transfer_stop) {
                            use crate::runtime_hashes::Action;
                            if let Some(profile) = profile {
                                profile.join(site, "conditional_array_replacement", 0);
                            }
                            m.flush()?;
                            let join = if replacement.allocations.is_empty() {
                                slot
                            } else {
                                let next = plan.push(placeholder());
                                plan.nodes[slot.0 as usize] = Node::IteratorHash {
                                    action: (Action::FreshCollection { allocations: replacement.allocations }).into(), next,
                                };
                                next
                            };
                            let next = plan.push(placeholder());
                            plan.nodes[join.0 as usize] = Node::IteratorHash {
                                action: (Action::HandlerValues { event: replacement.event, values: vec![replacement.selected] }).into(), next,
                            };
                            work.push((next, m));
                            break;
                        }
                    }
                    if let Some(guard) = crate::guarded_call::splat(&mut m, &test, transfer_stop) {
                        if let Some(profile) = profile {
                            profile.join(site, "shared_splat_guard", 0);
                        }
                        let enter_taken = |machine: &mut Machine| {
                            refine(machine, &value, &test, false, true);
                            machine.state.assume(guard.predicate.clone(), true);
                            machine.stack.last_mut().unwrap().pc = guard.taken;
                        };
                        let known = crate::branch_facts::known(&m, &guard.test);
                        if known != Some(false) && region.is_none()
                            && crate::guarded_call::uncaught_raise(&mut m, guard.taken)
                        {
                            if let Some(profile) = profile {
                                profile.join(site, "uncaught_guard_raise", 0);
                            }
                            let error = plan.rack_failure();
                            if known == Some(true) {
                                plan.nodes[slot.0 as usize] = Node::Jump(error);
                            } else {
                                let normal = plan.push(placeholder());
                                plan.nodes[slot.0 as usize] = Node::Branch { test: guard.test, yes: error, no: normal };
                                m.stack.last_mut().unwrap().pc = guard.fallthrough;
                                work.push((normal, m));
                            }
                            break;
                        }
                        if let Some(taken) = known {
                            if taken {
                                enter_taken(&mut m);
                            } else {
                                m.stack.last_mut().unwrap().pc = guard.fallthrough;
                            }
                            continue;
                        }
                        if let Some(profile) = profile {
                            profile.fork(site, "condition");
                        }
                        forks.expand(root, &m, 1)?;
                        let mut taken = m.clone();
                        enter_taken(&mut taken);
                        m.stack.last_mut().unwrap().pc = guard.fallthrough;
                        let yes = plan.push(placeholder());
                        let no = plan.push(placeholder());
                        plan.nodes[slot.0 as usize] = Node::Branch { test: guard.test, yes, no };
                        work.push((no, m));
                        work.push((yes, taken));
                        break;
                    }
                    let (call_discarded, call_visits) = crate::empty_iteration::join_dead_call(&mut m, transfer_stop)?;
                    plan.instruction_visits += call_visits;
                    plan.join_probe_visits += call_visits;
                    if call_discarded {
                        plan.merged_forward_regions += 1;
                        plan.continuation_boundary_diagnostics.record(
                            site, Status::Joined, "joined_dead_iteration", &[m.stack.last().unwrap().pc],
                        );
                        if let Some(profile) = profile {
                            profile.join(site, "joined_dead_iteration", call_visits);
                        }
                        continue;
                    }
                    if crate::memo_summaries::at_fork(&mut m, transfer_stop, &mut plan.instruction_visits).is_some() {
                        plan.merged_forward_regions += 1;
                        if let Some(profile) = profile { profile.join(site, "residual_continuation", 0); }
                        continue;
                    }
                    let (joined, visits) =
                        crate::local_join::probe(&m, &test, &value, op == JumpNil, yes_pc, no_pc)?;
                    plan.instruction_visits += visits;
                    plan.join_probe_visits += visits;
                    let (status, outcome) = match &joined {
                        Some((_, Some(_))) => (Status::Joined, "merged_return"),
                        Some((_, None)) => (Status::Joined, "merged_region"),
                        None if visits == 0 => (Status::KeepSeparate, "no_forward_region"),
                        None => (Status::KeepSeparate, "incompatible_region"),
                    };
                    if m.at_entry() {
                        plan.continuation_boundary_diagnostics.record(site, status, outcome, &[yes_pc, no_pc]);
                    }
                    if let Some(profile) = profile {
                        profile.join(site, outcome, visits);
                    }
                    if let Some((joined, result)) = joined {
                        plan.merged_branches += 1;
                        m = joined;
                        if let Some(value) = result {
                            plan.merged_returns += 1;
                            if let Some(completion) = unwind(&mut m, Completion::Return(value))? {
                                finish(plan, slot, m, completion, &mut region)?;
                                break;
                            }
                        }
                        continue;
                    }
                    if visits == 0 {
                        let (joined, work) = crate::local_join::probe_nested(
                            &m, &test, &value, op == JumpNil, yes_pc, no_pc, transfer_stop,
                        )?;
                        plan.instruction_visits += work;
                        plan.join_probe_visits += work;
                        if let Some(joined) = joined {
                            plan.merged_forward_regions += 1;
                            m = joined;
                            continue;
                        }
                    }
                    let hits_before = m.pure_summaries.borrow().hits;
                    let (returned, visits) =
                        crate::return_join::probe(&m, &value, &test, op == JumpNil, yes_pc, no_pc);
                    plan.instruction_visits += visits;
                    plan.join_probe_visits += visits;
                    let (status, outcome) = if returned.is_some() {
                        (Status::Joined, "joined_source_return")
                    } else {
                        (Status::KeepSeparate, "incompatible_source_return")
                    };
                    if visits > 0 && m.at_entry() {
                        plan.continuation_boundary_diagnostics.record(site, status, outcome, &[yes_pc, no_pc]);
                    }
                    if let Some(profile) = profile {
                        profile.source_summary_hits += m.pure_summaries.borrow().hits - hits_before;
                        if visits > 0 {
                            profile.join(site, outcome, visits);
                        }
                    }
                    if let Some(value) = returned {
                        plan.joined_source_returns += 1;
                        if let Some(completion) = unwind(&mut m, Completion::Return(value))? {
                            finish(plan, slot, m, completion, &mut region)?;
                            break;
                        }
                        continue;
                    }
                    // During loop input discovery, reach the suspended
                    // call before rebuilding earlier alternatives. As for
                    // entry sampling, discard success and ordinary refusal.
                    if let Some(yes) = retry.as_ref().and_then(|hint|
                        scheduler::retry_edge(&m, yes_pc, no_pc, hint))
                    {
                        forks.deferred += 1;
                        refine(&mut m, &value, &test, op == JumpNil, yes);
                        m.stack.last_mut().unwrap().pc = if yes { yes_pc } else { no_pc };
                        continue;
                    }
                    // A changed admission contract already requires another full entry pass.
                    // Nested bodies and regions may publish proofs, so always analyze both edges there.
                    if entry_queue && m.native_admission.borrow().dirty
                        && !m.world.request_dispatch_changed && !m.world.request_constants_changed {
                        let choice = {
                            let admission = m.native_admission.borrow();
                            let full_forks = if admission.used_discovery_inlining { 0 } else { 2 };
                            forks.discovery_edge(site, full_forks, admission.revision)
                        };
                        if choice != DiscoveryEdge::Both {
                            let fallback = !m.value_producers || !m.environment_projections
                                || !m.native_admission.borrow().inlined_producer_sites.is_empty();
                            if m.native_admission.borrow_mut().defer_entry_branch(fallback) {
                                return Err(Failure::DiscoveryBranches(forks.deferred));
                            }
                            let DiscoveryEdge::Only(yes) = choice else { break; };
                            refine(&mut m, &value, &test, op == JumpNil, yes);
                            m.stack.last_mut().unwrap().pc = if yes { yes_pc } else { no_pc };
                            continue;
                        }
                    }
                    // Keep only the fact that this condition needed a
                    // runtime test, never its result on either edge.
                    if let Some(frame) = m.stack.last_mut() {
                        if !frame.flow.loop_headers.is_empty() || !frame.flow.unwind_headers.is_empty() {
                            frame.visits.observe_test(frame.pc);
                        }
                    }
                    let branch = scheduler::Test {
                        site, value, test, nil: op == JumpNil, yes: yes_pc, no: no_pc, region_stop,
                    };
                    if let Some((job, test)) = schedule.decision((slot, m), branch, plan, profile) {
                        schedule.expand(job, test, root, plan, &mut work, forks, profile)?;
                    }
                    break;
                }
            }
            if ins.op == crate::opcode::Opcode::RaiseIf {
                let reg = ins.args[0] as usize;
                let pending = m.resolve(&a.registers[reg]);
                if matches!(pending, Value::Pointer { .. }) {
                    let classes = m.types.get(&pending).ok_or("invalid pending exception")?;
                    if classes.is_empty()
                        || classes.iter().any(|c| {
                            c != "NilClass"
                                && !m
                                    .world
                                    .ancestors(c)
                                    .is_ok_and(|anc| anc.iter().any(|x| x == "Exception"))
                        })
                    {
                        return Err("invalid pending exception".into());
                    }
                    let classes: Vec<_> = classes.iter().cloned().collect();
                    let mut tail = slot;
                    for (i, class) in classes.iter().enumerate() {
                        let mut branch = m.clone();
                        branch.stack.last_mut().unwrap().registers[reg] = if class == "NilClass" {
                            Value::Nil
                        } else {
                            error_from_pointer(class, &pending)
                        };
                        if i + 1 == classes.len() {
                            work.push((tail, branch))
                        } else {
                            forks.expand(root, &m, 1)?;
                            let yes = plan.push(placeholder());
                            let no = plan.push(placeholder());
                            plan.nodes[tail.0 as usize] = Node::Branch {
                                test: Value::Record(
                                    "class_is".into(),
                                    Rc::new(vec![
                                        pending.clone(),
                                        Value::Class(class.as_str().into()),
                                    ]),
                                ),
                                yes,
                                no,
                            };
                            work.push((yes, branch));
                            tail = no;
                        }
                    }
                    break;
                }
            }
            plan.instruction_visits += 1;
            let nested_before = m.nested_analysis_visits;
            let getters_before = m.inlined_getters;
            let depth = m.stack.len();
            if let Some(trace) = &m.trace_log { trace.sample(&m); }
            let result = m.step();
            if let Err(failure) = &result { scheduler::remember_demand(&m, failure); }
            // Child queues can suspend the caller or refuse before producing
            // a Step. Include that work in the pass on every exit.
            let nested = m.nested_analysis_visits - nested_before;
            plan.instruction_visits += nested;
            let step = match result {
                Ok(Step::Call(call)) => {
                    match crate::recursive_methods::exception_argument_case(&m, &call)
                    {
                        Some(value) => Step::Refine { value, nil_test: false },
                        None => Step::Call(call),
                    }
                }
                Ok(s) => s,
                Err(Failure::Ruby(v)) => Step::Complete(Completion::Raise(v)),
                Err(Failure::Refine(value)) => Step::Refine { value, nil_test: false },
                Err(Failure::Control(v)) => Step::Complete(Completion::Control(v)),
                Err(Failure::NeedTreePromotion(array, schema)) => {
                    plan.outlined_visits += nested;
                    if !promotions.suspend(first_expression, array, schema)? { return Ok(()); }
                    break;
                }
                // Drain siblings at the innermost callback only. A request
                // escaping to a source loop must suspend its owner now,
                // before speculating through unrelated nested callbacks.
                Err(Failure::NeedSharedStringRetags) if nested == 0 && m.iterator_local_start.is_some()
                    && !m.expressions.borrow().shared_string_retags =>
                {
                    stores.retag();
                    break;
                }
                Err(Failure::NeedHashPromotion(owner, Some(contract)))
                    if m.iterator_local_start.is_some_and(|first| owner < first) =>
                {
                    plan.outlined_visits += nested;
                    stores.collector(owner, contract)?;
                    break;
                }
                Err(Failure::NeedProjection(demand)) if m.iterator_local_start.is_some() && demand.symbol_store() => {
                    plan.outlined_visits += nested;
                    stores.suspend(demand)?;
                    break;
                }
                Err(error @ (Failure::NeedEnvironment(_) | Failure::NeedEnvironmentBatch(_))) => {
                    plan.outlined_visits += nested;
                    let Some(domains) = &mut domains else { return Err(error) };
                    domains.collect(error)?;
                    break;
                }
                Err(error @ (Failure::DiscoveryBranches(_) | Failure::Budget(_) | Failure::SharedArrayDomain | Failure::NeedSharedStringWrites | Failure::NeedSharedStringRetags | Failure::NeedSharedCollectionFreeze | Failure::NeedSharedSavedArray(_) | Failure::NeedSharedSavedHash(..) | Failure::NeedSharedSavedCollections(_) | Failure::NeedHashCopyDomain(_) | Failure::NeedHashPromotion(..) | Failure::NeedHashBatch(_) | Failure::NeedArrayPromotion(..) | Failure::NeedLoopInputs(_) | Failure::NeedNativeBoundary(_) | Failure::NeedProjection(_))) => return Err(error),
                Err(Failure::Refusal(reason)) if discovering => {
                    plan.outlined_visits += nested;
                    if let Some(trace) = &m.trace_log { trace.representation_demand(&m, &reason); }
                    deferred.get_or_insert_with(|| crate::analysis_refusal::at(&m, reason));
                    break;
                }
                Err(Failure::Refusal(e)) => return Err(crate::analysis_refusal::at(&m, e)),
            };
            // An ordered block owns a separate queue and has already
            // checked its direct-work limit. Charge it to total work,
            // just like an outlined source loop, without charging each
            // enclosing method the same direct visits again.
            if matches!(step, Step::ArrayEach(_)) {
                plan.outlined_visits += nested;
            }
            let getters = m.inlined_getters - getters_before;
            plan.inlined_getters += getters;
            if let Some(profile) = profile {
                profile.inlined_getters += getters;
            }
            let transfer_stop = if !matches!(step, Step::Continue | Step::Complete(..) | Step::IteratorHash(..))
                && m.stack.last().is_some_and(|f| f.pc == site.1 && !f.flow.exceptional[f.pc].is_empty())
            {
                schedule.protect(&m, plan, transfer_stop)
            } else {
                transfer_stop
            };
            match step {
                Step::Continue => {
                    let reader_test = getters != 0 && crate::call_operands::finish_reader_case_test(&mut m, site.1, transfer_stop)?;
                    if reader_test { combined_visits(1); }
                    let rescue_match = continue_rescue_matches && !reader_test
                        && crate::block_reuse::finish_rescue_match(&mut m, site, depth, transfer_stop)?;
                    if rescue_match {
                        combined_visits(1);
                        if let Some(profile) = profile { profile.join((site.0, site.1 + 1), "continued_rescue_match", 0); }
                    }
                    let (completion, _) = finish_adjacent(
                        &mut m, site, site.1 + usize::from(reader_test || rescue_match), depth, transfer_stop, profile,
                    )?;
                    if let Some(completion) = completion {
                        if let Some(result) = unwind_returns(plan, &mut slot, &mut m, completion, schedule.boundaries(),
                            region.is_none(), profile)? {
                            finish(plan, slot, m, result, &mut region)?;
                            break;
                        }
                    }
                }
                Step::EnumeratorYield { .. } => {
                    return Err("Enumerator yield outside its active producer".into());
                }
                Step::Call(c) => {
                    let _dispatch = if entry_queue {
                        crate::machine::edits::dispatch(slot, &m, &c)
                    } else { None };
                    let prior_cuts = schedule.boundaries().len();
                    if let Some((_, target)) = trial.filter(|(origin, _)| *origin == site) {
                        if schedule.has_room() {
                            if let Some(b) = crate::effect_join::Boundary::trial(&m, plan, transfer_stop, target) {
                                schedule.open(b);
                            }
                        }
                    }
                    if schedule.has_room() {
                        if let Some(boundary) = crate::effect_join::Boundary::for_call(
                            &m, &c, plan, transfer_stop,
                        ) {
                            schedule.open(boundary);
                        }
                    }
                    // Establish the source contract on the actual argument before trying
                    // a native boundary. A native child checks it again on its formals.
                    let store = m.guarded_store(&c);
                    let native = crate::recursive_methods::invoke(&mut m, &c);
                    if let Some(trace) = &m.trace_log {
                        let outcome = match &native {
                            Ok(Some(_)) => "native", Ok(None) => "inline", Err(_) => "retry_or_error",
                        };
                        trace.native_call(&m, &c, outcome);
                    }
                    let native = match native {
                        Ok(invocation) => invocation,
                        Err(Failure::Refusal(reason)) if discovering => {
                            if let Some(trace) = &m.trace_log { trace.representation_demand(&m, &reason); }
                            deferred.get_or_insert(Failure::Refusal(reason));
                            break;
                        }
                        Err(error) => {
                            scheduler::remember_demand(&m, &error);
                            let Some(domains) = &mut domains else { return Err(error) };
                            domains.collect(error)?;
                            break;
                        }
                    };
                    if let Some(mut invocation) = native {
                        m.profile_shortcut(c.rid, "native invocation");
                        if store.is_some_and(|arm| arm.native_result(&m, &c, &mut invocation)) {
                            if let Some(profile) = profile { profile.join(site, "native_guarded_store", 0); }
                        }
                        if invocation.assignment.is_some() {
                            if let (Some(profile), Some(frame)) = (profile.as_mut(), m.stack.last()) {
                                profile.join((frame.record.id, frame.pc), "native_assignment_prefix", 0);
                            }
                        }
                        if invocation.binding.is_some() {
                            if let (Some(profile), Some(frame)) = (profile.as_mut(), m.stack.last()) {
                                profile.join((frame.record.id, frame.pc), "native_instance_binding", 0);
                            }
                        }
                        schedule_native(
                            plan, &mut work, slot, root, m, c.destination, invocation, c,
                            forks, &mut region, &unwind,
                        )?;
                        break;
                    }
                    let local = if leaf_results.effects {
                        crate::block_reuse::effects::apply(&mut m, &c, false, store.map(|arm| arm.start))?
                    } else { None };
                    if let Some(arm) = store.filter(|_| local.is_none()) {
                        if let Some(profile) = profile {
                            profile.join(site, "guarded_store", 0);
                        }
                        m.enter_selected(c, crate::machine::ReturnTo::Caller, Some(arm), Some("guarded store continuation"))?;
                        continue;
                    }
                    let mut visits = 0;
                    let (hits, predicate_hits) = {
                        let cache = m.pure_summaries.borrow();
                        (cache.hits, cache.predicate_hits)
                    };
                    let mut ordered = Vec::new();
                    let leaf = match local.map(|(value, action)| {
                        ordered = action;
                        value
                    })
                        .or_else(|| crate::call_prefix::guarded_result(&mut m, &c)) {
                        value @ Some(_) => value,
                        None => crate::source_leaf::result(&mut m, &c, leaf_results)?,
                    };
                    use crate::memo_summaries::Outcome;
                    let summarized = match leaf {
                        Some(value) => Ok(Outcome::Return(value)),
                        None => crate::memo_summaries::result(&mut m, &c, &mut visits)
                            .map(Ok).unwrap_or_else(|| crate::pure_summaries::result(&mut m, &c, &mut visits).map(Outcome::Return))
                            .inspect(|_| m.profile_shortcut(c.rid, "source summary applied")),
                    };
                    plan.instruction_visits += visits;
                    if let Some(profile) = profile {
                        let cache = m.pure_summaries.borrow();
                        profile.source_summary_hits += cache.hits - hits;
                        if cache.predicate_hits > predicate_hits {
                            profile.join(site, "read_predicate_summary", 0);
                        }
                    }
                    if let Ok(outcome) = summarized {
                        let value = match outcome {
                            Outcome::Return(value) => value,
                            Outcome::Resume { pc, registers } => {
                                m.enter_residual(c, pc, registers)?;
                                continue;
                            }
                        };
                        m.reload()?;
                        let caller = m.stack.last_mut().ok_or("summary caller")?;
                        caller.registers[c.destination] = value;
                        caller.pc += 1;
                        if !ordered.is_empty() {
                            let tail = append_actions(plan, slot, ordered);
                            resume_effect(&mut m, plan, schedule.boundaries());
                            work.push((tail, m));
                            break;
                        }
                        if continue_source_returns {
                            // Call analysis may have added a continuation cut after transfer_stop was read.
                            let cut = schedule.boundaries()[prior_cuts..].iter().filter_map(|join| join.stop(&m))
                                .chain(transfer_stop).min();
                            if crate::branch_reuse::adjacent(&m, site, depth, cut).is_none() { continue; }
                            let (completion, combined) = finish_adjacent(&mut m, site, site.1, depth, cut, profile)?;
                            if combined || completion.is_some() {
                                if let Some(profile) = profile { profile.join(site, "continued_summary_return", 0); }
                            }
                            if let Some(completion) = completion {
                                combined_visits(1);
                                if let Some(result) = unwind_returns(plan, &mut slot, &mut m, completion, schedule.boundaries(),
                                    region.is_none(), profile)? {
                                    finish(plan, slot, m, result, &mut region)?;
                                    break;
                                }
                            }
                        }
                        continue;
                    }
                    let reason = summarized.unwrap_err();
                    if leaf_results.effects && crate::block_reuse::effects::prefer_inline(&m, &c) {
                        m.enter_for(c, "inline fresh field result")?;
                        continue;
                    }
                    let binding = crate::instance_projection::Bindings::candidate(&m, &c);
                    let target = if let Some(binding) = binding {
                        Some(Target::Binding(&c, binding))
                    } else if region.is_none() {
                        return_region::candidate(&m, &c)
                    } else {
                        None
                    };
                    if let Some(target) = target {
                        // Compare the outlined exits with the same caller spill as a direct call.
                        m.prune_call_frame()?;
                        if let Some(result) = return_region::outline(
                            plan,
                            slot,
                            &m,
                            target,
                            profile,
                            forks,
                        )? {
                            resume_region(
                                plan,
                                &mut work,
                                m,
                                c.destination,
                                result,
                                &mut region,
                                &unwind,
                            )?;
                            break;
                        }
                    }
                    m.enter_selected(c, crate::machine::ReturnTo::Caller, None, Some(reason))?;
                }
                Step::Catch(c, tag) => {
                    if schedule.has_room() {
                        if let Some(boundary) = crate::effect_join::Boundary::for_catch(
                            &m, plan, transfer_stop,
                        ) {
                            schedule.open(boundary);
                        }
                    }
                    m.enter_with(c, crate::machine::ReturnTo::Catch(tag))?;
                }
                Step::DefinedMethod(c, selector) => {
                    m.enter_with(c, crate::machine::ReturnTo::DefinedMethod(selector))?
                }
                Step::RespondTo(c) => m.enter_with(c, crate::machine::ReturnTo::RespondTo)?,
                Step::Negate(c) => m.enter_with(c, crate::machine::ReturnTo::Negate)?,
                Step::ArrayInitialize(iteration, destination) => {
                    m.flush()?;
                    iteration.enter(&mut m, destination)?;
                }
                Step::StringSubstitution(iteration, destination) => {
                    m.flush()?;
                    iteration.enter(&mut m, destination)?;
                }
                Step::HashEach(iteration, destination) => {
                    m.enter_hash_iteration(iteration, destination)?;
                }
                Step::Interpolate(c, left) => {
                    m.enter_with(c, crate::machine::ReturnTo::Interpolate(left))?
                }
                Step::RegexpIndex(call) => {
                    m.enter_with(call, crate::machine::ReturnTo::RegexpIndex)?
                }
                Step::MethodResult(c, value) => {
                    m.enter_with(c, crate::machine::ReturnTo::Constructor(value))?;
                }
                Step::DefinitionScope(c, owner, result) => {
                    m.enter_with(c, crate::machine::ReturnTo::DefinitionScope { owner, result })?;
                }
                Step::Construct(c) => {
                    let effect = if leaf_results.effects {
                        crate::block_reuse::effects::apply(&mut m, &c, true, None)?
                    } else { None };
                    if let Some((_, action)) = effect {
                        m.reload()?;
                        let caller = m.stack.last_mut().ok_or("constructor caller")?;
                        caller.registers[c.destination] = c.receiver;
                        caller.pc += 1;
                        if !action.is_empty() {
                            work.push((append_actions(plan, slot, action), m));
                            break;
                        }
                        continue;
                    }
                    let value = c.receiver.clone();
                    m.enter_with(c, crate::machine::ReturnTo::Constructor(value))?;
                }
                Step::Refine { value, nil_test } => {
                    let test = if nil_test {
                        m.expressions.borrow_mut().apply(
                            crate::expr::PureOp::IsNil,
                            vec![value.clone()],
                            crate::expr::Types::BOOL,
                        )
                    } else {
                        value.clone()
                    };
                    if let Some(truth) = crate::branch_facts::known(&m, &test) {
                        plan.implied_branches += 1;
                        refine(&mut m, &value, &test, nil_test, truth);
                        continue;
                    }
                    if let Some(profile) = profile {
                        profile.fork(site, "refine");
                    }
                    if schedule.has_room() {
                        if let Some(boundary) = crate::effect_join::Boundary::dispatch(
                            &m, plan, transfer_stop,
                        ) {
                            schedule.open(boundary);
                        }
                    }
                    forks.expand(root, &m, 1)?;
                    let mut yes = m.clone();
                    let mut no = m;
                    refine(&mut yes, &value, &test, nil_test, true);
                    refine(&mut no, &value, &test, nil_test, false);
                    let y = plan.push(placeholder());
                    let n = plan.push(placeholder());
                    plan.nodes[slot.0 as usize] = Node::Branch {
                        test,
                        yes: y,
                        no: n,
                    };
                    work.push((n, no));
                    work.push((y, yes));
                    break;
                }
                Step::CheckedHash { action, test, result, failure, destination } => {
                    forks.expand(root, &m, 1)?;
                    let branch = plan.push(placeholder());
                    let yes = plan.push(placeholder());
                    let no = plan.push(placeholder());
                    plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next: branch };
                    plan.nodes[branch.0 as usize] = Node::Branch { test, yes, no };
                    let mut success = m.clone();
                    crate::arrays::returning(&mut success, result, destination)?;
                    if let Some(completion) = unwind(&mut m, failure)? {
                        finish(plan, no, m, completion, &mut region)?;
                    } else {
                        work.push((no, m));
                    }
                    resume_effect(&mut success, plan, schedule.boundaries());
                    work.push((yes, success));
                    break;
                }
                Step::Checked {
                    test,
                    result,
                    failure,
                    destination,
                    success_alias,
                } => {
                    match crate::branch_facts::known(&m, &test) {
                        Some(true) => {
                            if let Some(key) = success_alias {
                                m.state = m.state.put_alias(key, result.clone())?;
                            }
                            let continuation = crate::arrays::returning(&mut m, result, destination)?;
                            plan.implied_branches += 1;
                            if let Some(Step::IteratorHash(action)) = continuation {
                                let next = plan.push(placeholder());
                                plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next };
                                resume_effect(&mut m, plan, schedule.boundaries());
                                work.push((next, m));
                                break;
                            }
                            continue;
                        }
                        Some(false) => {
                            plan.implied_branches += 1;
                            if let Some(completion) = unwind(&mut m, failure)? {
                                finish(plan, slot, m, completion, &mut region)?;
                                break;
                            }
                            continue;
                        }
                        None => {}
                    }
                    if let Some(profile) = profile {
                        profile.fork(site, "checked");
                    }
                    forks.expand(root, &m, 1)?;
                    let mut success = m.clone();
                    if let Some(key) = success_alias {
                        success.state = success.state.put_alias(key, result.clone())?;
                    }
                    let continuation = crate::arrays::returning(&mut success, result, destination)?;
                    let y = plan.push(placeholder());
                    let n = plan.push(placeholder());
                    plan.nodes[slot.0 as usize] = Node::Branch {
                        test,
                        yes: y,
                        no: n,
                    };
                    if let Some(completion) = unwind(&mut m, failure)? {
                        finish(plan, n, m, completion, &mut region)?;
                    } else {
                        work.push((n, m));
                    }
                    let next = if let Some(Step::IteratorHash(action)) = continuation {
                        let next = plan.push(placeholder());
                        plan.nodes[y.0 as usize] = Node::IteratorHash { action: action.into(), next };
                        next
                    } else {
                        y
                    };
                    resume_effect(&mut success, plan, schedule.boundaries());
                    work.push((next, success));
                    break;
                }
                Step::RackHeaders(hash, destination) => {
                    forks.expand(root, &m, 1)?;
                    let yes = plan.push(placeholder());
                    let no = plan.push(placeholder());
                    plan.nodes[slot.0 as usize] = Node::RackHeaders { hash, success: yes, failure: no };
                    let mut success = m.clone();
                    let Some(crate::application::EntryResult::Rack(crate::rack_response::Mode::Adapter { ref mut headers, .. })) =
                        success.entry_result
                    else {
                        return Err("Rack header projection outside the adapter".into());
                    };
                    *headers = Some(slot);
                    // The pinned adapter discards the return value of Hash#each.
                    crate::arrays::returning(&mut success, Value::Nil, destination)?;
                    work.push((yes, success));
                    let failure = crate::rack_response::raise("TypeError", "Rack header type");
                    if let Some(completion) = unwind(&mut m, failure)? {
                        finish(plan, no, m, completion, &mut region)?;
                    } else {
                        work.push((no, m));
                    }
                    break;
                }
                Step::RackEncode(response, destination) => {
                    forks.expand(root, &m, 2)?;
                    let success_node = plan.push(placeholder());
                    let failure_node = plan.push(placeholder());
                    let invalid_name = plan.push(placeholder());
                    plan.nodes[slot.0 as usize] = Node::RackEncode {
                        success: success_node,
                        failure: failure_node,
                        invalid_name,
                    };
                    plan.rack_responses.insert(slot.0 as usize, Some(*response));

                    let mut success = m.clone();
                    // The pinned adapter only returns the encoded value after ensure.
                    // The graph retains the encoded buffer through that continuation.
                    crate::arrays::returning(&mut success, Value::Nil, destination)?;
                    success.entry_result = Some(crate::application::EntryResult::Rack(crate::rack_response::Mode::Encoded(slot)));
                    work.push((success_node, success));

                    for (node, mut failed, class) in [
                        (invalid_name, m.clone(), "ArgumentError"),
                        (failure_node, m, "RangeError"),
                    ] {
                        let failure = Completion::Raise(Value::error(class));
                        if let Some(completion) = unwind(&mut failed, failure)? {
                            finish(plan, node, failed, completion, &mut region)?;
                        } else {
                            work.push((node, failed));
                        }
                    }
                    break;
                }
                Step::Host(mut call) => {
                    let mut slot = slot;
                    loop {
                        crate::host_each::before_host(&m)?;
                        if let Some(profile) = profile {
                            profile.fork(site, "host");
                        }
                        let mut success = m.clone();
                        let substitution = call.substitution.take();
                        let destination = call.destination;
                        let returns_failure = call.error_start.is_some();
                        let mut error_value = if returns_failure {
                            call.error.clone()
                        } else {
                            crate::host::error(&call)
                        };
                        let continuation = call.continue_with.take();
                        let direct = continuation.is_none() && substitution.is_none();
                        let mut next_host = None;
                        let mut split_step = None;
                        let mut ruby_argument_error = None;
                        let mut after_pairs = None;
                        let mut after_scanner = None;
                        match continuation.map(|value| *value) {
                            Some(crate::host::ContinueWith::Scanner { before, after, result }) => {
                                let next = plan.push(placeholder());
                                plan.nodes[slot.0 as usize] = Node::IteratorHash { action: before.into(), next };
                                slot = next;
                                success.reload()?;
                                let frame = success.stack.last_mut().ok_or("scanner continuation")?;
                                frame.registers[destination] = result;
                                frame.pc += 1;
                                after_scanner = Some(after);
                            }
                            Some(crate::host::ContinueWith::Call(next)) => success.enter(next)?,
                            Some(crate::host::ContinueWith::Host(next)) => next_host = Some(next),
                            Some(crate::host::ContinueWith::YieldPairs { block, invalid, invalid_class, .. }) => {
                                match crate::host_each::yield_pairs(
                                    &mut success, call.result.clone(), &block, invalid, invalid_class, destination,
                                )? {
                                    crate::host_each::PairStep::Collected(after) => after_pairs = Some(after),
                                    crate::host_each::PairStep::Iterate(each) => split_step = Some(Step::ArrayEach(each)),
                                }
                            }
                            other if substitution.is_none() => {
                                if let Some(crate::host::ContinueWith::ArgumentError { valid, message }) = &other {
                                    ruby_argument_error = Some((valid.clone(), message.clone(), m.clone()));
                                }
                                if let Some(crate::host::ContinueWith::Backref { home, value, split_yield }) = other {
                                    success.state = success.state.write(&home, "backref", value)?;
                                    if let Some(next) = split_yield {
                                        split_step = Some(next.apply(&mut success, call.result.clone(), destination)?);
                                    }
                                }
                                if split_step.is_none() {
                                    success.reload()?;
                                    let a = success.stack.last_mut().ok_or("Host continuation")?;
                                    a.registers[destination] = call.result.clone();
                                    a.pc += 1;
                                }
                            }
                            _ => {}
                        }
                        let input_fits = crate::host::request_fits(&m.expressions.borrow(), &call);
                        let terminal = !returns_failure && region.is_none() && crate::rack_response::uncaught_error(&m);
                        if !terminal {
                            forks.expand(root, &m, 1 + usize::from(!input_fits))?;
                        }
                        let mut error = m.clone();
                        let mut range = m;
                        let y = plan.push(placeholder());
                        let (n, r) = if terminal {
                            let failure = plan.rack_failure();
                            (failure, failure)
                        } else {
                            (plan.push(placeholder()), plan.push(placeholder()))
                        };
                        if let Some(substitution) = substitution.as_ref().filter(|_| !terminal) {
                            substitution.capture_error(&mut error, &mut error_value)?;
                        }
                        plan.nodes[slot.0 as usize] = Node::Host {
                            call: Rc::new(call),
                            success: y,
                            error: n,
                            range: r,
                        };
                        if returns_failure {
                            // The Ruby adapter decides which class to raise and which
                            // state changes precede the raise. Do not unwind past it.
                            error.reload()?;
                            let frame = error.stack.last_mut().ok_or("Host error continuation")?;
                            frame.registers[destination] = error_value;
                            frame.pc += 1;
                            resume_effect(&mut error, plan, schedule.boundaries());
                            work.push((n, error));
                        } else if !terminal {
                            if let Some(c) = unwind(&mut error, Completion::Raise(error_value))? {
                                finish(plan, n, error, c, &mut region)?;
                            } else {
                                work.push((n, error));
                            }
                        }
                        let mut range_value = Value::Error {
                            class: "RangeError".into(),
                            message: Box::new(Value::text("WIT frame limit")),
                            identity: Box::new(Value::Nil),
                            backtrace: Box::new(Value::Nil),
                            cause: Box::new(Value::Nil),
                            cause_explicit: false,
                        };
                        if !terminal && !input_fits {
                            if let Some(substitution) = &substitution {
                                substitution.capture_error(&mut range, &mut range_value)?;
                            }
                        }
                        let range_error = Completion::Raise(range_value);
                        if terminal {
                            // The Host operation selects the shared absent
                            // response directly, after its runtime effects.
                        } else if input_fits {
                            plan.nodes[r.0 as usize] = if crate::rack_response::mode(&range).is_some() {
                                plan.rack_responses.insert(r.0 as usize, None);
                                Node::Response
                            } else if range.at_entry() && range.entry_result == Some(crate::application::EntryResult::Text) {
                                Node::TextResult(None)
                            } else if range.array_callback_depth == 1 && range.native_frame.is_some()
                                || region.is_none() && range.source_loop.is_some()
                            {
                                // A proved-impossible range error has no exit state.
                                // In a loop an empty heap would look like a mutation
                                // of every object carried into the next iteration.
                                Node::RegionExit(usize::MAX)
                            } else {
                                Node::Exit(std::rc::Rc::new(Exit {
                                    completion: range_error,
                                    state: Default::default(),
                                    effects: vec![],
                                }))
                            };
                        } else if let Some(c) = unwind(&mut range, range_error)? {
                            finish(plan, r, range, c, &mut region)?;
                        } else {
                            work.push((r, range));
                        }
                        if let Some(next) = next_host {
                            slot = y;
                            m = success;
                            call = next;
                            continue;
                        }
                        if let Some(substitution) = substitution {
                            if substitution.defer_match(&success, destination) {
                                let actions = substitution.resume(&mut success, destination)?;
                                work.push((append_actions(plan, y, actions), success));
                            } else if let Some(truth) =
                                crate::branch_facts::known(&success, &substitution.test)
                            {
                                refine(
                                    &mut success,
                                    &substitution.test,
                                    &substitution.test,
                                    false,
                                    truth,
                                );
                                let actions = substitution.resume(&mut success, destination)?;
                                work.push((append_actions(plan, y, actions), success));
                            } else {
                                if let Some(profile) = profile {
                                    profile.fork(site, "substitution");
                                }
                                forks.expand(root, &success, 1)?;
                                let yes = plan.push(placeholder());
                                let no = plan.push(placeholder());
                                plan.nodes[y.0 as usize] = Node::Branch {
                                    test: substitution.test.clone(),
                                    yes,
                                    no,
                                };
                                let mut unmatched = success.clone();
                                refine(
                                    &mut unmatched,
                                    &substitution.test,
                                    &substitution.test,
                                    false,
                                    false,
                                );
                                let actions = substitution.resume(&mut unmatched, destination)?;
                                work.push((append_actions(plan, no, actions), unmatched));
                                refine(
                                    &mut success,
                                    &substitution.test,
                                    &substitution.test,
                                    false,
                                    true,
                                );
                                let actions = substitution.resume(&mut success, destination)?;
                                work.push((append_actions(plan, yes, actions), success));
                            }
                        } else if let Some((test, message, mut invalid)) = ruby_argument_error {
                            forks.expand(root, &success, 1)?;
                            let yes = plan.push(placeholder());
                            let no = plan.push(placeholder());
                            plan.nodes[y.0 as usize] = Node::Branch { test, yes, no };
                            let raised = crate::exceptions::argument_error(&mut invalid, message)?;
                            if let Some(completion) = unwind(&mut invalid, raised)? {
                                finish(plan, no, invalid, completion, &mut region)?;
                            } else {
                                work.push((no, invalid));
                            }
                            resume_effect(&mut success, plan, schedule.boundaries());
                            work.push((yes, success));
                        } else if let Some(action) = after_scanner {
                            let next = plan.push(placeholder());
                            plan.nodes[y.0 as usize] = Node::IteratorHash { action: action.into(), next };
                            resume_effect(&mut success, plan, schedule.boundaries());
                            work.push((next, success));
                        } else if let Some(invalid) = after_pairs {
                            schedule_after_each(plan, &mut work, y, root, success, invalid,
                                (Value::Nil, destination), forks, &mut region, &unwind)?;
                        } else {
                            match split_step {
                                Some(Step::ArrayEach(step)) => schedule_array_each(
                                    plan, &mut work, y, root, success, *step, forks, &mut region, &unwind,
                                )?,
                                None | Some(Step::Continue) => {
                                    if direct { resume_effect(&mut success, plan, schedule.boundaries()); }
                                    work.push((y, success));
                                }
                                _ => return Err("unexpected split block continuation".into()),
                            }
                        }
                        break;
                    }
                    break;
                }
                Step::IteratorHash(action) => {
                    let next = plan.push(placeholder());
                    plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next };
                    resume_effect(&mut m, plan, schedule.boundaries());
                    work.push((next, m));
                    break;
                }
                Step::IteratorHashRaise(action, error) => {
                    let next = plan.push(placeholder());
                    plan.nodes[slot.0 as usize] = Node::IteratorHash { action: action.into(), next };
                    if let Some(result) = unwind(&mut m, Completion::Raise(error))? {
                        finish(plan, next, m, result, &mut region)?;
                    } else {
                        work.push((next, m));
                    }
                    break;
                }
                Step::ArrayEach(step) => {
                    if let Some(profile) = profile {
                        profile.fork(site, "array_each");
                    }
                    schedule_array_each(
                        plan, &mut work, slot, root, m, *step, forks, &mut region, &unwind,
                    )?;
                    break;
                }
                Step::Complete(c) => {
                    if let Some(result) = unwind_returns(plan, &mut slot, &mut m, c, schedule.boundaries(), region.is_none(), profile)? {
                        finish(plan, slot, m, result, &mut region)?;
                        break;
                    }
                }
            }
        }
        if let Some((row, start)) = measured {
            profile.as_mut().unwrap().census.as_mut().unwrap().end(row, plan.instruction_visits - start);
        }
    }
    if let Some(domains) = domains.filter(|domains| !domains.keys.is_empty()) {
        return Err(Failure::NeedEnvironmentBatch(domains));
    }
    if let Some(failure) = deferred { return Err(failure); }
    Ok(())
}

struct ReturnResume {
    site: (u64, usize),
    depth: usize,
    identity: Rc<()>,
    tail: bool,
    constructor: Option<&'static str>,
}

fn return_resume(
    m: &Machine, completion: &Completion, continue_source: bool,
    continues_after_return: impl Fn(&crate::opcode::Opcode) -> bool,
    source_pairs: crate::source_pairs::Pairs,
) -> Option<ReturnResume> {
    use crate::opcode::Opcode::*;
    if !m.source_transfers_enabled || m.source_loop.is_some() || m.iterator_return.is_some()
        || m.native_frame.is_some()
    {
        return None;
    }
    if !matches!(completion, Completion::Return(_)) && !matches!(completion,
        Completion::Control(Value::Transfer { kind, target, .. }) if kind.as_ref() == "return" && **target == Value::Nil)
    {
        return None;
    }
    let [.., parent, callee] = m.stack.as_slice() else { return None; };
    let [send, ret] = parent.record.instructions.get(parent.pc..parent.pc + 2)? else { return None; };
    if !matches!(send.op, Send | SendZero | SendSelf | SendSelfZero | SendBlock | SendSelfBlock | Super | BlockCall) {
        return None;
    }
    let tail = ret.op == Return && ret.args.as_ref() == [callee.destination? as i64];
    let pair = source_pairs.at(parent, parent.pc);
    let constructor = if tail && matches!(callee.return_to, crate::machine::ReturnTo::Constructor(_)) { pair } else { None };
    if callee.return_to != crate::machine::ReturnTo::Caller && constructor.is_none() { return None; }
    let adjacent = matches!(
        ret.op, Jump | JumpIf | JumpNot | JumpNil | Return | ReturnNil | ReturnTrue | ReturnFalse | ReturnSelf
    ) || continues_after_return(&ret.op) || pair.is_some();
    if !tail && !(continue_source && adjacent) { return None; }
    Some(ReturnResume {
        site: (parent.record.id, parent.pc), depth: m.stack.len() - 1,
        identity: parent.identity.clone(), tail,
        constructor,
    })
}
fn resume_region(
    plan: &mut Plan,
    work: &mut Vec<(NodeId, Machine)>,
    mut machine: Machine,
    destination: usize,
    result: return_region::Continuations,
    region: &mut Option<&mut Region<'_>>,
    unwind: &impl Fn(&mut Machine, Completion) -> R<Option<Completion>>,
) -> R<()> {
    for (target, mut branch, completion) in result.abrupt {
        if let Some(completion) = unwind(&mut branch, completion)? {
            finish(plan, target, branch, completion, region)?;
        } else {
            work.push((target, branch));
        }
    }
    machine.array_facts = result.inherited_arrays;
    machine.iterator_hash_reads = result.inherited_hashes;
    for (target, value) in result.partitions {
        let mut branch = machine.clone();
        resume_value(&mut branch, value, destination)?;
        work.push((target, branch));
    }
    if let Some((next, value)) = result.normal {
        if let Some((binding, stored)) = result.binding {
            if stored.iter().any(|(_, value)| crate::request_environment::shared(value).is_some()) {
                // A native region can write through the same shared cell.
                machine.iterator_hash_reads.forget_bindings();
            }
            machine.state = binding.store(&machine.state, stored)?;
        }
        resume_value(&mut machine, value, destination)?;
        work.push((next, machine));
    }
    Ok(())
}

fn resume_value(machine: &mut Machine, value: return_region::ReturnValue, destination: usize) -> R<()> {
    let value = match value {
        return_region::ReturnValue::Scalar(value) => value,
        return_region::ReturnValue::Collection(shape, leaves) => shape.restore(&mut machine.state, &leaves)?,
    };
    machine.reload()?;
    let frame = machine.stack.last_mut().ok_or("outlined continuation")?;
    frame.registers[destination] = value;
    frame.pc += 1;
    Ok(())
}

/// Analyze one abstract element and require an invariant caller state at backedges.
/// Runtime iteration is represented by a Loop node, never unrolled using samples.
pub fn each(mut m: Machine, array: Value, block: Value, reverse: bool, id: LoopId) -> R<Plan> {
    let Value::Block { rid, receiver, .. } = &block else {
        return Err("runtime iterator requires analyzed block".into());
    };
    let rid = *rid;
    let receiver = receiver.as_ref().clone();
    let entry = m.state.clone();
    let old_effects = m.effects.len();
    let element = Value::Pointer {
        id: Box::new(Value::Record(
            "element".into(),
            Rc::new(vec![Value::int(id.0 as i64)]),
        )),
        domain: None,
    };
    m.enter(Call {
        rid,
        receiver,
        args: vec![element],
        closure: block,
        block: Value::Nil,
        entry: None,
        keywords: vec![],
        destination: 0,
    })?;
    let c = m.run()?;
    let mut effects = m.effects[old_effects..].to_vec();
    let mut p = Plan::default();
    let body = match c {
        Completion::Return(_) => {
            let projected = m.state.project(&[], &entry, false);
            for (key, object) in &entry.heap {
                if projected.heap.get(key) != Some(object) {
                    return Err(
                        format!("runtime loop needs a carried value for object {key}").into(),
                    );
                }
            }
            if projected.capture_cells != entry.capture_cells
                || projected.world_ivars != entry.world_ivars
                || projected.env_presence != entry.env_presence
                || projected.env != entry.env
                || projected.aliases != entry.aliases
                || projected.array_contents != entry.array_contents
                || projected.frozen_bytes != entry.frozen_bytes
                || projected.frozen_arrays != entry.frozen_arrays
                || projected
                    .frozen
                    .iter()
                    .filter(|id| entry.heap.contains_key(id))
                    .copied()
                    .collect::<im_rc::HashSet<_>>()
                    != entry.frozen
            {
                return Err("runtime loop needs a carried environment/alias/frozen state".into());
            }
            if !effects.is_empty() {
                effects.insert(0, Effect::Barrier)
            }
            p.push(Node::LoopNext {
                id,
                state: Rc::new(projected),
                effects: effects.clone(),
            })
        }
        c => {
            if !effects.is_empty() {
                effects.insert(0, Effect::Barrier)
            }
            p.push(Node::Exit(std::rc::Rc::new(Exit {
                completion: c,
                state: m.state,
                effects: effects.clone(),
            })))
        }
    };
    let next = p.push(Node::Exit(std::rc::Rc::new(Exit {
        completion: Completion::Return(array.clone()),
        state: entry,
        effects: if effects.is_empty() {
            vec![]
        } else {
            vec![Effect::Barrier]
        },
    })));
    let root = p.push(Node::Loop {
        id,
        array,
        reverse,
        body,
        next,
    });
    p.root = Some(root);
    crate::residual_cfg::Graph::new(&p).map_err(Failure::Refusal)?;
    Ok(p)
}
pub fn leaves(plan: &Plan) -> Vec<&Exit> {
    let mut out = vec![];
    let mut todo: Vec<NodeId> = plan.root.into_iter().collect();
    while let Some(id) = todo.pop() {
        match plan.get(id) {
            Node::Exit(e) => out.push(e.as_ref()),
            Node::Host {
                success,
                error,
                range,
                ..
            } => todo.extend([*success, *error, *range]),
            Node::Branch { yes, no, .. } => {
                todo.push(*no);
                todo.push(*yes)
            }
            Node::ArrayEach { next, failures, .. } => {
                todo.push(*next);
                todo.extend(failures);
            }
            Node::Jump(next) | Node::IteratorHash { next, .. } => todo.push(*next),
            _ => {}
        }
    }
    out
}

// Both the partial evaluator and the control graph must interpret Ruby
// truth, nil tests and inverted jumps in exactly the same way.
pub(crate) fn branch_value(
    m: &Machine, frame: &crate::machine::Activation, ins: &crate::flow::Instruction,
) -> R<(Value, Option<bool>)> {
    let index = *ins.args.first().ok_or("branch operand")? as usize;
    let value = m.resolve(frame.registers.get(index).ok_or("branch register")?);
    let known = if ins.op == crate::opcode::Opcode::JumpNil { value.nil_known() } else { value.truth_known() };
    Ok((value, known))
}

pub(crate) fn branch_edges(
    m: &Machine, frame: &crate::machine::Activation, op: &crate::opcode::Opcode, value: &Value,
) -> R<(Value, usize, usize)> {
    use crate::opcode::Opcode::*;
    let target = frame.flow.targets[frame.pc].ok_or("invalid branch")?;
    let next = frame.pc + 1;
    let (yes, no) = if *op == JumpNot { (next, target) } else { (target, next) };
    Ok((condition(m, value, *op == JumpNil), yes, no))
}

pub(crate) fn condition(m: &Machine, value: &Value, nil_test: bool) -> Value {
    use crate::expr::{self, PureOp, Types};
    if let Some(result) = crate::class_union::condition(m, value, nil_test) {
        return result;
    }
    if !nil_test && expr::types(value) == Some(Types::BOOL) {
        return value.clone();
    }
    let op = if nil_test { PureOp::IsNil } else { PureOp::Truth };
    m.expressions.borrow_mut().apply(op, vec![value.clone()], Types::BOOL)
}

pub(crate) fn refine(m: &mut Machine, value: &Value, test: &Value, nil_test: bool, yes: bool) {
    use crate::expr::{Expr, Types};
    crate::predicate_type_phi::refine(m, test, yes);
    crate::arrays::objects::tree::guard_fields(m, test, yes);
    m.state.assume(test.clone(), yes);
    if let Value::Dynamic { id, .. } = test {
        let narrowed = {
            let arena = m.expressions.borrow();
            if let Expr::TypeTest { value, accepted } = &arena.nodes[id.0 as usize] {
                let value = m.resolve(value);
                if let Value::Dynamic { id, types } = value {
                    let mask = if yes { *accepted } else { !*accepted };
                    let selected = types.with_tags(mask);
                    (selected != Types(0) && selected != types).then_some((
                        value,
                        Value::Dynamic {
                            id,
                            types: selected,
                        },
                    ))
                } else {
                    None
                }
            } else {
                None
            }
        };
        if let Some((before, after)) = narrowed {
            let after = crate::host_each::refine_pair(m, after);
            m.state.aliases.insert(before, after);
        }
    }
    if let Value::Dynamic { id, types } = value {
        let nil = if nil_test {
            yes
        } else {
            !yes && !types.contains(Types::BOOL)
        };
        if nil {
            m.state.aliases.insert(value.clone(), Value::Nil);
        } else if !nil_test && *types == Types::BOOL {
            m.state.aliases.insert(value.clone(), Value::Bool(yes));
        } else if (nil_test && !yes) || (!nil_test && yes) {
            let narrowed = Types(types.0 & !Types::NIL.0);
            let value_when_present = match &m.expressions.borrow().nodes[id.0 as usize] {
                Expr::Select { yes, no, .. } if *no == Value::Nil && yes.nil_known() == Some(false) => yes.clone(),
                Expr::Select { yes, no, .. } if *yes == Value::Nil && no.nil_known() == Some(false) => no.clone(),
                _ => Value::Dynamic { id: *id, types: narrowed },
            };
            m.state.aliases.insert(value.clone(), value_when_present);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::{Expr, Types}, rack_response, request_resources::Resource, world::World};
    use serde_json::json;

    fn machine() -> Machine {
        Machine::new(World::new(json!({
            "classes": {"Integer":{"id":1}, "Time":{"id":2}, "Class":{"id":3}, "SingletonClass:Time":{"id":4}},
            "methods": {}, "objects": [],
            "ireps": [
                {"id":3, "nregs":3, "ilen":2, "symbols":["convert"], "instructions":[
                    {"pc":0, "op":"SEND0", "args":[0,0]}, {"pc":1, "op":"RETURN", "args":[1]}
                ]},
                {"id":1, "nregs":3, "ilen":5, "instructions":[
                    {"pc":0, "op":"JMPIF", "args":[1,2]},
                    {"pc":1, "op":"LOADI_1", "args":[2]}, {"pc":2, "op":"RETURN", "args":[2]},
                    {"pc":3, "op":"LOADI_2", "args":[2]}, {"pc":4, "op":"RETURN", "args":[2]}
                ]},
                {"id":2, "nregs":4, "ilen":3, "symbols":["__local_offset"], "instructions":[
                    {"pc":0, "op":"LOADI_0", "args":[2]}, {"pc":1, "op":"SSEND", "args":[1,0,1]},
                    {"pc":2, "op":"RETURN", "args":[1]}
                ]}
            ]
        })).unwrap()).unwrap()
    }

    fn enter(m: &mut Machine, rid: u64, receiver: Value, args: Vec<Value>) {
        m.enter(Call {
            rid, receiver, args, block: Value::Nil, closure: Value::Nil,
            keywords: vec![], entry: None, destination: 0,
        }).unwrap();
    }

    #[test]
    fn live_symbol_evidence_partitions_a_join_until_the_last_use_of_the_key() {
        let mut base = machine();
        let key = base.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::SYMBOL,
        );
        enter(&mut base, 1, Value::Nil, vec![key.clone()]);
        base.stack.last_mut().unwrap().registers[1] = key.clone();
        let project = |name: &str, keep: bool, truth: bool| {
            let mut edge = base.clone();
            let test = edge.expressions.borrow_mut().apply(
                crate::expr::PureOp::Equal, vec![key.clone(), Value::Symbol(name.into())], Types::BOOL,
            );
            refine(&mut edge, &test, &test, false, truth);
            let mut projected = base.clone();
            if !keep { projected.stack.last_mut().unwrap().registers[1] = Value::Nil; }
            join::retain_keys(&edge, &mut projected);
            projected
        };
        let left = project("color", true, true);
        let right = project("count", true, true);
        assert!(!join::forward(&left, &right));
        assert_eq!(crate::branch_facts::symbol(&left, &key).as_deref(), Some("color"));
        assert_eq!(left.resolve(&key), key);
        assert!(join::forward(&left, &project("color", true, true)));
        assert!(join::forward(&project("count", false, true), &project("color", false, true)));
        assert_eq!(crate::branch_facts::symbol(&project("count", true, false), &key), None);
    }

    #[test]
    fn the_callee_can_finish_using_a_key_before_its_caller() {
        let mut edge = machine();
        let key = edge.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::SYMBOL,
        );
        // The caller uses r1 at its next instruction. The callee returns
        // through r0 and has already discarded its local copy of the key.
        enter(&mut edge, 3, Value::Nil, vec![key.clone()]);
        edge.stack[0].registers[1] = key.clone();
        enter(&mut edge, 1, Value::Nil, vec![Value::Nil]);
        let mut projected = edge.clone();
        let test = edge.expressions.borrow_mut().apply(
            crate::expr::PureOp::Equal, vec![Value::Symbol("color".into()), key.clone()], Types::BOOL,
        );
        refine(&mut edge, &test, &test, false, true);
        join::retain_keys(&edge, &mut projected);
        assert_eq!(crate::branch_facts::symbol(&projected, &key).as_deref(), Some("color"));
        projected.state.assumptions.clear();
        edge.state.assumptions.clear();
        let negated = edge.expressions.borrow_mut().fresh(
            Expr::Apply { op: crate::expr::PureOp::Not, args: vec![test.clone()] }, Types::BOOL,
        );
        refine(&mut edge, &negated, &negated, false, false);
        join::retain_keys(&edge, &mut projected);
        assert_eq!(projected.state.assumptions.get(&negated), Some(&Value::Bool(false)));
        projected.state.assumptions.clear();
        projected.stack[1].destination = Some(1);
        join::retain_keys(&edge, &mut projected);
        assert!(crate::branch_facts::symbol(&projected, &key).is_none());
    }

    #[test]
    fn key_presence_does_not_fork_the_remaining_activation_by_symbol() {
        let mut m = machine();
        enter(&mut m, 1, Value::Nil, vec![Value::Nil]);
        let (table, mut state) = m.state.allocate("Hash", "Hash", Default::default(), vec![]);
        Rc::make_mut(state.heap.get_mut(&table.local().unwrap()).unwrap()).pairs = vec![
            (Value::Symbol("quiet".into()), Value::Bool(false)),
            (Value::Symbol("absent".into()), Value::Nil),
            (Value::Symbol("full".into()), Value::int(1)),
        ];
        m.state = state;
        let key = m.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::SYMBOL,
        );
        let result = m.finite_hash_lookup(&table, "key?", &key, false, 1).unwrap();
        assert!(matches!(result, Some(Step::Continue | Step::IteratorHash(_))));
        assert_eq!(crate::expr::types(&m.stack.last().unwrap().registers[1]), Some(Types::BOOL));
        assert_eq!(crate::branch_facts::symbol(&m, &key), None);
        // Values have distinct identity, so a read still needs a split.
        let read = m.finite_hash_lookup(&table, "[]", &key, false, 1).unwrap();
        assert!(matches!(read, Some(Step::Refine { .. })));
    }

    #[test]
    fn only_a_successful_symbol_comparison_identifies_the_key() {
        let m = machine();
        let key = m.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::SYMBOL,
        );
        let literal = Value::Symbol("mode".into());
        for operands in [vec![key.clone(), literal.clone()], vec![literal.clone(), key.clone()]] {
            let test = m.expressions.borrow_mut().apply(crate::expr::PureOp::Equal, operands, Types::BOOL);
            for truth in [true, false] {
                let mut arm = m.clone();
                refine(&mut arm, &test, &test, false, truth);
                let name = crate::branch_facts::symbol(&arm, &key);
                assert_eq!(name.as_deref(), truth.then_some("mode"));
                assert_eq!(arm.resolve(&key), key);
            }
            assert_eq!(m.resolve(&key), key);
        }
    }

    #[test]
    fn the_same_forward_returns_merge_with_or_without_rack() {
        let mut m = machine();
        let flag = m.expressions.borrow_mut().fresh(
            Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::BOOL,
        );
        enter(&mut m, 1, Value::Nil, vec![flag]);
        for response in [false, true] {
            for input in [false, true] {
                let mut entry = m.clone();
                if input {
                    Resource::Input.allocate(&mut entry.state, Some(&Value::text("data"))).unwrap();
                }
                if response {
                    entry.entry_result = Some(crate::application::EntryResult::Rack(rack_response::Mode::Direct));
                }
                let plan = analyze(entry).unwrap();
                assert_eq!(plan.merged_returns, 1);
                assert!(plan.pure_summaries.is_some() && plan.native_body_reuse.is_some());
                let root = plan.root.unwrap();
                if response {
                    // An Integer alone is an invalid Rack response.
                    assert!(matches!(plan.rack_responses.get(&(root.0 as usize)), Some(None)));
                    assert!(matches!(plan.get(root), Node::Response));
                } else {
                    assert!(plan.rack_responses.is_empty());
                    let Node::Exit(exit) = plan.get(root) else { panic!("expected Ruby return") };
                    let Completion::Return(Value::Dynamic { id, types: Types::INT }) = &exit.completion
                        else { panic!("expected integer result") };
                    assert!(matches!(&plan.expressions.borrow().nodes[id.0 as usize],
                        Expr::Select { yes, no, .. } if *yes == Value::int(2) && *no == Value::int(1)));
                }
            }
        }
    }

    #[test]
    fn host_errors_in_a_ruby_graph_remain_exceptions() {
        let mut entry = machine();
        enter(&mut entry, 2, Value::Class("Time".into()), vec![]);
        let plan = analyze(entry).unwrap();
        let Node::Host { success, error, range, .. } = plan.get(plan.root.unwrap())
            else { panic!("expected clock operation") };
        assert!(plan.rack_responses.is_empty());
        assert!(matches!(plan.get(*success), Node::Exit(exit) if matches!(exit.completion, Completion::Return(_))));
        for id in [error, range] {
            assert!(matches!(plan.get(*id), Node::Exit(exit) if matches!(exit.completion, Completion::Raise(_))));
        }
    }

    #[test]
    fn nested_plans_and_probes_do_not_inherit_the_response_boundary() {
        let mut m = machine();
        m.entry_result = Some(crate::application::EntryResult::Rack(rack_response::Mode::Direct));
        m.begin_graph();
        assert!(rack_response::uncaught_error(&m));
        m.array_callback_depth = 1;
        assert!(m.building_graph());
        assert_eq!(rack_response::mode(&m), None);
        assert!(!rack_response::uncaught_error(&m));
        let probe = m.summary_probe(40);
        assert_eq!(rack_response::mode(&probe), None);
        assert!(probe.fresh_strings);
        assert!(!probe.building_graph());
    }
}
