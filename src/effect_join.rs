//! Resume a common source continuation after its incoming effects have run.
use crate::{
    analysis_profile::Profile,
    effect_properties::JoinEffects,
    expr::{self, Expr, Expressions, Types},
    identity_use::Uses,
    ids::NodeId,
    join_diagnostics::Status,
    machine::Machine,
    opcode::Opcode,
    plan::{Node, Plan},
    state::State,
    value::Value,
};

const REGION_LIMIT: usize = 48;
const ARRIVAL_LIMIT: usize = 16;
const DISPATCH_ARRIVAL_LIMIT: usize = 64;

#[derive(Clone, Copy, Debug, Default)]
pub(crate) enum BlockVersions {
    #[default]
    Disabled,
    Eager(usize),
    Selective(usize),
}

impl BlockVersions {
    pub(crate) fn configured(limit: u64, policy: Option<&str>) -> Result<Self, crate::builtins::Failure> {
        let limit = usize::try_from(limit).ok().filter(|n| *n < ARRIVAL_LIMIT)
            .ok_or("CHIBURU_BLOCK_VERSION_LIMIT must be between 1 and 15")?;
        match (policy.unwrap_or("selective"), limit) {
            ("selective" | "eager", 0) => Ok(Self::Disabled),
            ("eager", n) => Ok(Self::Eager(n)),
            ("selective", n) => Ok(Self::Selective(n)),
            _ => Err("CHIBURU_BLOCK_VERSION_POLICY must be eager or selective".into()),
        }
    }
}

struct Arrival {
    edges: Vec<NodeId>,
    original: Machine,
    projected: Option<Machine>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Branch,
    Dispatch,
    // No assumption about the effects or protection of the intervening
    // instructions. Only compare actual exits with the continuation proof.
    Graph,
    // Partition by the caller's guard before binding incoming values.
    Returning,
}

#[derive(Clone)]
pub(crate) struct Boundary {
    site: (u64, usize),
    depth: usize,
    frame: std::rc::Rc<()>,
    target: usize,
    kind: Kind,
    extended: bool,
    extended_joins: Option<std::rc::Rc<std::cell::Cell<usize>>>,
    meetings: Vec<usize>,
    first_node: usize,
    first_expression: usize,
    state: State,
    materializations: Option<crate::return_region::Materializations>,
    inherited_arrays: crate::array_facts::Facts,
    inherited_hashes: crate::hash_read_facts::Facts,
    arrivals: Vec<(NodeId, Machine)>,
    compact_exhausted: bool,
    passive: bool,
    pub(crate) trial_inputs: Option<usize>,
    pub(crate) references: Option<crate::reference_scan::Shared>,
}

#[derive(Clone, Copy)]
enum Projection<'a> {
    Caller(JoinEffects),
    Continuation(&'a crate::array_facts::Facts),
}

// Scoped to the immutable portion of the plan before any incoming
// edges are rewritten. Sibling paths can have different objects at the
// same local ID, so only the effects, never a heap walk, are shared.
struct JoinUses<'a> {
    nodes: &'a [Node],
    first: &'a Machine,
    effects: Option<Uses>,
    candidates: usize,
    paths: usize,
    discarded: usize,
    retired: usize,
}

impl<'a> JoinUses<'a> {
    fn new(nodes: &'a [Node], first: &'a Machine) -> Self {
        Self { nodes, first, effects: None, candidates: 0, paths: 0, discarded: 0, retired: 0 }
    }

    fn effects(&mut self, arm: &Machine, arena: &Expressions) -> Option<&Uses> {
        if !std::rc::Rc::ptr_eq(&arm.expressions, &self.first.expressions)
            || !std::rc::Rc::ptr_eq(&arm.recursive_methods, &self.first.recursive_methods)
        {
            return None;
        }
        if self.effects.is_none() {
            let registry = arm.recursive_methods.try_borrow().ok()?;
            self.effects = Some(Uses::effects(arena, self.nodes, &registry.functions, false));
        }
        self.effects.as_ref()
    }
}

impl Boundary {
    // An edit of a fresh String leaves an old-to-new version mapping.
    // Once the call returns, only an alias reachable from the continuation
    // can observe this mapping. Check the projected store, registers, and
    // the inputs of surviving expressions before removing any mappings.
    fn retire_private_edits(&self, m: &mut Machine) {
        if m.state.aliases == self.state.aliases { return; }
        let arena = m.expressions.borrow();
        let private: std::collections::HashSet<_> = m.state.aliases.keys()
            .filter(|key| !self.state.aliases.contains_key(key)
                && matches!(key, Value::Dynamic { types: Types::BYTES, .. })
                && crate::return_region::private_string(&arena, key, self.first_expression, &[], 0))
            .cloned().collect();
        if private.is_empty() { return; }
        let saved = m.state.aliases.clone();
        m.state.aliases.retain(|key, _| !private.contains(key));
        let roots = crate::handler_flow::continuation_roots(m);
        if crate::concrete_exception_phi::unobserved_from(m, &private, &roots) { return; }
        m.state.aliases = saved;
        if private.len() <= 1 || m.source_loop.is_none() { return; }
        // An observable version chain does not make independent edits
        // of other private temporaries observable.
        for key in private {
            let value = m.state.aliases.remove(&key).unwrap();
            if !crate::concrete_exception_phi::unobserved_from(m, &std::collections::HashSet::from([key.clone()]), &roots) {
                m.state.aliases.insert(key, value);
            }
        }
    }

    /// Compare the state needed at the successor, not the history of each
    /// incoming edge. The frame's live registers are compared separately so
    /// that value_join can bind differing scalar inputs on those edges.
    fn continuation_exit(
        &self, arm: &Machine, scan: &mut crate::reference_scan::Scan, uses: &mut JoinUses,
        arrays: &crate::array_facts::Facts, hashes: &crate::hash_read_facts::Facts,
        observations: &[(usize, Value)],
    ) -> Option<Machine> {
        if !Self::can_rejoin(arm) || !arm.effects.is_empty() || arm.handler_arrival.is_some() {
            return None;
        }
        let mut m = arm.clone();
        m.array_facts = arrays.clone();
        m.iterator_hash_reads = hashes.clone();
        let live = arm.register_liveness(arm.stack.last()?)?;
        let frame = m.stack.last_mut()?;
        let mut needed = live.at_join.get(frame.pc)?.clone();
        // These reads belong to the subplan's synthetic exit, not to
        // a Ruby instruction in this frame.
        if let Some(end) = &m.source_loop {
            if end.frame == frame.frame { end.retain(&mut needed); }
        }
        if let Some((id, _, result)) = m.iterator_return {
            if frame.frame == Value::Local(id) { needed.set_bit(result as u64, true); }
        }
        crate::frame_liveness::clear_dead(&mut frame.registers, &needed);
        for (r, value) in observations { frame.registers[*r] = value.clone(); }
        if matches!(self.kind, Kind::Graph | Kind::Returning) {
            // A handled marker can affect an unwind only inside the
            // corresponding protected interval. Keep it across any path
            // back to that interval, including jumps through ensure.
            frame.handled.retain(|&index| {
                let handler = &frame.record.catch_handlers[index];
                frame.flow.context_reachable(&frame.record, frame.pc, (handler.begin, handler.end))
            });
        }
        // SETIV reads the old binding for a shared cell. Frozen receivers
        // can raise before the store. Only ordinary private slots can be
        // killed, keeping the position of the field in the ivar table.
        if let Some(field) = live.overwritten[frame.pc].and_then(|index| frame.record.symbols.get(index))
            .filter(|field| field.starts_with('@') && m.native_frame.as_ref().is_none_or(|f| f.projection.is_none()))
        {
            let private = |v: &Value| crate::request_environment::shared(v).is_none();
            match &frame.receiver {
                Value::Local(id) if !m.state.frozen.contains(id) => {
                    let object = m.state.object(&frame.receiver).ok()?;
                    if object.kind == "Instance" && object.ivars.get(field).is_some_and(private) {
                        m.state = m.state.write(&frame.receiver, field, Value::Nil).ok()?;
                    }
                }
                Value::Saved(id) if crate::saved_instance::writable(&m.world, &m.state, *id).is_ok() => {
                    if let Some(value) = m.state.world_ivars.get_mut(&frame.receiver)
                        .and_then(|fields| fields.get_mut(field)).filter(|v| private(v))
                    {
                        *value = Value::Nil;
                    }
                }
                _ => {}
            }
        }
        let entry = self.state.object(&frame.frame).ok()?;
        m.state = m.state.replace_data(&frame.frame, entry.data.clone()).ok()?;

        // An observation can be forgotten, but never restore an assumption
        // invalidated by an earlier effect.
        let arena = arm.expressions.borrow();
        m.state.assumptions.retain(|k, v| self.state.assumptions.get(k) == Some(v) && self.stable(&arena, k));
        crate::arrays::forget_refinements(&self.state, &mut m.state);
        let restored = m.state.captures.len() > self.state.captures.len()
            || m.state.aliases.keys().any(|k| matches!(k, Value::Saved(_)) && !self.state.aliases.contains_key(k));
        // An allocation promoted during this call leaves a local-to-row
        // mapping. A stale name must not root the entire old object graph.
        // Check its reachability again after tracing all surviving roots.
        let mut promoted = Vec::new();
        if !m.state.aliases.ptr_eq(&self.state.aliases) {
            m.state.aliases.retain(|key, value| {
                if let Value::Local(id) = key {
                    if *id >= self.state.next_id
                        && crate::runtime_hashes::snapshot::promoted_row(value)
                    {
                        promoted.push((*id, value.clone()));
                        return false;
                    }
                }
                true
            });
        }
        let mut projected = false;
        let mut roots = crate::handler_flow::continuation_roots(&m);
        if restored {
            let count = roots.len();
            let restored = self.discard_restored_caches(&m, &self.state, &arena, uses, scan, &mut roots);
            roots.truncate(count);
            if let Some((state, exact)) = restored {
                projected = exact;
                // A nested body must still verify the initial contents of a
                // materialization before retiring its entry in the exit proof.
                if let Some(now) = &mut m.region_materializations {
                    let known = self.materializations.as_ref()?;
                    let retired = now.iter().filter(|(id, _)| !known.contains_key(id)
                        && !state.aliases.contains_key(&Value::Saved(**id)))
                        .map(|(id, item)| (*id, item.clone())).collect::<crate::return_region::Materializations>();
                    if !retired.is_empty() {
                        crate::return_region::discard_materializations(&self.state, &mut m.state, &retired)?;
                        for id in retired.keys() { now.remove(id); }
                    }
                }
                m.state = state;
            }
        }
        if !projected {
            m.state = m.state.project_with(&roots, &self.state, false, scan);
        }
        for (id, value) in promoted {
            if m.state.heap.contains_key(&id) { m.state.aliases.insert(Value::Local(id), value); }
        }
        self.retire_private_edits(&mut m);
        uses.retired += crate::handler_flow::retire_private_copies(&mut m, &self.state, &roots, self.first_expression);
        m.state.next_id = self.state.next_id;
        m.last_collection_producer = None;
        Some(m)
    }

    // A path-local observation must not keep a temporary object alive.
    // Only facts valid at this successor may contribute roots to projection.
    fn share_continuation(&mut self, plan: &mut Plan, work: &mut Vec<(NodeId, Machine)>, profile: &mut Option<Profile>) {
        if self.arrivals.len() < 2 { return; }
        let mut arrays = self.arrivals[0].1.array_facts.clone();
        let mut hashes = self.arrivals[0].1.iterator_hash_reads.clone();
        for (_, arm) in &self.arrivals[1..] {
            arrays.intersect(&arm.array_facts);
            hashes.intersect(&arm.iterator_hash_reads);
        }
        self.share_caller_state(plan, work, profile, &hashes, Projection::Continuation(&arrays), false);
    }

    // HandlerValues run on the original incoming edge. A checked
    // integer result is usable there if it is just arithmetic on stable
    // operands. The branch that guards overflow stays on that edge.
    fn edge_scalar(&self, arena: &Expressions, value: &Value) -> bool {
        use crate::expr::PureOp;
        let mut pending = vec![value.clone()];
        let mut seen = std::collections::HashSet::new();
        while let Some(v) = pending.pop() {
            if Self::materialized_scalar(arena, &v) || crate::value_join::stored_symbol(arena, &v) { continue; }
            // Truth and nil checks of a captured pointer depend on
            // its identity, never on the mutable bytes it references.
            if let Value::Dynamic { id, types: Types::BOOL } = &v {
                if let Expr::Apply { op: PureOp::Not | PureOp::Truth | PureOp::IsNil, args } = &arena.nodes[id.0 as usize] {
                    if !seen.insert(*id) { continue; }
                    pending.extend(args.iter().filter(|v| !crate::value_join::stored_reference(arena, v)).cloned());
                    continue;
                }
            }
            let Value::Dynamic { id, types: Types::INT } = v else {
                if !matches!(v, Value::Integer(_)) { return false; }
                continue;
            };
            if !seen.insert(id) { continue; }
            match &arena.nodes[id.0 as usize] {
                Expr::Apply { op: PureOp::BoundedInteger { .. } | PureOp::KnownIntegers(_)
                    | PureOp::Add | PureOp::Subtract | PureOp::Multiply | PureOp::GuardedMultiply, args } =>
                    pending.extend(args.iter().cloned()),
                _ if self.stable(arena, &v) => {}
                _ => return false,
            }
        }
        true
    }

    // Common values already exist on every edge. Only a differing input
    // needs a new evaluation at the cut; it must not repeat a mutable read.
    fn can_carry_changes(&self, a: &Machine, b: &Machine) -> bool {
        let arena = a.expressions.borrow();
        let scalar = |v: &Value| crate::value_join::stored_symbol(&arena, v) || Self::joinable_scalar(v)
            && (self.edge_scalar(&arena, v) || self.stable(&arena, v));
        let reference = |v: &Value| *v == Value::Nil || crate::value_join::stored_reference(&arena, v);
        let compatible = |(x, y): (&Value, &Value)| x == y || scalar(x) && scalar(y) || reference(x) && reference(y);
        a.stack.last().unwrap().registers.iter().zip(&b.stack.last().unwrap().registers).all(compatible)
            && a.state.heap.iter().all(|(id, left)| {
                let right = &b.state.heap[id];
                std::rc::Rc::ptr_eq(left, right) || left.ivars.keys().eq(right.ivars.keys())
                    && left.ivars.values().zip(right.ivars.values()).all(compatible)
            })
            && a.state.world_ivars.iter().all(|(key, fields)| fields.keys().eq(b.state.world_ivars[key].keys()))
    }

    // A region probe at entry has a separate exit contract. Independent
    // bodies must see the same sharing policy during discovery and replay:
    // their field demands contribute to the next pass's signature.
    fn can_rejoin(m: &Machine) -> bool {
        let admission = m.native_admission.borrow();
        // An expression-only iterator probe combines branch results with
        // select. It has no slot for incoming edge stores or jumps. Keep
        // the branch tree until the probe decides if effects are needed.
        !m.pure_array_callback && admission.extended_continuation_joins.is_some()
            && (!m.at_entry() || m.region_materializations.is_none())
    }

    fn can_suspend(m: &Machine) -> bool {
        !m.pure_array_callback && (m.at_entry()
            || (m.array_callback_depth == 1 && m.native_frame.is_some() && m.iterator_return.is_none()))
    }

    pub(crate) fn new(m: &Machine, plan: &Plan, stop: Option<usize>) -> Option<Self> {
        let frame = m.stack.last()?;
        if !Self::can_suspend(m) {
            return Self::graph(m, plan, stop, false);
        }
        let limit = stop.unwrap_or(frame.record.instructions.len() - 1);
        let mut has_call = false;
        let target = crate::block_flow::join(
            &frame.record, &frame.flow, frame.pc, limit, REGION_LIMIT, |pc| {
                has_call |= matches!(frame.record.instructions[pc].op,
                    Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero
                    | Opcode::SendBlock | Opcode::SendSelfBlock | Opcode::Super);
                true
            },
        );
        let Some(target) = target else {
            return Self::graph(m, plan, stop, false);
        };
        if !has_call && (stop == Some(target) || m.native_admission.borrow().extended_continuation_joins.is_none()) {
            return None;
        }
        Self::capture(m, plan, target, Kind::Branch, !has_call)
    }

    pub(crate) fn graph(
        m: &Machine, plan: &Plan, stop: Option<usize>, recovery: bool,
    ) -> Option<Self> {
        let frame = m.stack.last()?;
        if !Self::can_rejoin(m) {
            return None;
        }
        if recovery && !frame.flow.protection[frame.pc].iter().any(|&i| frame.record.catch_handlers[i].kind == 0) {
            return None;
        }
        let mut target = crate::block_flow::meeting(&frame.flow, frame.pc, recovery)?;
        // The class alternatives of a rescue clause refine the current
        // exception. A subsequent raise can still observe that refinement
        // through its implicit cause, even if the test register is dead.
        // Wait until the handler has released this exception.
        if !recovery && frame.pc > 0 && frame.record.instructions[frame.pc - 1].op == Opcode::Rescue {
            let here = frame.record.instructions[frame.pc].pc;
            for context in frame.exception_contexts.iter().rev() {
                let (begin, end) = context.interval;
                if (begin..end).contains(&here) && (begin..end).contains(&frame.record.instructions[target].pc) {
                    target = *frame.flow.indices.get(&end)?;
                }
            }
        }
        if stop.is_some_and(|limit| target >= limit)
            && !m.source_loop.as_ref().is_some_and(|end| end.next(frame) == Some(target) && stop == Some(target))
        { return None; }
        Self::capture(m, plan, target, Kind::Graph, true)
    }

    fn capture(
        m: &Machine, plan: &Plan, target: usize, kind: Kind, extended: bool,
    ) -> Option<Self> {
        Self::capture_at(m, plan, m.stack.len(), target, kind, extended)
    }

    fn capture_at(
        m: &Machine, plan: &Plan, depth: usize, target: usize, kind: Kind, extended: bool,
    ) -> Option<Self> {
        let frame = m.stack.get(depth.checked_sub(1)?)?;
        m.register_liveness(frame)?;
        let extended_joins = m.native_admission.borrow().extended_continuation_joins.clone();
        Some(Self {
            site: (frame.record.id, frame.pc),
            depth,
            frame: frame.identity.clone(),
            target,
            kind,
            extended,
            extended_joins,
            meetings: Vec::new(),
            first_node: plan.nodes.len(),
            first_expression: m.expressions.borrow().nodes.len(),
            state: m.state.clone(),
            materializations: m.region_materializations.clone(),
            inherited_arrays: m.array_facts.clone(),
            inherited_hashes: m.iterator_hash_reads.clone(),
            arrivals: Vec::new(),
            compact_exhausted: false,
            passive: false,
            trial_inputs: None,
            references: None,
        })
    }

    /// A branch with separate returns may have no common successor in
    /// this method. The suspended send in the caller supplies one. Use
    /// the state before the split, never the first returning sibling.
    pub(crate) fn returning(
        m: &Machine, plan: &Plan, base: usize, cuts: &[Self], entry_queue: bool,
    ) -> Option<Self> {
        use Opcode::*;
        if !Self::can_rejoin(m) { return None; }
        for depth in (base.max(1)..m.stack.len()).rev() {
            let caller = &m.stack[depth - 1];
            let call = caller.record.instructions.get(caller.pc)?;
            let target = caller.pc + 1;
            let next = caller.record.instructions.get(target)?;
            if !matches!(call.op, Send | SendZero | SendSelf | SendSelfZero | SendBlock | SendSelfBlock | Super | BlockCall)
                || !caller.flow.valid || !caller.flow.context_known
            { return None; }
            if cuts.iter().any(|cut| cut.stop_at(caller, depth) == Some(target)) { return None; }
            if matches!(next.op, Return | ReturnNil | ReturnTrue | ReturnFalse | ReturnSelf) {
                continue;
            }
            let callee = &m.stack[depth];
            let dest = callee.destination?;
            if !crate::flow::conditional(&next.op) || next.args.first().copied() != Some(dest as i64) {
                let split = m.stack.last()?;
                if !crate::block_flow::separate_returns(&split.record, &split.flow, split.pc) {
                    return None;
                }
            }
            let live = m.register_liveness(caller)?;
            let needed = live.at_join.get(target)?;
            let target = if needed.bit(dest as u64) {
                // Follow the result to its consumer, including paths where it
                // lives in a Ruby local across another call. This is a schedule,
                // never permission to skip or reorder those instructions.
                crate::block_flow::consumer(&caller.record, &caller.flow, target, dest)?
            } else {
                target
            };
            if cuts.iter().filter_map(|cut| cut.stop_at(caller, depth)).any(|pc| pc <= target) {
                return None;
            }
            // A separate body's signature can depend on refinements from
            // inside the guard (e.g. the encoding of an optional string).
            // Keep those paths precise if the caller reuses the input.
            if !entry_queue {
                let mut inputs = std::iter::once(&callee.receiver).chain(&callee.args)
                    .chain(callee.keywords.iter().map(|(_, v)| v));
                if inputs.any(|v| matches!(v, Value::Dynamic { .. })
                    && caller.registers.iter().enumerate().any(|(i, r)| {
                        Some(i) != callee.destination && needed.bit(i as u64) && m.resolve(r) == m.resolve(v)
                    }))
                { return None; }
            }
            let mut cut = Self::capture_at(m, plan, depth, target, Kind::Returning, true)?;
            // An ordinary value consumer may be part of a fused transfer.
            // Only collect real stops there. The optimized transfer can pass.
            cut.passive = needed.bit(dest as u64)
                && !crate::flow::conditional(&caller.record.instructions[target].op);
            return Some(cut);
        }
        None
    }

    pub(crate) fn unoccupied(&self) -> bool {
        self.arrivals.is_empty() && self.trial_inputs.is_none() && !self.retry()
    }

    pub(crate) fn returns(&self) -> bool { self.kind == Kind::Returning }

    pub(crate) fn local_join(&self) -> bool { self.kind == Kind::Branch }

    /// Run the existing join proofs at a later point of the same activation.
    /// Only the diagnostic experiment asks for this additional queue boundary.
    pub(crate) fn trial(m: &Machine, plan: &Plan, stop: Option<usize>, target: usize) -> Option<Self> {
        let f = m.stack.last()?;
        if target <= f.pc || target >= f.record.instructions.len() || stop.is_some_and(|s| target >= s)
            || !f.record.catch_handlers.is_empty()
            || f.flow.normal[f.pc..target].iter().enumerate().any(|(i, edges)|
                edges.iter().any(|next| *next <= f.pc+i))
        { return None; }
        let mut b = Self::dispatch(m, plan, stop)?;
        b.target = target;
        b.trial_inputs = Some(0);
        Some(b)
    }

    /// Hold the successful exits of one send at its successor. Unwinding is
    /// still handled by the owner of the rescue or ensure.
    pub(crate) fn dispatch(m: &Machine, plan: &Plan, stop: Option<usize>) -> Option<Self> {
        let frame = m.stack.last()?;
        let instruction = frame.record.instructions.get(frame.pc)?;
        let target = frame.pc + 1;
        let graph = Self::can_rejoin(m);
        if (!graph && !Self::can_suspend(m))
            || !matches!(instruction.op, Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero
                | Opcode::SendBlock | Opcode::SendSelfBlock | Opcode::Super)
            || !graph && instruction.args.get(2).is_some_and(|encoded| *encoded >= 16)
            || !frame.flow.valid
            || !frame.flow.context_known
            || target >= frame.record.instructions.len()
            || stop.is_some_and(|stop| target >= stop)
            || !graph && frame.flow.protection[frame.pc] != frame.flow.protection[target]
        {
            return None;
        }
        let kind = if Self::can_suspend(m) { Kind::Dispatch } else { Kind::Graph };
        Self::capture(m, plan, target, kind, false)
    }

    // Some predicates return separately known results. The conditional in
    // the caller may then never fork. Start collecting before the send, at
    // a common successor after the guarded work. Only actual arrivals
    // participate; unwinds and returns can bypass the meeting.
    fn guarded_successor(m: &Machine, stop: Option<usize>) -> Option<usize> {
        if !m.at_entry() || !Self::can_rejoin(m) { return None; }
        let frame = m.stack.last()?;
        let rows = &frame.record.instructions;
        let pc = frame.pc + 1;
        let guard = rows.get(pc)?;
        if !crate::flow::conditional(&guard.op) || guard.args.first() != rows[frame.pc].args.first() {
            return None;
        }
        let target = crate::block_flow::meeting(&frame.flow, pc, false)?;
        if target <= pc || stop.is_some_and(|end| target >= end) || crate::flow::terminal(&rows[target].op) {
            return None;
        }
        rows[pc + 1..target].iter().any(|s| matches!(s.op,
            Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero
            | Opcode::SendBlock | Opcode::SendSelfBlock)).then_some(target)
    }

    /// Share a source continuation after a call with runtime references
    /// or a callback owned by the current frame.
    pub(crate) fn for_call(
        m: &Machine, call: &crate::machine::Call, plan: &Plan,
        stop: Option<usize>,
    ) -> Option<Self> {
        // A call in the body of a source loop may have several normal
        // returns without an explicit conditional in the caller. Collect
        // the exits before evaluating the rest of the iteration.
        if m.source_loop.as_ref().is_some_and(|end| m.stack.last().is_some_and(|caller|
            end.frame == caller.frame && caller.record.instructions.get(caller.pc + 1)
                .is_some_and(|row| row.op == Opcode::ArrayRef && row.args.get(1) == Some(&(call.destination as i64)))))
            && Self::can_rejoin(m)
        {
            return Self::dispatch(m, plan, stop);
        }
        if !Self::can_suspend(m) || !call.keywords.is_empty() && !Self::can_rejoin(m) {
            return None;
        }
        m.native_admission.borrow().extended_continuation_joins.as_ref()?;
        // Different exceptions may be rescued to the same value. Collect
        // normal exits before the caller tests it, even when the receiver
        // and arguments are private objects and the guard only supplies a
        // literal fallback. Unrescued exceptions bypass this appointment.
        if m.at_entry() && Self::can_rejoin(m)
            && m.records.get(&call.rid).is_some_and(|record| !record.catch_handlers.is_empty())
            && m.stack.last().is_some_and(|caller| caller.record.instructions.get(caller.pc + 1)
                .is_some_and(|next| crate::flow::conditional(&next.op)
                    && next.args.first().copied() == Some(call.destination as i64)))
        {
            let mut boundary = Self::dispatch(m, plan, stop)?;
            boundary.extended = true;
            return Some(boundary);
        }
        if let Some(target) = Self::guarded_successor(m, stop) {
            return Self::capture(m, plan, target, Kind::Dispatch, true);
        }
        let arena = m.expressions.borrow();
        let is_runtime_reference = |value: &Value| {
            let value = m.resolve(value);
            arena.heap_regions(&value).is_some()
                || matches!(&value, Value::Pointer { .. } | Value::Error { .. })
                || value.local().is_ok_and(|id| m.state.runtime_hashes.contains_key(&id)
                    || m.state.runtime_arrays.contains_key(&id))
        };
        let local_callback = match &call.block {
            Value::Block { frame, rid, .. } => m.stack.last().is_some_and(|owner| {
                owner.frame == Value::Local(*frame)
                    && call.entry.as_ref().is_some_and(|entry| m.world.snapshot["core_methods"][entry].as_u64() != Some(call.rid))
                    && m.records.get(rid).is_some_and(|record| record.instructions.iter().any(|row| matches!(row.op,
                        Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero
                        | Opcode::SendBlock | Opcode::SendSelfBlock)))
            }),
            _ => false,
        };
        if !local_callback && (call.block != Value::Nil
            || !std::iter::once(&call.receiver).chain(&call.args)
                .chain(call.keywords.iter().map(|(_, v)| v)).any(is_runtime_reference))
        {
            return None;
        }
        let mut boundary = Self::dispatch(m, plan, stop)?;
        boundary.extended = true;
        Some(boundary)
    }

    /// Keep a bounded set of incoming versions for one activation. Once the
    /// set fills, try the existing liveness, store and edge-assignment proofs
    /// before specializing the next conditional. Incompatible paths stay live.
    pub(crate) fn compact(&mut self, policy: BlockVersions, plan: &mut Plan, profile: &mut Option<Profile>) {
        // Reduce a full run of identical returns before more predecessors
        // arrive. Returning never widens a value or emits edge assignments.
        if self.kind == Kind::Returning && self.arrivals.len() == ARRIVAL_LIMIT {
            let mut run = Vec::new();
            self.share_continuation(plan, &mut run, profile);
            self.arrivals.extend(run);
            return;
        }
        let (limit, selective) = match policy {
            BlockVersions::Disabled => return,
            BlockVersions::Eager(n) => (n, false),
            BlockVersions::Selective(n) => (n, true),
        };
        let inputs = self.arrivals.len();
        if self.compact_exhausted || inputs <= limit {
            return;
        }
        // At a conditional successor the regular resume groups edges by
        // their proved branch outcome. Preserve that partition before
        // widening scalar values into phi slots.
        if selective && self.branch_successors().is_some() && self.arrivals.iter()
            .any(|(_, m)| Self::branch_test(m).3.is_some())
        {
            self.compact_exhausted = true;
            if let Some(profile) = profile {
                profile.version_reason(self.site, self.target, "known_successor");
            }
            return;
        }
        let mut versions = Vec::new();
        self.resume_at(plan, &mut versions, profile, selective);
        if let Some(profile) = profile {
            profile.block_versions(self.site, self.target, inputs, versions.len());
        }
        // All paths stay at the same program counter. Each merged edge has
        // an explicit forward jump (or phi assignment) to its new placeholder.
        // If no pair is compatible, preserve the ordinary bounded cut.
        self.compact_exhausted = versions.len() >= inputs;
        versions.reverse();
        self.arrivals = versions;
    }

    pub(crate) fn arrived(&self, m: &Machine) -> bool {
        let limit = if self.kind == Kind::Dispatch && self.extended { DISPATCH_ARRIVAL_LIMIT } else { ARRIVAL_LIMIT };
        self.arrivals.len() < limit
            && m.stack.last().is_some_and(|f| f.pc == self.target && self.stop_at(f, m.stack.len()).is_some())
    }

    pub(crate) fn for_catch(m: &Machine, plan: &Plan, stop: Option<usize>) -> Option<Self> {
        m.native_admission.borrow().extended_continuation_joins.as_ref()?;
        let mut boundary = Self::dispatch(m, plan, stop)?;
        boundary.extended = true;
        Some(boundary)
    }

    pub(crate) fn target(&self) -> usize { self.target }

    // A short-circuit guard can reach the expensive arm from both a
    // known edge and a pending predicate. Meet them before that arm,
    // keeping the later boundary for paths bypassing it.
    pub(crate) fn guard_arm(&self, paths: &[(NodeId, Machine)]) -> Option<Self> {
        let &origin = self.meetings.last()?;
        let first = &paths.first()?.1;
        if self.passive || self.kind != Kind::Graph { return None; }
        if first.source_loop.is_none() && !first.native_frame.as_ref().is_some_and(|native|
            native.projection.as_ref().is_some_and(|(_, p)| p.graph.saved.is_some()))
        { return None; }
        let frame = first.stack.last()?;
        if !crate::flow::conditional(&frame.record.instructions[origin].op) { return None; }
        let mut pcs = paths.iter().map(|(_, arm)| arm.stack.last().unwrap().pc);
        let target = pcs.clone().find(|&pc| pc != origin)?;
        if target <= origin || target >= self.target || self.meetings.contains(&target)
            || !pcs.clone().any(|pc| pc == origin) || pcs.any(|pc| pc != target && pc != origin)
            || !frame.flow.normal[origin].contains(&target)
            || !frame.record.instructions[target..self.target].iter().any(|row| matches!(row.op,
                Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero
                | Opcode::SendBlock | Opcode::SendSelfBlock | Opcode::BlockCall))
        { return None; }
        let mut earlier = self.clone();
        earlier.target = target;
        Some(earlier)
    }

    // A retry after distinct post-states is only a chance to share work.
    // A verified multi-call transfer can pass it just like a path that
    // branches around it. Keep the original rendezvous and trial exits.
    pub(crate) fn retry(&self) -> bool { !self.meetings.is_empty() }

    pub(crate) fn stop(&self, m: &Machine) -> Option<usize> {
        if self.passive { return None; }
        self.stop_at(m.stack.last()?, m.stack.len())
    }

    pub(crate) fn stop_at(&self, frame: &crate::machine::Activation, depth: usize) -> Option<usize> {
        // An unwind can resume beyond this cut while siblings await it.
        (depth == self.depth && frame.pc <= self.target && std::rc::Rc::ptr_eq(&frame.identity, &self.frame))
            .then_some(self.target)
    }

    /// An unwind past this activation or its normal join belongs to an
    /// enclosing cut. Its handler may still receive siblings there.
    pub(crate) fn contains_handler(&self, m: &Machine) -> bool {
        m.stack.len() > self.depth || (m.stack.len() == self.depth
            && m.stack.last().is_some_and(|frame| {
                std::rc::Rc::ptr_eq(&frame.identity, &self.frame)
                    && (self.site.1..self.target).contains(&frame.pc)
            }))
    }

    pub(crate) fn suspend(&mut self, slot: NodeId, m: Machine) {
        if let Some(count) = &mut self.trial_inputs { *count += 1; }
        self.inherited_arrays.intersect(&m.array_facts);
        self.inherited_hashes.intersect(&m.iterator_hash_reads);
        self.arrivals.push((slot, m));
    }

    // Reuse the original entry state and the start of its effect history
    // across successive meetings. Taking either from one of the exits
    // would treat path-local objects as if they dominated all the others.
    pub(crate) fn resume(
        mut self,
        plan: &mut Plan,
        work: &mut Vec<(NodeId, Machine)>,
        profile: &mut Option<Profile>,
    ) -> Option<Self> {
        let start = work.len();
        let origin = self.target;
        let inputs = self.arrivals.len();
        self.release(plan, work, profile);
        let paths = &work[start..];
        if let Some(p) = profile.as_mut().filter(|_| inputs > 1) {
            p.scheduling.reductions += 1;
            p.scheduling.inputs += inputs;
            p.scheduling.outputs += paths.len();
        }
        if self.passive || self.extended_joins.is_none() || self.trial_inputs.is_some() || paths.len() < 2 {
            return None;
        }
        let first = &paths[0].1;
        if !Self::can_rejoin(first) { return None; }
        let frame = first.stack.last()?;

        // A condition known separately on each edge can have distinct
        // successors without ever forking a single machine.
        let target = if paths.iter().any(|(_, m)| m.stack.last().unwrap().pc != frame.pc) {
            // For a short circuit, some edges already took the branch
            // while others still have to test it. Even if the opposite
            // edge returns early, they can meet at this successor.
            let mut pcs = paths.iter().map(|(_, m)| m.stack.last().unwrap().pc);
            let tested = pcs.clone().find(|&pc| pc != origin)?;
            // Prefer the common successor. An appointment at the literal
            // fallback alone lets a still-dynamic truthy arm bypass the
            // join and expand the rest of the caller independently.
            // Do not follow the backedge to find a common exit. An
            // outlined iteration stops at the latch. Use the original
            // test PC even when the first arrival has taken the jump.
            // The actual short-circuit successor can itself be an exit:
            // the scheduler checks arrivals before handing exits back
            // to the loop analyzer.
            let latch = first.source_loop.as_ref().and_then(|end| end.latch(&frame.frame, origin));
            if let Some(join) = crate::block_flow::meeting(&frame.flow, origin, false)
                .filter(|&target| latch.is_none_or(|limit| target <= limit && target > origin))
            {
                join
            } else if pcs.clone().any(|pc| pc == origin) && pcs.all(|pc| pc == origin || pc == tested) {
                tested
            } else {
                return None;
            }
        } else {
            crate::continuation_demand::next(paths)?
        };
        // A backwards edge is a valid appointment. Do not chase the
        // same set of paths around a cycle indefinitely.
        if target == origin || self.meetings.contains(&target) { return None; }
        self.meetings.push(origin);
        self.target = target;
        if self.kind != Kind::Returning { self.kind = Kind::Graph; }
        self.extended = true;
        self.compact_exhausted = false;
        Some(self)
    }

    fn release(
        &mut self,
        plan: &mut Plan,
        work: &mut Vec<(NodeId, Machine)>,
        profile: &mut Option<Profile>,
    ) {
        if self.arrivals.len() > 1 {
            if let Some([unknown, yes, no]) = self.branch_successors() {
                let mut arrivals = [Vec::new(), Vec::new(), Vec::new()];
                for (edge, mut m) in std::mem::take(&mut self.arrivals) {
                    let (value, test, nil_test, known) = Self::branch_test(&m);
                    let index = match known {
                        Some(true) => 1,
                        Some(false) => 2,
                        None => 0,
                    };
                    if let Some(known) = known {
                        crate::symbolic::refine(&mut m, &value, &test, nil_test, known);
                        m.stack.last_mut().unwrap().pc = [unknown, yes, no][index];
                    }
                    arrivals[index].push((edge, m));
                }
                for (successor, arrivals) in [unknown, yes, no].into_iter().zip(arrivals).rev() {
                    self.target = successor;
                    self.arrivals = arrivals;
                    self.resume_at(plan, work, profile, false);
                }
                return;
            }
        }
        self.resume_at(plan, work, profile, false);
    }

    fn resume_at(&mut self, plan: &mut Plan, work: &mut Vec<(NodeId, Machine)>, profile: &mut Option<Profile>, compact: bool) {
        if self.arrivals.is_empty() {
            return;
        }
        if matches!(self.kind, Kind::Graph | Kind::Returning) {
            self.share_continuation(plan, work, profile);
            work.extend(self.arrivals.drain(..).rev());
            return;
        }
        // Edges retain their effects. Only the continuation is shared.
        let effects = (self.arrivals.len() > 1)
            .then(|| crate::effect_properties::join_effects(&plan.nodes[self.first_node..]))
            .flatten();
        let mut hashes = self.inherited_hashes.clone();
        if effects == Some(JoinEffects::Writes) && self.arrivals.len() > 1 {
            let first = &self.arrivals[0].1;
            let arena = first.expressions.borrow();
            hashes.include_common_entries(&first.iterator_hash_reads,
                self.arrivals[1..].iter().map(|(_, arm)| &arm.iterator_hash_reads),
                |hash| self.stable(&arena, hash));
            drop(arena);
            self.include_joined_read_types(&mut hashes);
        }
        if let Some(kind) = effects {
            if compact || kind == JoinEffects::Writes || self.caller_states_differ() {
                self.share_caller_state(plan, work, profile, &hashes, Projection::Caller(kind), compact);
            }
        } else if compact {
            if let Some(profile) = profile { profile.version_reason(self.site, self.target, "unsupported_effect"); }
        }
        // A sibling can have the same observable exit even when it differs
        // from the entry or the region contains opaque ordered effects.
        if !compact && self.extended_joins.is_some()
            && self.arrivals.first().is_some_and(|(_, m)| m.at_entry() || effects.is_none() && Self::can_rejoin(m))
        {
            self.share_continuation(plan, work, profile);
        }
        let mut resumed: Vec<Arrival> = Vec::new();
        let references = self.references.clone().unwrap_or_default();
        let mut scan = references.borrow_mut();
        for (slot, machine) in std::mem::take(&mut self.arrivals) {
            let Some(mut shared) = effects.and_then(|effects| self.project(&machine, effects, &hashes, &mut scan)) else {
                resumed.push(Arrival { edges: vec![slot], original: machine, projected: None });
                continue;
            };
            let all_prior = shared.stack.last().unwrap().registers.iter().all(|value| self.prior(value));
            let group = all_prior.then(|| resumed.iter_mut().find(|arrival| {
                arrival.projected.as_ref().is_some_and(|prior| {
                    crate::symbolic::join::forward(&shared, prior)
                })
            })).flatten();
            if let Some(group) = group {
                crate::handler_flow::merge_visits(&mut shared, group.projected.as_ref().unwrap());
                group.original.state.next_id = group.original.state.next_id.max(machine.state.next_id);
                group.original.array_facts.fields.intersect(&machine.array_facts.fields);
                group.projected = Some(shared);
                group.edges.push(slot);
            } else {
                resumed.push(Arrival { edges: vec![slot], original: machine, projected: Some(shared) });
            }
        }
        drop(scan);
        match effects {
            Some(JoinEffects::Readonly) => self.join_values(plan, &mut resumed, profile, false),
            Some(JoinEffects::Writes) if self.extended_joins.is_some() =>
                self.join_values(plan, &mut resumed, profile, true),
            _ => {}
        }
        for Arrival { edges, original, projected } in resumed.into_iter().rev() {
            if edges.is_empty() {
                continue;
            }
            let (slot, machine) = if edges.len() == 1 {
                (edges[0], original)
            } else {
                let target = plan.push(Node::Response);
                for edge in edges {
                    plan.nodes[edge.0 as usize] = Node::Jump(target);
                }
                self.record_extended_join(false);
                plan.continuation_boundary_diagnostics.record(
                    self.site, Status::Joined, self.decision("joined_effects"), &[self.target],
                );
                if let Some(profile) = profile {
                    profile.join(self.site, self.decision("joined_effects"), 0);
                }
                let mut machine = projected.unwrap();
                machine.array_facts.fields = original.array_facts.fields;
                machine.state.next_id = original.state.next_id;
                machine.flush().expect("projected continuation frame");
                (target, machine)
            };
            work.push((slot, machine));
        }
    }

    fn caller_states_differ(&self) -> bool {
        let Some((_, first)) = self.arrivals.first() else { return false };
        let Some(frame) = first.stack.last() else { return false };
        let Some(liveness) = first.register_liveness(frame) else { return false };
        let Some(live) = liveness.at_join.get(frame.pc) else { return false };
        self.arrivals[1..].iter().any(|(_, arm)| {
            first.region_materializations != arm.region_materializations
                || first.state.captures.len() != arm.state.captures.len()
                || first.state.aliases != arm.state.aliases
                    && [&first.state, &arm.state].iter().any(|state| state.aliases.keys().any(|key|
                        matches!(key, Value::Saved(_)) && first.state.aliases.get(key) != arm.state.aliases.get(key)))
                || frame.registers.iter().zip(&arm.stack.last().unwrap().registers)
                    .take(frame.record.nlocals).enumerate()
                    .any(|(i, (left, right))| left != right && !live.bit(i as u64))
        })
    }

    // When a runtime Hash has an empty fallback, choose the same mutable
    // representation on that edge. A local identity can be replaced only
    // before it has escaped the single live register. Keep the allocation
    // speculative until the entire continuation passes the ordinary proof.
    fn empty_hash_input(&self, m: &mut Machine) -> Option<crate::runtime_hashes::Allocation> {
        let registers = &m.stack.last()?.registers;
        for (index, value) in registers.iter().enumerate() {
            let Value::Local(id) = *value else { continue };
            if id < self.state.next_id || m.state.frozen.contains(&id) { continue; }
            let Ok(o) = m.state.object(value) else { continue };
            if o.kind != "Hash" || o.class != "Hash" || !o.pairs.is_empty() || !o.data.is_empty()
                || !o.ivars.is_empty() || o.default != Value::Nil || !o.site.is_empty() || o.hash_indexed
            { continue; }
            let Some(regions) = self.arrivals.iter().find_map(|(_, arm)| {
                let peer = arm.stack.last()?.registers.get(index)?;
                let (regions, _) = crate::value_join::represented_collection(&arm.expressions.borrow(), peer, Types::HASH)?;
                Some(regions)
            }) else { continue };
            let values = regions.whole.values(Types::HASH)?;
            let private = std::collections::HashSet::from([value.clone()]);
            m.stack.last_mut()?.registers[index] = Value::Nil;
            if !crate::concrete_exception_phi::unobserved_from(m, &private, &crate::handler_flow::continuation_roots(m)) {
                m.stack.last_mut()?.registers[index] = Value::Local(id);
                return None;
            }
            let (event, hash) = crate::runtime_hashes::collection_slot(m, Types::HASH, Some(values));
            m.expressions.borrow_mut().set_heap_regions(&hash, crate::heap_regions::Regions::wide(regions.whole));
            m.state.heap.remove(&id);
            m.stack.last_mut()?.registers[index] = hash;
            return Some(crate::runtime_hashes::Allocation::Hash {
                event, pairs: vec![], types: Types::HASH, frozen: false,
            });
        }
        None
    }

    // An assignment to a required input can shadow the original field
    // on just one edge. Compare the bindings as values, without losing
    // the original reference held by a caller or an ensure clause.
    fn input_columns(&self) -> Vec<Value> {
        let first = &self.arrivals[0].1;
        if !first.at_entry() || self.arrivals[1..].iter().all(|(_, m)| m.state.env.ptr_eq(&first.state.env))
            || self.arrivals.iter().any(|(_, m)| crate::request_environment::cleared(m))
        {
            return vec![];
        }
        let arena = first.expressions.borrow();
        arena.required_request_fields.iter().filter_map(|name| {
            let key = Value::text(std::str::from_utf8(name).ok()?);
            let prior = first.state.env.get(&key);
            let mut different = false;
            for (_, m) in &self.arrivals {
                let value = m.state.env.get(&key);
                different |= value != prior;
                match (value, m.state.env_presence.get(&key)) {
                    (None, None) => {}
                    (Some(value), Some(Value::Bool(true))) if expr::types(value) == Some(Types::BYTES)
                        && crate::value_join::stored_string(&arena, value) => {}
                    _ => return None,
                }
            }
            different.then_some(key)
        }).collect()
    }

    /// Paths with ordered effects can still have the same caller-visible
    /// store. Abstract the incoming scalar values at their common successor.
    fn share_caller_state(
        &mut self, plan: &mut Plan, work: &mut Vec<(NodeId, Machine)>, profile: &mut Option<Profile>,
        hashes: &crate::hash_read_facts::Facts, projection: Projection<'_>, compact: bool,
    ) {
        if self.arrivals.len() < 2 { return; }
        let references = self.references.clone().unwrap_or_default();
        let mut scan = references.borrow_mut();
        let mut groups: Vec<Vec<(usize, Machine)>> = Vec::new();
        let mut allocations = std::collections::HashMap::new();
        let fields = if matches!(projection, Projection::Continuation(..)) { self.input_columns() } else { vec![] };
        let observations = if matches!(projection, Projection::Continuation(..)) {
            crate::continuation_demand::observations::columns(&self.arrivals)
        } else { vec![] };
        if let Some(p) = profile { p.scheduling.observed_columns += observations.len(); }
        let mut uses = JoinUses::new(&plan.nodes[self.first_node..], &self.arrivals[0].1);
        for (index, (_, arm)) in self.arrivals.iter().enumerate() {
            let mut m = match projection {
                Projection::Continuation(arrays) => {
                    let Some(exit) = self.continuation_exit(arm, &mut scan, &mut uses, arrays, hashes, &observations) else { continue };
                    exit
                }
                Projection::Caller(_) => match self.caller_exit(arm, hashes, &mut scan, compact, &mut uses) {
                    Ok(m) => m,
                    Err(reason) => {
                        if compact {
                            if let Some(profile) = profile { profile.version_reason(self.site, self.target, reason); }
                        }
                        continue;
                    }
                },
            };
            crate::symbolic::join::retain_keys(arm, &mut m);
            if matches!(projection, Projection::Continuation(..)) && self.extended_joins.is_some()
                && m.at_entry()
            {
                if let Some(allocation) = self.empty_hash_input(&mut m) { allocations.insert(index, allocation); }
            }
            // Only the projected copies have extra columns. Remove them
            // before exposing the joined frame to the interpreter.
            for key in &fields {
                let Value::Bytes(bytes) = key else { unreachable!() };
                let value = crate::request_environment::value(&m, bytes);
                m.state.bind_env(key.clone(), Value::Nil, true);
                m.stack.last_mut().unwrap().registers.push(value);
            }
            m.state.escaped_bytes = self.state.escaped_bytes.clone();
            if let Some(group) = groups.iter_mut().find(|group| {
                let first = &group[0].1;
                m.active_enumerators == first.active_enumerators && m.same_value_continuation(first)
                    && crate::value_join::same_shape(first, &m, false)
                    && (!matches!(projection, Projection::Continuation(..)) || self.can_carry_changes(first, &m))
            }) {
                group.push((index, m));
            } else {
                groups.push(vec![(index, m)]);
            }
        }
        if let Some(profile) = profile { profile.scheduling.retired_frozen_copies += uses.retired; }
        if let (Some(profile), Some(effects)) = (profile.as_mut(), uses.effects.as_ref()) {
            profile.join_identity_checks.record(effects.inspected_nodes, uses.paths, uses.candidates, uses.discarded);
        }
        let mut shared = vec![false; self.arrivals.len()];
        for mut group in groups.into_iter().filter(|group| group.len() > 1) {
            let edges: Vec<_> = group.iter().map(|(i, _)| &self.arrivals[*i].1).collect();
            if let Projection::Continuation(..) = projection {
                let arena = edges[0].expressions.borrow();
                group[0].1.iterator_hash_reads.include_common_entries(&edges[0].iterator_hash_reads,
                    edges[1..].iter().map(|arm| &arm.iterator_hash_reads), |hash| self.stable(&arena, hash));
            }
            let machines: Vec<_> = group.iter().map(|(_, m)| m).collect();
            // Preserve the ordinary readonly join when it already accepts the
            // incoming shapes. It needs no speculative representation retry.
            if let Projection::Caller(kind @ JoinEffects::Readonly) = projection {
                let mut ordinary = edges.iter().map(|arm| self.project(arm, kind, hashes, &mut scan));
                if let Some(Some(first)) = ordinary.next() {
                    if ordinary.all(|arm| arm.is_some_and(|arm| arm.same_value_continuation(&first)
                        && crate::value_join::same_shape(&first, &arm, false))) { continue; }
                }
            }
            let first = machines[0];
            let same = (matches!(projection, Projection::Continuation(..))
                || first.stack.last().unwrap().registers.iter().all(|v| self.prior(v)))
                && machines[1..].iter().all(|m| crate::symbolic::join::forward(first, m));
            let (mut joined, actions) = if same {
                let mut m = first.clone();
                m.array_facts.fields = crate::arrays::objects::field_versions::Versions::merge(&edges);
                (m, None)
            } else if self.extended_joins.is_some() {
                if matches!(projection, Projection::Continuation(..)) && machines.iter().any(|m| {
                    let arena = m.expressions.borrow();
                    m.stack.last().unwrap().registers.iter().enumerate().any(|(i, v)| {
                        // A virtual instance allocated independently on every
                        // arm can keep its local name. same_shape has checked
                        // every alias and field, and merge binds all differing
                        // fields on the original edges. Never pass a local
                        // object through a runtime value slot.
                        let common = matches!(v, Value::Local(id)
                            if m.state.heap.get(id).is_some_and(|o| o.kind == "Instance")
                                && first.stack.last().unwrap().registers.get(i) == Some(v));
                        !common && !self.prior(v) && !self.edge_scalar(&arena, v)
                            && !crate::value_join::stored_reference(&arena, v)
                    })
                }) {
                    continue;
                }
                let Some((m, actions, _)) =
                    crate::value_join::merge(&machines, &edges, self.first_expression, false)
                else { continue };
                (m, Some(actions))
            } else {
                continue;
            };
            joined.iterator_hash_reads.include_common_symbols(
                &edges[0].iterator_hash_reads, edges[1..].iter().map(|edge| &edge.iterator_hash_reads),
                |hash| joined.state.runtime_hashes.values().any(|v| v == hash),
            );
            if !same || matches!(projection, Projection::Continuation(..)) {
                self.record_extended_join(true);
            }
            // Residual nodes are topologically ordered. Reserve the
            // edge stores before allocating their common successor.
            for (index, _) in &group {
                if let Some(allocation) = allocations.remove(index) {
                    let edge = &mut self.arrivals[*index].0;
                    let next = plan.push(Node::Response);
                    let action = crate::runtime_hashes::Action::Materialize { allocations: vec![allocation] };
                    plan.nodes[edge.0 as usize] = Node::IteratorHash { action: action.into(), next };
                    *edge = next;
                }
            }
            let target = plan.push(Node::Response);
            for (column, (index, _)) in group.iter().enumerate() {
                let (edge, incoming) = &self.arrivals[*index];
                joined.state.next_id = joined.state.next_id.max(incoming.state.next_id);
                joined.state.escaped_bytes.extend(incoming.state.escaped_bytes.iter().cloned());
                crate::handler_flow::merge_visits(&mut joined, incoming);
                plan.nodes[edge.0 as usize] = match &actions {
                    Some(actions) => Node::IteratorHash { action: actions[column].clone().into(), next: target },
                    None => Node::Jump(target),
                };
                shared[*index] = true;
            }
            for key in fields.iter().rev() {
                let value = joined.stack.last_mut().unwrap().registers.pop().unwrap();
                joined.state.bind_env(key.clone(), value, true);
            }
            joined.flush().expect("shared caller frame");
            let reason = match (projection, same) {
                (Projection::Continuation(..), true) if self.kind == Kind::Returning => "joined_return_state",
                (Projection::Continuation(..), false) if self.kind == Kind::Returning => "joined_return_values",
                (Projection::Continuation(..), true) if self.kind == Kind::Graph => "joined_control_flow_state",
                (Projection::Continuation(..), false) if self.kind == Kind::Graph => "joined_control_flow_values",
                (Projection::Continuation(..), true) => "joined_continuation_state",
                (Projection::Continuation(..), false) => "joined_continuation_values",
                (Projection::Caller(_), true) => "joined_caller_state",
                (Projection::Caller(_), false) => "joined_caller_values",
            };
            plan.continuation_boundary_diagnostics.record(self.site, Status::Joined, reason, &[self.target]);
            if let Some(profile) = profile { profile.join(self.site, reason, 0); }
            work.push((target, joined));
        }
        let mut indices = shared.into_iter();
        self.arrivals.retain(|_| !indices.next().unwrap());
    }

    fn caller_exit(
        &self, arm: &Machine, hashes: &crate::hash_read_facts::Facts,
        scan: &mut crate::reference_scan::Scan, compact: bool, uses: &mut JoinUses,
    ) -> Result<Machine, &'static str> {
        let frame = arm.stack.last().ok_or("missing_frame")?;
        let live = arm.register_liveness(frame).ok_or("unknown_liveness")?;
        let mut m = arm.clone();
        let frame = m.stack.last_mut().ok_or("missing_frame")?;
        crate::frame_liveness::clear_dead(&mut frame.registers, live.at_join.get(frame.pc).ok_or("unknown_liveness")?);
        let arena = arm.expressions.borrow();
        let evaluated = |value: &Value| self.stable(&arena, value) || Self::materialized_scalar(&arena, value)
            || crate::value_join::stored_string(&arena, value);
        if !frame.registers.iter().all(evaluated) {
            return Err("live_register");
        }
        let entry_frame = self.state.object(&frame.frame).map_err(|_| "missing_frame")?;
        m.state = m.state.replace_data(&frame.frame, entry_frame.data.clone()).map_err(|_| "missing_frame")?;
        // Materializing a saved object for a read installs a local cache. A
        // changed object, an escaped String or a promoted collection fails
        // this proof. The store and live-root checks reject surviving aliases.
        if let (Some(known), Some(now)) = (&self.materializations, &m.region_materializations) {
            if !now.ptr_eq(known) {
                let fresh = now.iter().filter(|(id, _)| !known.contains_key(id))
                    .map(|(&id, value)| (id, value.clone())).collect();
                // A saved String may retain its identity through another expression.
                if !crate::return_region::discard_materializations(&self.state, &mut m.state, &fresh).ok_or("materialization")?.is_empty() {
                    return Err("materialization");
                }
                if !known.iter().all(|(id, value)| now.get(id) == Some(value)) { return Err("materialization"); }
                m.region_materializations = Some(known.clone());
            }
        }
        m.array_facts = self.inherited_arrays.clone();
        m.iterator_hash_reads = hashes.clone();
        let mut base = self.state.clone();
        // Keep only assumptions still valid on the exit. Joining the
        // retained assumptions below also requires identical control state.
        base.assumptions.retain(|k, v| m.state.assumptions.get(k) == Some(v) && self.stable(&arena, k));
        crate::handler_flow::common_predicates(&mut m.state, &base);
        crate::handler_flow::common_predicates(&mut base, &m.state);
        // Reading a captured variable may restore a lexical frame on just
        // one path. Prove that it is a cache before comparing exit states,
        // even at a two-way join. Outlined calls use their own log above.
        if self.materializations.is_none() && m.region_materializations.is_none()
            && (m.state.captures.len() > base.captures.len()
                || m.state.aliases.iter().any(|(key, value)| matches!((key, value), (Value::Saved(_), Value::Local(_)))
                    && !base.aliases.contains_key(key)))
        {
            let mut roots = crate::handler_flow::continuation_roots(&m);
            if let Some((state, _)) = self.discard_restored_caches(&m, &base, &arena, uses, scan, &mut roots) {
                m.state = state;
            }
        }
        let projected = crate::arrays::project_caller(&base, &m.state, scan);
        if projected.heap.len() < m.state.heap.len() {
            let mut locals = Vec::new();
            for root in crate::handler_flow::continuation_roots(&m) {
                scan.value(&root, &mut locals);
            }
            if locals.iter().any(|id| !projected.heap.contains_key(id)) { return Err("live_reference"); }
        }
        m.state = projected;
        self.retire_private_edits(&mut m);
        let projected = &m.state;
        base.escaped_bytes = projected.escaped_bytes.clone();
        if !crate::value_join::compatible_store(&base, projected) {
            // Siblings may make the same caller-visible change. Admit this
            // post-state only when all surviving identities already dominate
            // the cut. The group must still pass the peer store/alias proof.
            if !compact || !self.prior_state(&arena, projected) {
                return Err("caller_store");
            }
        }
        for (id, object) in &projected.heap {
            let old = &base.heap[id];
            if !std::rc::Rc::ptr_eq(old, object) && object.kind == "Instance"
                && object.ivars.iter().any(|(key, value)| old.ivars.get(key) != Some(value) && !evaluated(value)) {
                return Err("instance_field");
            }
        }
        Ok(m)
    }

    fn discard_restored_caches(
        &self, machine: &Machine, entry: &State, arena: &Expressions, uses: &mut JoinUses,
        scan: &mut crate::reference_scan::Scan, roots: &mut Vec<Value>,
    ) -> Option<(State, bool)> {
        // Drop restored lexical slots only if their initial values are intact
        // and no continuation root retains the restored frame.
        let mut state = machine.state.clone();
        crate::capture::discard_restored(&machine.world, entry, &mut state).ok()?;
        // Only lazy materializations in exactly their snapshot state can be
        // rebuilt. Ordinary instances are kept by projection; a reference
        // through any of their fields protects the original identity.
        let mut candidates = std::collections::HashMap::new();
        for (key, value) in state.aliases.iter() {
            let Value::Saved(saved) = key else { continue };
            if entry.aliases.contains_key(key) || state.world_ivars.contains_key(key) { continue; }
            let object = machine.world.objects.get(saved)?;
            match value {
                Value::Dynamic { id, types: Types::BYTES } if id.0 as usize >= self.first_expression
                    && arena.saved_strings.contains(id) && object["kind"] == "String"
                    && object["frozen"].as_bool() == Some(state.frozen_bytes.contains(value))
                    && object["string_mode"].as_str().unwrap_or("utf8") == "utf8" => {
                    let Expr::Copy { value: Value::Bytes(bytes) } = &arena.nodes[id.0 as usize] else { continue };
                    if crate::value::unhex(object["bytes"].as_str()?).ok().as_ref() != Some(bytes.as_ref()) {
                        continue;
                    }
                }
                Value::Local(local) if !entry.heap.contains_key(local)
                    && matches!(object["kind"].as_str(), Some("Array" | "Hash"))
                    && machine.resolve(key) == *value && machine.saved_unchanged(*saved) => {}
                _ => continue,
            }
            candidates.insert(*saved, value.clone());
        }
        // Reuse this projection iff the eventual continuation has the
        // same local roots. Saved and Dynamic values carry no local edges.
        let mut exact = true;
        if !candidates.is_empty() {
            uses.candidates += candidates.len();
            uses.paths += 1;
            let effects = uses.effects(machine, arena)?;
            candidates.retain(|_, value| !effects.protects(value));
            // An IR use of a parent can also retain any of its children.
            // Resolve those edges in this path's heap, not the first arm's.
            let before = roots.len();
            roots.extend(effects.local_roots());
            exact = roots[before..].iter().all(|v| matches!(v, Value::Local(id) if entry.heap.contains_key(id)));
        }
        state = state.project_with(roots, entry, false, scan);
        if machine.state.captures.iter().any(|(saved, frame)| !entry.captures.contains_key(saved)
            && state.heap.contains_key(frame))
            || state.capture_slots.values().any(|cell| !state.capture_cells.contains_key(cell))
        {
            return None;
        }
        if candidates.is_empty() { return Some((state, exact)); }
        let retained = Uses::continuation(arena, &state, roots, &candidates);
        for (saved, value) in candidates {
            if retained.protects(&value) { continue; }
            if matches!(value, Value::Local(_)) { exact = false; }
            state.aliases.remove(&Value::Saved(saved));
            state.frozen_bytes.remove(&value);
            uses.discarded += 1;
        }
        Some((state, exact))
    }


    fn branch_test(m: &Machine) -> (Value, Value, bool, Option<bool>) {
        let frame = m.stack.last().unwrap();
        let ins = &frame.record.instructions[frame.pc];
        let nil_test = ins.op == Opcode::JumpNil;
        let value = m.resolve(&frame.registers[ins.args[0] as usize]);
        let test = crate::symbolic::condition(m, &value, nil_test);
        let known = if nil_test { value.nil_known() } else { value.truth_known() };
        let known = known.or_else(|| crate::branch_facts::known(m, &test));
        (value, test, nil_test, known)
    }

    fn branch_successors(&self) -> Option<[usize; 3]> {
        let frame = self.arrivals.first()?.1.stack.last()?;
        let origin = self.target;
        let row = frame.record.instructions.get(origin)?;
        if !crate::flow::conditional(&row.op) { return None; }
        let taken = frame.flow.targets[origin]?;
        let fallthrough = origin + 1;
        for successor in [taken, fallthrough] {
            if successor <= origin || frame.flow.protection.get(successor)? != &frame.flow.protection[origin] {
                return None;
            }
        }
        let (yes, no) = if row.op == Opcode::JumpNot { (fallthrough, taken) } else { (taken, fallthrough) };
        Some([origin, yes, no])
    }

    fn include_joined_read_types(&self, hashes: &mut crate::hash_read_facts::Facts) {
        // A guard can establish the same lookup type as a write on
        // another arm, such as a read followed by a lazy default.
        let first = &self.arrivals[0].1;
        let arena = first.expressions.borrow();
        hashes.include_joined_read_types(&first.iterator_hash_reads,
            self.arrivals[1..].iter().map(|(_, arm)| &arm.iterator_hash_reads),
            |hash| self.stable(&arena, hash),
            |index, value| self.arrivals[index].1.resolve(value));
    }

    fn join_values(
        &self, plan: &mut Plan, arrivals: &mut [Arrival], profile: &mut Option<Profile>,
        after_writes: bool,
    ) {
        let mixed = arrivals.first().and_then(|arrival| {
            arrival.original.native_admission.borrow().mixed_reference_attempts.clone()
        });
        let allow_mixed = mixed.is_some() && !after_writes;
        let mut groups: Vec<Vec<usize>> = Vec::new();
        for (index, arrival) in arrivals.iter().enumerate() {
            let Some(machine) = &arrival.projected else { continue };
            let group = groups.iter_mut().find(|group| {
                let first = arrivals[group[0]].projected.as_ref().unwrap();
                machine.same_value_continuation(first)
                    && crate::value_join::same_shape(machine, first, allow_mixed)
                    && (!after_writes || Self::joinable_registers(machine, first))
            });
            if let Some(group) = group {
                group.push(index);
            } else {
                groups.push(vec![index]);
            }
        }
        for group in groups {
            let machines = group.iter().map(|&index| arrivals[index].projected.as_ref().unwrap())
                .collect::<Vec<_>>();
            let edges = group.iter().map(|&index| &arrivals[index].original).collect::<Vec<_>>();
            let Some((mut machine, assignments, references)) =
                crate::value_join::merge(&machines, &edges, self.first_expression, allow_mixed)
            else { continue };
            if let Some(attempts) = mixed.as_ref().filter(|_| references.mixed) {
                attempts.set(attempts.get() + 1);
            }
            let target = plan.push(Node::Response);
            for (&index, action) in group.iter().zip(assignments) {
                let arrival = &mut arrivals[index];
                machine.state.next_id = machine.state.next_id.max(arrival.original.state.next_id);
                crate::handler_flow::merge_visits(&mut machine, arrival.projected.as_ref().unwrap());
                for edge in arrival.edges.drain(..) {
                    plan.nodes[edge.0 as usize] = Node::IteratorHash { action: (action.clone()).into(), next: target };
                }
            }
            machine.flush().expect("joined continuation frame");
            arrivals[group[0]] = Arrival { edges: vec![target], original: machine, projected: None };
            self.record_extended_join(after_writes || references.extended);
            let decision = self.decision(if after_writes { "joined_values_after_writes" } else { "joined_values" });
            plan.continuation_boundary_diagnostics.record(self.site, Status::Joined, decision, &[self.target]);
            if let Some(profile) = profile {
                profile.join(self.site, decision, 0);
            }
        }
    }

    fn record_extended_join(&self, after_writes: bool) {
        if let Some(count) = self.extended_joins.as_ref().filter(|_| self.extended || after_writes) {
            count.set(count.get() + 1);
        }
    }

    fn joinable_registers(left: &Machine, right: &Machine) -> bool {
        let arena = left.expressions.borrow();
        left.stack.last().unwrap().registers.iter()
            .zip(&right.stack.last().unwrap().registers).all(|(left, right)| {
                left == right || Self::joinable_scalar(left) && Self::joinable_scalar(right)
                    || Self::materialized_collection(&arena, left) && Self::materialized_collection(&arena, right)
                    || [left, right].iter().all(|v| **v == Value::Nil || crate::value_join::stored_string(&arena, v))
            })
    }

    fn joinable_scalar(value: &Value) -> bool {
        expr::types(value).is_some_and(|types| types.subset(Types::INT.union(Types::BOOL).union(Types::NIL)))
    }

    pub(crate) fn materialized_scalar(arena: &Expressions, value: &Value) -> bool {
        Self::joinable_scalar(value) && matches!(value, Value::Dynamic { id, .. } if matches!(
            arena.nodes[id.0 as usize],
            Expr::HashReadSlot { .. } | Expr::Snapshot { .. } | Expr::ScannerCount { .. }
            | Expr::NativeValue { field: 0 | 1 | 4, .. } | Expr::HandlerValue { .. }
        ))
    }

    fn materialized_collection(arena: &Expressions, value: &Value) -> bool {
        expr::types(value).is_some_and(|types| matches!(types, Types::ARRAY | Types::HASH)
            && crate::value_join::represented_collection(arena, value, types).is_some())
    }

    fn decision(&self, decision: &'static str) -> &'static str {
        match (self.kind == Kind::Dispatch, decision) {
            (true, "joined_effects") => "joined_dispatch_effects",
            (true, "joined_values") => "joined_dispatch_values",
            _ => decision,
        }
    }

    fn project(&self, m: &Machine, effects: JoinEffects, hashes: &crate::hash_read_facts::Facts, scan: &mut crate::reference_scan::Scan) -> Option<Machine> {
        let frame = m.stack.last()?;
        let live = m.register_liveness(frame)?;
        let mut projected = m.clone();
        let frame = projected.stack.last_mut()?;
        crate::frame_liveness::clear_dead(&mut frame.registers, live.before.get(frame.pc)?);
        // Compare the abstract stores without dead registers. The current
        // method has no child closures that can observe those registers.
        let before = self.state.object(&frame.frame).ok()?;
        if effects == JoinEffects::Readonly {
            projected.state = projected.state.replace_data(&frame.frame, before.data.clone()).ok()?;
            projected.state = crate::arrays::project_caller(&self.state, &projected.state, scan);
            if !crate::value_join::compatible_store(&self.state, &projected.state) {
                return None;
            }
        } else {
            // Writes can change preexisting objects. Compare the post-edge
            // stores and discard facts derived from earlier heap reads.
            let mut entry = self.state.clone();
            // A write invalidates observations of mutable state. A dominating
            // predicate on immutable inputs still holds if the arm retains it.
            let arena = m.expressions.borrow();
            entry.assumptions.retain(|key, value|
                projected.state.assumptions.get(key) == Some(value) && self.stable(&arena, key));
            crate::handler_flow::common_predicates(&mut projected.state, &entry);
            projected.state = projected.state.replace_data(&frame.frame, before.data.clone()).ok()?;
            projected.state = crate::arrays::project_caller(&entry, &projected.state, scan);
            projected.iterator_hash_reads = hashes.clone();
            projected.array_facts = self.inherited_arrays.clone();
            let arena = m.expressions.borrow();
            self.retire_private_edits(&mut projected);
            if !self.prior_state(&arena, &projected.state)
                || !projected.stack.last()?.registers.iter().all(|value| {
                    self.prior(value) && self.stable(&arena, value)
                        // Edge assignments carry an already computed value
                        // or reference, even after writes through an alias.
                        || self.extended_joins.is_some() && (Self::materialized_scalar(&arena, value)
                            || crate::value_join::stored_reference(&arena, value))
                })
            {
                return None;
            }
        }
        crate::symbolic::join::retain_keys(m, &mut projected);
        Some(projected)
    }

    fn prior_state(&self, arena: &Expressions, state: &State) -> bool {
        let stable = |value| self.stable(arena, value);
        let bindings = state.env.iter().chain(state.env_presence.iter())
            .chain(state.aliases.iter()).chain(state.exception_pointers.iter()).chain(state.exception_causes.iter());
        bindings.into_iter().all(|(key, value)| stable(key) && stable(value))
            && state.world_ivars.iter().all(|(key, ivars)| stable(key) && ivars.values().all(stable))
            && state.capture_cells.values().chain(state.runtime_arrays.values())
                .chain(state.runtime_hashes.values()).chain(state.frozen_bytes.iter())
                .chain(state.frozen_arrays.iter()).chain(state.escaped_bytes.iter())
                .chain(state.forbidden_saved_reads.iter()).all(stable)
            && state.code == self.state.code
            && state.heap.iter().all(|(id, object)| {
                if !self.state.heap.contains_key(id) {
                    return false;
                }
                object.ivars.values().chain(&object.data).chain(object.site.values())
                    .chain(std::iter::once(&object.default)).all(stable)
                    && object.pairs.iter().all(|(key, value)| stable(key) && stable(value))
            })
    }

    fn stable(&self, arena: &Expressions, value: &Value) -> bool {
        if !matches!(value, Value::Dynamic { .. } | Value::Pointer { .. } | Value::Sequence(_)
            | Value::Record(..) | Value::Block { .. } | Value::Error { .. } | Value::Transfer { .. })
        {
            return self.prior(value);
        }
        let mut todo = vec![value.clone()];
        let mut seen = std::collections::HashSet::new();
        while let Some(value) = todo.pop() {
            match value {
                Value::Dynamic { id, types } => {
                    if id.0 as usize >= self.first_expression {
                        return false;
                    }
                    if !seen.insert(id) {
                        continue;
                    }
                    let node = &arena.nodes[id.0 as usize];
                    // A materialized Symbol has no mutable dependencies.
                    // Walking back through to_sym to its source pair would
                    // forget a proven key at every later effect join.
                    if matches!(node, Expr::Snapshot { value, .. } if expr::types(value) == Some(Types::SYMBOL)) {
                        continue;
                    }
                    if matches!(node, Expr::HashLookup { .. })
                        || crate::predicate_values::reads_mutable_text(arena, &Value::Dynamic { id, types })
                    {
                        return false;
                    }
                    let collections = Types::ARRAY.union(Types::HASH)
                        .union(Types::QUERY_PARAMS).union(Types::INDIFFERENT_HASH);
                    let mut reads_collection = false;
                    node.visit_inputs(|input| {
                        reads_collection |= expr::types(input).is_some_and(|types| types.contains(collections));
                        todo.push(input.clone());
                    });
                    if reads_collection {
                        return false;
                    }
                }
                Value::Pointer { id, .. } => todo.push(*id),
                Value::Sequence(items) | Value::Record(_, items) =>
                    todo.extend(items.iter().cloned()),
                Value::Block { receiver, frame, incoming, copy, .. } => {
                    todo.extend([*receiver, Value::Local(frame), *incoming]);
                    todo.extend(copy.map(Value::Local));
                }
                Value::Error { message, identity, backtrace, cause, .. } =>
                    todo.extend([*message, *identity, *backtrace, *cause]),
                Value::Transfer { value, target, .. } => todo.extend([*value, *target]),
                value if !self.prior(&value) => return false,
                _ => {}
            }
        }
        true
    }

    fn prior(&self, value: &Value) -> bool {
        match value {
            Value::Dynamic { id, .. } => (id.0 as usize) < self.first_expression,
            Value::Local(id) => self.state.heap.contains_key(id),
            Value::Record(tag, fields) if tag.as_ref() == crate::source_while::PATTERN =>
                fields.iter().all(|field| self.prior(field)),
            // An ensure can be holding the same pending completion on both
            // paths. Check its payload, target, and identity recursively.
            Value::Transfer { value, target, .. } => self.prior(value) && self.prior(target),
            Value::Error { message, identity, backtrace, cause, .. } =>
                [message, identity, backtrace, cause].into_iter().all(|value| self.prior(value)),
            Value::Environment | Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_)
            | Value::Bytes(_) | Value::Symbol(_) | Value::Saved(_) | Value::Class(_) => true,
            _ => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        application::{Application, Response, ResponseBody, ResponseHeaders},
        machine::Call,
        runtime_hashes::{Action, Allocation},
        world::World,
    };
    use std::{cell::Cell, rc::Rc};

    fn dispatch_caller() -> (Machine, Rc<Cell<usize>>) {
        dispatch_caller_with_tail(vec![serde_json::json!({"pc": 1, "op": "RETURN", "args": [1]})])
    }

    fn dispatch_caller_with_tail(tail: Vec<serde_json::Value>) -> (Machine, Rc<Cell<usize>>) {
        let instructions = std::iter::once(serde_json::json!({"pc": 0, "op": "SEND0", "args": [1, 0]}))
            .chain(tail).collect::<Vec<_>>();
        let world = World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 3, "ilen": instructions.len(), "symbols": ["observation", "@item"],
                "instructions": instructions}]
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        let attempts = Rc::new(Cell::new(0));
        machine.native_admission.borrow_mut().extended_continuation_joins = Some(attempts.clone());
        machine.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil, block: Value::Nil,
            keywords: vec![], entry: None, destination: 0,
        }).unwrap();
        (machine, attempts)
    }

    #[test]
    fn required_input_can_follow_the_edge_but_deletion_stays_distinct() {
        let (entry, _) = dispatch_caller();
        let key = Value::text("ORIGINAL");
        entry.expressions.borrow_mut().required_request_fields.extend(
            [b"ORIGINAL".to_vec(), b"NEW".to_vec()]);
        let other = crate::request_environment::value(&entry, b"NEW");
        for present in [true, false] {
            let mut plan = Plan::default();
            let mut cut = Boundary::capture(&entry, &plan, 1, Kind::Graph, true).unwrap();
            for replaced in [true, false] {
                let mut arm = entry.clone();
                arm.stack[0].pc = 1;
                if replaced {
                    arm.state.bind_env(key.clone(), if present { other.clone() } else { Value::Nil }, present);
                }
                cut.suspend(plan.push(Node::Response), arm);
            }
            let mut work = vec![];
            cut.resume(&mut plan, &mut work, &mut None);
            assert_eq!(work.len(), if present { 1 } else { 2 });
            if present {
                let merged = &work[0].1;
                assert_eq!(merged.stack[0].registers.len(), entry.stack[0].registers.len());
                let Value::Dynamic { id, .. } = &merged.state.env[&key] else { panic!() };
                assert!(matches!(merged.expressions.borrow().nodes[id.0 as usize], Expr::HandlerValue { .. }));
            }
        }
    }

    #[test]
    fn a_fresh_empty_fallback_can_share_a_represented_hash_but_not_an_alias() {
        for alias in [false, true] {
            let (entry, _) = dispatch_caller();
            let mut plan = Plan::default();
            let mut cut = Boundary::capture(&entry, &plan, 1, Kind::Graph, true).unwrap();
            let mut decoded = entry.clone();
            let (_, hash) = crate::runtime_hashes::collection_slot(&mut decoded, Types::HASH, Some(Types::OPTIONAL_BYTES));
            let regions = crate::heap_regions::Regions::decoded_tree(Types::OPTIONAL_BYTES, Types::BYTES);
            decoded.expressions.borrow_mut().set_heap_regions(&hash, regions);
            decoded.stack[0].pc = 1;
            decoded.stack[0].registers[1] = hash;
            let mut fallback = entry.clone();
            let (empty, state) = fallback.state.allocate("Hash", "Hash", Default::default(), vec![]);
            fallback.state = state;
            fallback.stack[0].pc = 1;
            fallback.stack[0].registers[1] = empty.clone();
            if alias {
                fallback.state.bind_env(Value::text("other"), empty, true);
            }
            cut.suspend(plan.push(Node::Response), decoded);
            let edge = plan.push(Node::Response);
            cut.suspend(edge, fallback);
            let mut work = vec![];
            cut.resume(&mut plan, &mut work, &mut None);
            assert_eq!(work.len(), if alias { 2 } else { 1 });
            assert_eq!(matches!(&plan.nodes[edge.0 as usize], Node::IteratorHash { action, .. }
                if matches!(&**action, Action::Materialize { .. })), !alias);
            plan.root = Some(edge);
            crate::residual_cfg::Graph::application(&plan).unwrap();
        }
    }

    #[test]
    fn predicate_exits_collect_after_guarded_call_before_following_send() {
        use serde_json::json;
        let (entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPIF", "args": [1, 1]}),
            json!({"pc": 2, "op": "SSEND0", "args": [1, 0]}),
            json!({"pc": 3, "op": "SSEND0", "args": [1, 0]}),
            json!({"pc": 4, "op": "RETURN", "args": [1]}),
        ]);
        let call = Call {
            rid: 2, receiver: Value::Nil, args: vec![], closure: Value::Nil, block: Value::Nil,
            keywords: vec![], entry: None, destination: 1,
        };
        let mut plan = Plan::default();
        assert!(Boundary::for_call(&entry, &call, &plan, Some(3)).is_none());
        let mut cut = Boundary::for_call(&entry, &call, &plan, None).unwrap();
        assert_eq!(cut.target(), 3);
        // An observable write separates one return. The other two differ
        // only in a register overwritten by the next send.
        for (flag, changed) in [(true, false), (false, true), (false, false)] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 3;
            arm.stack[0].registers[1] = Value::Bool(flag);
            if changed { arm.state.bind_env(Value::text("seen"), Value::Bool(true), true); }
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = Vec::new();
        cut.resume(&mut plan, &mut work, &mut None);
        assert_eq!(work.len(), 2);
        assert_eq!(work.iter().filter(|(_, arm)| arm.state.env.contains_key(&Value::text("seen"))).count(), 1);
    }

    #[test]
    fn pure_iterator_probe_keeps_branch_results_as_expressions() {
        let (mut m, _) = dispatch_caller();
        m.array_callback_depth = 1;
        let plan = Plan::default();
        assert!(Boundary::can_rejoin(&m));
        m.pure_array_callback = true;
        assert!(!Boundary::can_rejoin(&m));
        assert!(Boundary::dispatch(&m, &plan, None).is_none());
        assert!(Boundary::for_catch(&m, &plan, None).is_none());
    }

    fn saved_caller() -> Machine {
        let (mut machine, _) = dispatch_caller();
        let objects = Rc::make_mut(&mut machine.world.objects);
        for id in 1..=64 {
            objects.insert(id, serde_json::json!({"kind":"String","bytes":"6162","frozen":id % 2 == 0}));
        }
        objects.insert(65, serde_json::json!({"kind":"Array","elements":[],"frozen":false}));
        objects.insert(66, serde_json::json!({"kind":"Hash","entries":[],"frozen":true}));
        machine
    }

    fn discard(boundary: &Boundary, arm: &Machine, uses: &mut JoinUses) -> State {
        boundary.discard_restored_caches(arm, &boundary.state, &arm.expressions.borrow(),
            uses, &mut Default::default(), &mut crate::handler_flow::continuation_roots(arm)).unwrap().0
    }

    #[test]
    fn a_snapshot_of_a_symbol_no_longer_reads_the_iteration_pair() {
        let entry = saved_caller();
        let mut arena = entry.expressions.borrow_mut();
        let pair = arena.fresh(Expr::HashPairParameter {
            values: Types::BYTES, keys: Types::BYTES, ascii_keys: None,
        }, Types::ARRAY);
        let key = arena.apply(expr::PureOp::ArrayAt, vec![pair, Value::int(0)], Types::BYTES);
        let symbol = arena.fresh(Expr::Apply {
            op: expr::PureOp::StringSymbol, args: vec![key],
        }, Types::SYMBOL);
        drop(arena);
        let (saved, _) = crate::predicate_values::snapshot(&entry, symbol.clone()).unwrap();
        let boundary = Boundary::dispatch(&entry, &Plan::default(), None).unwrap();
        let arena = entry.expressions.borrow();
        assert!(!boundary.stable(&arena, &symbol));
        assert!(boundary.stable(&arena, &saved));
    }

    #[test]
    fn reused_projection_must_have_the_same_local_roots() {
        let entry = saved_caller();
        let boundary = Boundary::dispatch(&entry, &Plan::default(), None).unwrap();
        let mut arm = entry.clone();
        arm.materialize(&Value::Saved(1)).unwrap();
        let (extra, state) = arm.state.allocate("Box", "Instance", Default::default(), vec![]);
        arm.state = state;
        for (root, exact) in [(entry.stack[0].frame.clone(), true), (extra, false)] {
            let nodes = [Node::IteratorHash {
                action: Action::HandlerValues { event: 0, values: vec![root] }.into(), next: NodeId(0),
            }];
            let mut uses = JoinUses::new(&nodes, &entry);
            let mut roots = crate::handler_flow::continuation_roots(&arm);
            let (state, reusable) = boundary.discard_restored_caches(&arm, &boundary.state, &arm.expressions.borrow(),
                &mut uses, &mut Default::default(), &mut roots).unwrap();
            assert_eq!(reusable, exact);
            assert_eq!(state == state.project(&crate::handler_flow::continuation_roots(&arm), &entry.state, false), exact);
        }
        arm.materialize(&Value::Saved(65)).unwrap();
        let mut uses = JoinUses::new(&[], &entry);
        let (_, reusable) = boundary.discard_restored_caches(&arm, &boundary.state, &arm.expressions.borrow(),
            &mut uses, &mut Default::default(), &mut crate::handler_flow::continuation_roots(&arm)).unwrap();
        assert!(!reusable);
    }

    #[test]
    fn one_effect_walk_for_all_candidates_and_arms() {
        let entry = saved_caller();
        let mut plan = Plan::default();
        let boundary = Boundary::dispatch(&entry, &plan, None).unwrap();
        let mut left = entry.clone();
        let values: Vec<_> = (1..=66).map(|id| left.materialize(&Value::Saved(id)).unwrap()).collect();
        let mut right = left.clone();
        left.state.env.insert(Value::text("path"), values[0].clone());
        right.state.escaped_bytes.insert(values[1].clone());
        for i in 0..32 {
            plan.push(Node::IteratorHash {
                action: Action::FreezeString { event: None, value: values[2 + i].clone() }.into(),
                next: NodeId(0),
            });
        }
        let mut uses = JoinUses::new(&plan.nodes, &entry);
        for (arm, keep) in [(&left, 1), (&right, 2)] {
            let state = discard(&boundary, arm, &mut uses);
            for id in 1..=66 {
                let retained = id == keep || (3..=34).contains(&id);
                assert_eq!(state.aliases.contains_key(&Value::Saved(id)), retained, "id {id}");
                if id <= 64 {
                    assert_eq!(state.frozen_bytes.contains(&values[id as usize - 1]), retained && id % 2 == 0);
                }
            }
        }
        assert_eq!(uses.candidates, 132);
        assert_eq!(uses.discarded, 66);
        assert_eq!(uses.effects.unwrap().inspected_nodes, 32);
    }

    #[test]
    fn effect_roots_follow_each_arms_cyclic_instance_graph() {
        let entry = saved_caller();
        let boundary = Boundary::dispatch(&entry, &Plan::default(), None).unwrap();
        let mut left = entry.clone();
        let text = left.materialize(&Value::Saved(1)).unwrap();
        let items = left.materialize(&Value::Saved(65)).unwrap();
        let map = left.materialize(&Value::Saved(66)).unwrap();
        let (parent, state) = left.state.allocate("Box", "Instance", Default::default(), vec![]);
        let (child, state) = state.allocate("Box", "Instance", Default::default(), vec![]);
        left.state = state.write(&parent, "@child", child.clone()).unwrap()
            .write(&child, "@parent", parent.clone()).unwrap();
        let mut right = left.clone();
        left.state = left.state.write(&child, "@value", text).unwrap();
        right.state = right.state.write(&child, "@value", Value::Sequence(vec![items, map].into())).unwrap();
        let nodes = [Node::IteratorHash {
            action: Action::HandlerValues { event: 0, values: vec![parent] }.into(), next: NodeId(0),
        }];
        let mut uses = JoinUses::new(&nodes, &entry);
        for (arm, has_text) in [(&left, true), (&right, false), (&left, true)] {
            let state = discard(&boundary, arm, &mut uses);
            assert_eq!(state.aliases.contains_key(&Value::Saved(1)), has_text);
            assert_eq!(state.aliases.contains_key(&Value::Saved(65)), !has_text);
            assert_eq!(state.aliases.contains_key(&Value::Saved(66)), !has_text);
        }
    }

    #[test]
    fn nested_exits_retire_only_unobservable_restored_values() {
        let mut entry = saved_caller();
        entry.array_callback_depth = 1;
        entry.region_materializations = Some(Default::default());
        let boundary = Boundary::dispatch(&entry, &Plan::default(), None).unwrap();
        let mut arm = entry.clone();
        arm.stack[0].pc = 1;
        let visible = arm.materialize(&Value::Saved(1)).unwrap();
        arm.stack[0].registers[1] = visible.clone();
        arm.materialize(&Value::Saved(2)).unwrap();
        let list = arm.materialize(&Value::Saved(65)).unwrap();
        arm.state = arm.state.replace_data(&list, vec![Value::int(5)]).unwrap();
        let mut uses = JoinUses::new(&[], &entry);
        let exit = boundary.continuation_exit(&arm, &mut Default::default(), &mut uses,
            &arm.array_facts, &arm.iterator_hash_reads, &[]).unwrap();
        let kept = exit.region_materializations.unwrap();
        assert_eq!(exit.state.aliases.get(&Value::Saved(1)), Some(&visible));
        assert!(kept.contains_key(&1));
        assert!(!exit.state.aliases.contains_key(&Value::Saved(2)));
        assert!(!kept.contains_key(&2));
        assert!(kept.contains_key(&65));
    }

    #[test]
    fn changed_promoted_aliased_and_opaque_materializations_survive() {
        let entry = saved_caller();
        let boundary = Boundary::dispatch(&entry, &Plan::default(), None).unwrap();
        let mut arm = entry.clone();
        let text = arm.materialize(&Value::Saved(1)).unwrap();
        arm.state.aliases.insert(Value::Saved(3), text);
        let array = arm.materialize(&Value::Saved(65)).unwrap();
        let hash = arm.materialize(&Value::Saved(66)).unwrap();
        arm.state = arm.state.replace_data(&array, vec![Value::int(5)]).unwrap();
        arm.state.runtime_hashes.insert(hash.local().unwrap(), Value::text("storage"));
        let mut uses = JoinUses::new(&[], &entry);
        assert_eq!(discard(&boundary, &arm, &mut uses).aliases, arm.state.aliases);

        arm.materialize(&Value::Saved(2)).unwrap();
        let nodes = [Node::RackEncode { success: NodeId(1), failure: NodeId(2), invalid_name: NodeId(3) }];
        let mut uses = JoinUses::new(&nodes, &entry);
        assert_eq!(discard(&boundary, &arm, &mut uses).aliases, arm.state.aliases);
        let other = saved_caller();
        assert!(uses.effects(&other, &other.expressions.borrow()).is_none());
    }

    #[test]
    fn virtual_instances_meet_only_with_the_same_class_and_alias_topology() {
        for change in ["none", "class", "alias", "frozen"] {
            let (entry, _) = dispatch_caller();
            let mut plan = Plan::default();
            let mut cut = Boundary::capture(&entry, &plan, 1, Kind::Graph, true).unwrap();
            for index in 0..4 {
                let mut arm = entry.clone();
                arm.stack[0].pc = 1;
                let different = index == 3;
                let class = if different && change == "class" { "Other" } else { "Box" };
                let (object, state) = arm.state.allocate(class, "Instance", Default::default(), vec![]);
                arm.state = state.write(&object, "@item", Value::int(index)).unwrap();
                let target = if different && change == "alias" { Value::Nil } else { object.clone() };
                arm.state = arm.state.write(&object, "@self", target).unwrap();
                if different && change == "frozen" { arm.state = arm.state.freeze(&object).unwrap(); }
                arm.stack[0].registers[1] = object;
                cut.suspend(plan.push(Node::Response), arm);
            }
            let mut work = Vec::new();
            cut.resume(&mut plan, &mut work, &mut None);
            assert_eq!(work.len(), if change == "none" { 1 } else { 2 }, "{change}");
            for (i, edge) in plan.nodes[..4].iter().enumerate() {
                if i == 3 && change != "none" {
                    assert!(matches!(edge, Node::Response));
                    continue;
                }
                let Node::IteratorHash { action, next } = edge else { panic!("missing edge") };
                let Action::HandlerValues { values, .. } = action.as_ref() else { panic!("missing slot") };
                assert_eq!(*values, vec![Value::int(i as i64)]);
                let joined = &work.iter().find(|(slot, _)| slot == next).unwrap().1;
                let object = &joined.stack[0].registers[1];
                let fields = &joined.state.object(object).unwrap().ivars;
                assert_eq!(&fields["@self"], object);
                assert!(matches!(fields["@item"], Value::Dynamic { types: Types::INT, .. }));
            }
        }
    }

    #[test]
    fn returning_siblings_share_a_continuation_with_correlated_field_values() {
        let (mut m, _) = dispatch_caller();
        let (instance, state) = m.state.allocate("Box", "Instance", Default::default(), vec![]);
        m.state = state.write(&instance, "@item", Value::int(0)).unwrap();
        m.stack[0].receiver = instance.clone();
        let mut plan = Plan::default();
        let mut cut = Boundary::capture_at(&m, &plan, 1, 1, Kind::Returning, true).unwrap();
        for input in [5, 9] {
            let mut arm = m.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = Value::int(input);
            arm.state = arm.state.write(&instance, "@item", Value::int(input + 1)).unwrap();
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = Vec::new();
        cut.resume(&mut plan, &mut work, &mut None);
        assert_eq!(work.len(), 1);
        for (node, input) in plan.nodes.iter().zip([5, 9]) {
            let Node::IteratorHash { action, next } = node else { panic!("missing edge") };
            let crate::runtime_hashes::Action::HandlerValues { values, .. } = action.as_ref() else { panic!("missing slots") };
            assert_eq!(*next, work[0].0);
            assert_eq!(*values, vec![Value::int(input), Value::int(input+1)]);
        }
    }

    #[test]
    fn continuation_uses_post_store_and_only_common_observations() {
        use crate::hash_read_facts::Key;
        let (entry, attempts) = dispatch_caller();
        let table = entry.expressions.borrow_mut().fresh(
            Expr::CollectionSlot { event: 1, values: None }, Types::HASH,
        );
        let observed = Value::text("observed");
        let common = Key::new(&entry.expressions.borrow(), &observed);
        let private = Key::new(&entry.expressions.borrow(), &Value::text("private"));
        let mut plan = Plan::default();
        let mut boundary = Boundary::dispatch(&entry, &plan, None).unwrap();
        let mut edges = Vec::new();
        for (i, mark) in [7, 7, 9].into_iter().enumerate() {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.state.env.insert(observed.clone(), Value::int(mark));
            arm.stack[0].registers[1] = Value::int(i as i64);
            if i == 0 {
                let (dead, state) = arm.state.allocate("Array", "Array", Default::default(), vec![]);
                arm.state = state;
                arm.stack[0].registers[2] = dead;
                arm.iterator_hash_reads.edit(table.clone(), private.clone(), Value::int(1), true);
            }
            arm.iterator_hash_reads.edit(table.clone(), common.clone(), Value::int(2), true);
            let slot = plan.push(Node::Response);
            edges.push(slot);
            boundary.suspend(slot, arm);
        }
        let mut work = Vec::new();
        boundary.resume(&mut plan, &mut work, &mut None);
        assert_eq!(work.len(), 2);
        assert_eq!(attempts.get(), 1);
        let (shared, m) = work.iter().find(|(_, m)| m.state.env[&observed] == Value::int(7)).unwrap();
        assert_eq!(m.state.heap.len(), entry.state.heap.len());
        assert!(m.state.next_id > entry.state.next_id);
        assert_eq!(m.iterator_hash_reads.get(&table, &common, false).cloned(), Some(Value::int(2)));
        assert_eq!(m.iterator_hash_reads.get(&table, &private, false).cloned(), None);
        for edge in &edges[..2] {
            assert!(matches!(plan.get(*edge), Node::IteratorHash { next, .. } if next == shared));
        }
    }

    #[test]
    fn only_unobservable_snapshot_string_copies_can_be_rematerialized() {
        let (mut entry, _) = dispatch_caller();
        Rc::make_mut(&mut entry.world.objects).insert(9, serde_json::json!({
            "kind": "String", "class": "String", "bytes": "6162", "frozen": true
        }));
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        let saved = Value::Saved(9);
        let mut edges = Vec::new();
        for i in 0..6 {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            if i > 0 {
                let copy = arm.materialize(&saved).unwrap();
                match i {
                    1 => arm.stack[0].registers[2] = copy,
                    2 => arm.stack[0].registers[1] = copy,
                    3 => { arm.state.escaped_bytes.insert(copy); }
                    4 => { arm.state.env.insert(Value::text("alias"), copy); }
                    5 => { arm.state.frozen_bytes.remove(&copy); }
                    _ => unreachable!(),
                }
            }
            let edge = plan.push(Node::Response);
            edges.push(edge);
            cut.suspend(edge, arm);
        }
        let mut work = Vec::new();
        cut.share_continuation(&mut plan, &mut work, &mut None);
        let [(next, joined)] = work.as_slice() else { panic!("expected a single shared suffix") };
        assert!(!joined.state.aliases.contains_key(&saved));
        assert!(joined.state.frozen_bytes.is_empty());
        assert!(edges[..2].iter().all(|edge| matches!(plan.get(*edge), Node::Jump(target) if target == next)));
        assert_eq!(cut.arrivals.iter().map(|(edge, _)| *edge).collect::<Vec<_>>(), edges[2..]);
    }

    #[test]
    fn a_frozen_receiver_may_raise_before_the_field_is_replaced() {
        use serde_json::json;
        let (mut entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "SETIV", "args": [1, 1]}),
            json!({"pc": 2, "op": "RETNIL"}),
        ]);
        let (receiver, state) = entry.state.allocate("Box", "Instance", Default::default(), vec![]);
        entry.state = state;
        entry.stack[0].receiver = receiver.clone();
        entry.state.frozen.insert(receiver.local().unwrap());
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        for marker in [Value::text("old"), Value::text("other")] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.state = arm.state.write(&receiver, "@item", marker).unwrap();
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = Vec::new();
        cut.share_continuation(&mut plan, &mut work, &mut None);
        assert!(work.is_empty());
        assert_eq!(cut.arrivals.len(), 2);
    }

    #[test]
    fn compacted_edges_keep_the_post_store_and_remain_forward() {
        let (entry, _) = dispatch_caller();
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        let key = Value::text("mark");
        let mut sources = Vec::new();
        for n in 0..ARRIVAL_LIMIT + 4 {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            // Each edge changes the entry store. Only equal post-stores
            // may share this continuation, including after an early merge.
            arm.state.env.insert(key.clone(), Value::int(if n == ARRIVAL_LIMIT + 3 { 9 } else { 7 }));
            let edge = plan.push(Node::Response);
            assert!(cut.arrived(&arm));
            sources.push(edge);
            cut.suspend(edge, arm);
            cut.compact(BlockVersions::Selective(1), &mut plan, &mut None);
        }
        let mut work = Vec::new();
        cut.resume(&mut plan, &mut work, &mut None);
        assert_eq!(work.len(), 2);
        for (n, mut edge) in sources.into_iter().enumerate() {
            while let Node::Jump(target) = plan.get(edge) {
                assert!(target.0 > edge.0);
                edge = *target;
            }
            let (_, continuation) = work.iter().find(|(slot, _)| *slot == edge).unwrap();
            let result = if n == ARRIVAL_LIMIT + 3 { 9 } else { 7 };
            assert_eq!(continuation.state.env.get(&key), Some(&Value::int(result)));
        }
    }

    #[test]
    fn pressure_preserves_known_successors_and_their_refinements() {
        use serde_json::json;
        let (entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPIF", "args": [1, 1]}),
            json!({"pc": 2, "op": "RETNIL"}), json!({"pc": 3, "op": "RETTRUE"}),
        ]);
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        let key = Value::text("mark");
        for truth in [true, false] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = Value::Bool(truth);
            arm.state.env.insert(key.clone(), Value::Bool(truth));
            cut.suspend(plan.push(Node::Response), arm);
            cut.compact(BlockVersions::Selective(1), &mut plan, &mut None);
        }
        assert_eq!(cut.arrivals.len(), 2);
        let mut work = Vec::new();
        cut.resume(&mut plan, &mut work, &mut None);
        assert_eq!(work.len(), 2);
        for (_, arm) in work {
            let pc = arm.stack[0].pc;
            assert!(matches!(pc, 2 | 3));
            assert_eq!(arm.state.env.get(&key), Some(&Value::Bool(pc == 3)));
        }
    }

    #[test]
    fn shares_only_unobserved_snapshot_reads_at_a_common_successor() {
        let (mut entry, _) = dispatch_caller();
        Rc::make_mut(&mut entry.world.objects).insert(9, serde_json::json!({
            "kind": "Array", "class": "Array", "elements": []
        }));
        let mut plan = Plan::default();
        let mut boundary = Boundary::dispatch(&entry, &plan, None).unwrap();
        let saved = Value::Saved(9);
        let mut paths = Vec::new();
        for index in 0..5 {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            if index > 0 {
                let local = arm.materialize(&saved).unwrap();
                match index {
                    1 => arm.stack[0].registers[2] = local, // dead at RETURN R1
                    2 => arm.state = arm.state.replace_data(&local, vec![Value::int(42)]).unwrap(),
                    3 => arm.outer_homes.push(local),
                    4 => arm.stack[0].registers[1] = local,
                    _ => unreachable!(),
                }
            }
            let edge = plan.push(Node::Response);
            paths.push(edge);
            boundary.suspend(edge, arm);
        }
        let mut work = Vec::new();
        boundary.share_caller_state(&mut plan, &mut work, &mut None, &Default::default(), Projection::Caller(JoinEffects::Writes), false);
        let [(next, joined)] = work.as_slice() else { panic!("expected one common successor") };
        assert!(joined.state.aliases.get(&saved).is_none());
        for edge in &paths[..2] {
            assert!(matches!(plan.nodes[edge.0 as usize], Node::Jump(target) if target == *next));
        }
        assert_eq!(boundary.arrivals.iter().map(|(edge, _)| *edge).collect::<Vec<_>>(), paths[2..]);
    }

    #[test]
    fn carries_an_ordered_string_read_or_nil_without_copying_the_string() {
        let (entry, _) = dispatch_caller();
        let mut arms = [entry.clone(), entry.clone()];
        let value = entry.expressions.borrow_mut().fresh(Expr::HashReadSlot {
            event: 0, types: Types::BYTES, encoding: None, environment_string: false, owned_string: false,
        }, Types::BYTES);
        arms[0].stack[0].registers[1] = value.clone();
        let sources = [&arms[0], &arms[1]];
        let (joined, actions, _) = crate::value_join::merge(&sources, &sources, 0, false).unwrap();
        let output = &joined.stack[0].registers[1];
        let Value::Dynamic { id, types: Types::OPTIONAL_BYTES } = output else { panic!("String or nil expected") };
        assert!(matches!(entry.expressions.borrow().nodes[id.0 as usize],
            Expr::HandlerValue { shared_heap_read: true, joined_string: true, encoding: None, .. }));
        assert!(entry.expressions.borrow().may_alias_retagged_string(output));
        for (action, expected) in actions.iter().zip([value.clone(), Value::Nil]) {
            assert!(matches!(action, Action::HandlerValues { values, .. } if values == &[expected]));
        }
        // Mutate the joined pointer and read the original Array element.
        let mut arena = entry.expressions.borrow_mut();
        let string = arena.fresh_copy(Value::text("before"));
        let event = arena.nodes.len() as u32;
        let array = arena.fresh(Expr::CollectionSlot { event, values: Some(Types::BYTES) }, Types::ARRAY);
        let test = arena.fresh(Expr::Field(b"X".to_vec()), Types::OPTIONAL_BYTES);
        let equal = arena.fresh(Expr::SamePointer { left: output.clone(), right: value.clone() }, Types::BOOL);
        let status = arena.select(equal, Value::int(201), Value::int(500)).unwrap();
        drop(arena);
        let mut plan = Plan::default();
        plan.expressions = entry.expressions.clone();
        plan.root = Some(plan.push(Node::IteratorHash {
            action: Action::Materialize { allocations: vec![Allocation::Array { event, items: vec![string], frozen: false }] }.into(),
            next: NodeId(1),
        }));
        plan.push(Node::IteratorHash { action: Action::ArrayAt { event: 0, array, index: Value::int(0) }.into(), next: NodeId(2) });
        plan.push(Node::Branch { test, yes: NodeId(3), no: NodeId(4) });
        for action in actions {
            plan.push(Node::IteratorHash { action: action.into(), next: NodeId(5) });
        }
        plan.push(Node::Branch { test: output.clone(), yes: NodeId(6), no: NodeId(7) });
        plan.push(Node::IteratorHash { action: Action::ReplaceString { target: output.clone(), source: Value::text("after"), copy_encoding: false }.into(), next: NodeId(8) });
        plan.push(Node::Response);
        plan.push(Node::Response);
        let response = |status| Some(Response { status, headers: ResponseHeaders::Fields(vec![]),
            body: ResponseBody::Chunks(vec![value.clone()]) });
        let app = Application { source_records: 0, nested_shared_arrays: false, plan, regexp_definitions: None,
            responses: [(7, response(Value::int(202))), (8, response(status))].into_iter().collect() };
        let wasm = crate::wasm::emit(&app).unwrap().wasm;
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(std::path::Path::new(&directory).join("stored-string-or-nil.wasm"), wasm).unwrap();
        }
        let lookup = entry.expressions.borrow_mut().fresh(Expr::HashLookup {
            hash: Value::Nil, key: Value::text("key"), contains: false,
        }, Types::OPTIONAL_BYTES);
        assert!(!crate::value_join::stored_string(&entry.expressions.borrow(), &lookup));
    }

    #[test]
    fn caller_receives_both_original_references_even_when_one_path_aliases_them() {
        use serde_json::json;
        let (entry, attempts) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "ARRAY", "args": [1, 2]}),
            json!({"pc": 2, "op": "RETURN", "args": [1]}),
        ]);
        let mut plan = Plan::default();
        let mut cut = Boundary::capture(&entry, &plan, 1, Kind::Graph, true).unwrap();
        let mut arena = entry.expressions.borrow_mut();
        let input = arena.fresh(Expr::Field(b"input".to_vec()), Types::BYTES);
        let snapshot = arena.fresh(Expr::Snapshot { event: 1, value: input, frozen: false, ascii: false }, Types::BYTES);
        let empty = arena.intern(Expr::Apply {
            op: expr::PureOp::ToString, args: vec![Value::Nil],
        }, Types::BYTES);
        let read = arena.fresh(Expr::HashReadSlot {
            event: 2, types: Types::BYTES, encoding: None, environment_string: false, owned_string: false,
        }, Types::BYTES);
        drop(arena);
        let mut incoming = Vec::new();
        for values in [[snapshot.clone(), snapshot], [empty, read]] {
            let mut m = entry.clone();
            m.stack[0].pc = 1;
            m.stack[0].registers[1..3].clone_from_slice(&values);
            let edge = plan.push(Node::Response);
            cut.suspend(edge, m);
            incoming.push((edge, values));
        }
        let mut work = Vec::new();
        cut.resume(&mut plan, &mut work, &mut None);
        let [(target, joined)] = work.as_slice() else { panic!("one shared continuation expected") };
        assert_eq!(attempts.get(), 1);
        let arena = joined.expressions.borrow();
        let regs = &joined.stack[0].registers;
        assert_ne!(regs[1], regs[2]);
        for value in &regs[1..3] {
            let Value::Dynamic { id, types: Types::BYTES } = value else { panic!("expected String") };
            assert!(matches!(arena.nodes[id.0 as usize],
                Expr::HandlerValue { shared_heap_read: true, joined_string: true, .. }));
        }
        for (edge, row) in incoming {
            let Node::IteratorHash { action, next } = plan.get(edge) else { panic!("missing edge assignment") };
            assert_eq!(next, target);
            assert!(matches!(action.as_ref(), Action::HandlerValues { values, .. } if values == &row));
        }
    }

    #[test]
    fn joined_non_ascii_tag_excludes_only_permanently_ascii_alternatives() {
        use crate::expr::Encoding;
        for frozen in [true, false] {
            let (entry, _) = dispatch_caller();
            let mut arms = [entry.clone(), entry.clone()];
            let mut arena = entry.expressions.borrow_mut();
            arena.shared_string_writes = true;
            arms[0].stack[0].registers[1] = arena.fresh(Expr::HashReadSlot {
                event: 0, types: Types::BYTES, encoding: Some(Encoding::Utf8),
                environment_string: false, owned_string: false,
            }, Types::BYTES);
            arms[1].stack[0].registers[1] = if frozen {
                arena.fresh(Expr::Apply {
                    op: expr::PureOp::ToString, args: vec![Value::Nil],
                }, Types::BYTES)
            } else {
                arena.fresh(Expr::Parameter {
                    encoding: Some(Encoding::Ascii), valid: true, pair: None, private_pair: false,
                }, Types::BYTES)
            };
            arena.note_string_escape(&arms[1].stack[0].registers[1]);
            drop(arena);
            let sources = [&arms[0], &arms[1]];
            let (joined, _, _) = crate::value_join::merge(&sources, &sources, 0, false).unwrap();
            let value = &joined.stack[0].registers[1];
            let mut arena = entry.expressions.borrow_mut();
            assert_eq!(arena.encoding(value), None);
            let tags = crate::heap_strings::expression_modes(&arena, value, 32);
            assert!(tags.contains(Encoding::Ascii) && tags.contains(Encoding::Utf8));
            assert!(!tags.contains(Encoding::Binary));
            assert_eq!(arena.non_ascii_encoding(value), frozen.then_some(Encoding::Utf8));
            arena.shared_string_retags = true;
            assert_eq!(arena.non_ascii_encoding(value), None);
        }
    }

    #[test]
    fn string_carrier_does_not_repeat_lookups_or_allocate_again() {
        let (entry, _) = dispatch_caller();
        let mut arena = entry.expressions.borrow_mut();
        for source in [Value::Nil, Value::Bool(false), Value::Bool(true), Value::int(1)] {
            let singleton = !matches!(source, Value::Integer(_));
            let output = arena.fresh(Expr::Apply { op: expr::PureOp::ToString, args: vec![source] }, Types::BYTES);
            assert_eq!(crate::value_join::stored_string(&arena, &output), singleton);
        }
        let copy = arena.fresh_copy(Value::text("a"));
        assert!(!crate::value_join::stored_string(&arena, &copy));
        let field = arena.fresh(Expr::Field(b"field".to_vec()), Types::OPTIONAL_BYTES);
        let tagged = arena.fresh(Expr::Encoded {
            value: field.clone(), encoding: expr::Encoding::Binary, request_input: true,
        }, Types::OPTIONAL_BYTES);
        assert!(crate::value_join::stored_string(&arena, &tagged));
        let retag = arena.fresh(Expr::Encoded {
            value: field, encoding: expr::Encoding::Binary, request_input: false,
        }, Types::OPTIONAL_BYTES);
        assert!(!crate::value_join::stored_string(&arena, &retag));
    }

    #[test]
    fn handled_marker_prevents_sharing_until_the_loop_has_exited() {
        use serde_json::json;
        let (mut entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMP", "args": [2]}),
            json!({"pc": 2, "op": "EXCEPT", "args": [2]}),
            json!({"pc": 3, "op": "LOADNIL", "args": [2]}),
            json!({"pc": 4, "op": "MOVE", "args": [2, 1]}),
            json!({"pc": 5, "op": "JMPIF", "args": [2, -6]}),
            json!({"pc": 6, "op": "RETNIL"}),
        ]);
        let frame = &mut entry.stack[0];
        Rc::make_mut(&mut frame.record).catch_handlers.push(crate::flow::Handler {
            kind: 0, begin: 0, end: 1, target: 2,
        });
        frame.flow = Rc::new(crate::flow::Flow::decode(&frame.record));
        for (target, expected) in [(4, 2), (6, 1)] {
            let mut plan = Plan::default();
            let mut cut = Boundary::capture(&entry, &plan, target, Kind::Graph, true).unwrap();
            for handled in [false, true] {
                let mut arm = entry.clone();
                arm.stack[0].pc = target;
                if handled { arm.stack[0].handled.insert(0); }
                cut.suspend(plan.push(Node::Response), arm);
            }
            let mut work = Vec::new();
            cut.resume(&mut plan, &mut work, &mut None);
            assert_eq!(work.len(), expected, "at pc {target}");
        }
    }

    #[test]
    fn only_dead_string_edits_created_inside_the_call_can_be_retired() {
        let (entry, _) = dispatch_caller();
        let before = entry.expressions.borrow_mut().fresh_copy(Value::text("caller"));
        let cut = Boundary::dispatch(&entry, &Plan::default(), None).unwrap();
        let mut arm = entry.clone();
        let scratch = arm.expressions.borrow_mut().fresh_copy(Value::text("input"));
        let version = arm.expressions.borrow_mut().fresh_copy(Value::text("edited"));
        arm.state.aliases.insert(before.clone(), version.clone());
        arm.state.aliases.insert(scratch.clone(), version.clone());

        // A live expression can read the old identity indirectly.
        let copy = arm.expressions.borrow_mut().fresh_copy(scratch.clone());
        arm.stack[0].registers[1] = copy;
        cut.retire_private_edits(&mut arm);
        assert_eq!(arm.state.aliases.get(&scratch), Some(&version));

        arm.stack[0].registers[1] = Value::Nil;
        arm.state.env.insert(Value::text("user.input"), scratch.clone());
        cut.retire_private_edits(&mut arm);
        assert_eq!(arm.state.aliases.get(&scratch), Some(&version));
        arm.state.env.remove(&Value::text("user.input"));
        cut.retire_private_edits(&mut arm);
        assert!(!arm.state.aliases.contains_key(&scratch));
        assert_eq!(arm.state.aliases.get(&before), Some(&version));
    }

    #[test]
    fn unobserved_copies_meet_before_the_move() {
        reference_meeting(serde_json::json!({"pc": 1, "op": "MOVE", "args": [2, 1]}), true);
    }

    #[test]
    fn different_references_can_meet_after_the_last_read() {
        reference_meeting(serde_json::json!({"pc": 1, "op": "ARRAY2", "args": [2, 1, 1]}), false);
    }

    fn reference_meeting(read: serde_json::Value, early: bool) {
        use serde_json::json;
        let (mut entry, _) = dispatch_caller_with_tail(vec![
            read,
            json!({"pc": 2, "op": "RETNIL"}),
        ]);
        let (left, state) = entry.state.allocate("Box", "Instance", Default::default(), vec![]);
        let (right, state) = state.allocate("Box", "Instance", Default::default(), vec![]);
        entry.state = state;
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        for object in [left.clone(), right.clone()] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = object;
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = Vec::new();
        let next = cut.resume(&mut plan, &mut work, &mut None);
        if early {
            assert!(next.is_none());
            assert_eq!(work.len(), 1);
            assert_eq!(work[0].1.stack[0].pc, 1);
            return;
        }
        let mut later = next.unwrap();
        assert_eq!(work.len(), 2);
        for (slot, mut arm) in work.drain(..) {
            assert_eq!(later.stop(&arm), Some(2));
            let value = arm.stack[0].registers[1].clone();
            arm.step().unwrap();
            assert_eq!(arm.state.object(&arm.stack[0].registers[2]).unwrap().data, [value]);
            assert!(later.arrived(&arm));
            later.suspend(slot, arm);
        }
        assert!(later.resume(&mut plan, &mut work, &mut None).is_none());
        assert_eq!(work.len(), 1);
        assert_eq!(work[0].1.stack[0].pc, 2);
    }

    #[test]
    fn short_circuit_meets_inside_the_iteration_before_a_shared_exit() {
        use serde_json::json;
        let (mut entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPIF", "args": [1, 1]}),
            json!({"pc": 2, "op": "JMP", "args": [3]}),
            json!({"pc": 3, "op": "LOADTRUE", "args": [2]}),
            json!({"pc": 4, "op": "JMPIF", "args": [2, 1]}),
            json!({"pc": 5, "op": "JMP", "args": [65530]}),
            json!({"pc": 6, "op": "RETNIL"}),
        ]);
        let frame = &entry.stack[0];
        assert_eq!(crate::block_flow::meeting(&frame.flow, 1, false), Some(6));
        entry.source_loop = Some(crate::source_while::Stop::with_latch(frame.frame.clone(), 5));
        let mut plan = Plan::default();
        let input = entry.expressions.borrow_mut().fresh(Expr::Field(b"flag".to_vec()), Types::OPTIONAL_BYTES);
        for flags in [[input.clone(), Value::Bool(true)], [Value::Bool(true), input]] {
            let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
            for flag in flags {
                let mut arm = entry.clone();
                arm.stack[0].pc = 1;
                arm.stack[0].registers[1] = flag;
                cut.suspend(plan.push(Node::Response), arm);
            }
            let mut work = Vec::new();
            let later = cut.resume(&mut plan, &mut work, &mut None).unwrap();
            assert_eq!(later.target, 3);
            assert_eq!(work.len(), 2);
            assert!(work.iter().any(|(_, arm)| later.arrived(arm)));
            assert!(work.iter().any(|(_, arm)| arm.stack[0].pc == 1));
        }
    }

    #[test]
    fn short_circuit_can_collect_direct_exits_before_resuming_the_caller() {
        use serde_json::json;
        let (mut entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPIF", "args": [1, 2]}),
            json!({"pc": 2, "op": "LOADTRUE", "args": [2]}),
            json!({"pc": 3, "op": "JMP", "args": [65532]}),
            json!({"pc": 4, "op": "RETNIL"}),
        ]);
        entry.source_loop = Some(crate::source_while::Stop::with_latch(entry.stack[0].frame.clone(), 3));
        let mut plan = Plan::default();
        let input = entry.expressions.borrow_mut().fresh(Expr::Field(b"flag".to_vec()), Types::OPTIONAL_BYTES);
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        for flag in [input, Value::Bool(true)] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = flag;
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = Vec::new();
        let later = cut.resume(&mut plan, &mut work, &mut None).unwrap();
        assert_eq!(later.target, 4);
        assert!(work.iter().any(|(_, arm)| later.arrived(arm)));
    }

    #[test]
    fn short_circuit_joins_the_known_edge_even_when_the_other_edge_returns() {
        use serde_json::json;
        let (entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPIF", "args": [1, 1]}),
            json!({"pc": 2, "op": "RETNIL"}),
            json!({"pc": 3, "op": "LOADTRUE", "args": [2]}),
            json!({"pc": 4, "op": "RETURN", "args": [2]}),
        ]);
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        let input = entry.expressions.borrow_mut().fresh(Expr::Field(b"flag".to_vec()), Types::OPTIONAL_BYTES);
        for flag in [input, Value::Bool(true)] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = flag;
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = Vec::new();
        let later = cut.resume(&mut plan, &mut work, &mut None).unwrap();
        assert_eq!(later.target, 3);
        assert_eq!(work.len(), 2);
        assert!(work.iter().any(|(_, arm)| later.arrived(arm)));
        assert!(work.iter().any(|(_, arm)| arm.stack[0].pc == 1));
    }

    #[test]
    fn a_loop_guard_can_join_before_a_send_and_again_after_it() {
        use serde_json::json;
        let (mut entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPNOT", "args": [1, 1]}),
            json!({"pc": 2, "op": "SEND0", "args": [2, 0]}),
            json!({"pc": 3, "op": "RETNIL"}),
        ]);
        entry.source_loop = Some(crate::source_while::Stop::with_latch(entry.stack[0].frame.clone(), 3));
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        let input = entry.expressions.borrow_mut().fresh(Expr::Field(b"flag".to_vec()), Types::OPTIONAL_BYTES);
        for flag in [input, Value::Bool(true)] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = flag;
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = vec![];
        let later = cut.resume(&mut plan, &mut work, &mut None).unwrap();
        assert_eq!(later.guard_arm(&work).unwrap().target(), 2);
        assert_eq!(later.target(), 3);
    }

    #[test]
    fn a_known_fallback_and_an_unknown_predicate_meet_after_the_fallback() {
        use serde_json::json;
        let (entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPIF", "args": [1, 1]}),
            json!({"pc": 2, "op": "HASH", "args": [1, 0]}),
            json!({"pc": 3, "op": "RETURN", "args": [1]}),
        ]);
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        let input = entry.expressions.borrow_mut().fresh(Expr::Field(b"field".to_vec()), Types::OPTIONAL_BYTES);
        for flag in [input, Value::Nil] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = flag;
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = vec![];
        let later = cut.resume(&mut plan, &mut work, &mut None).unwrap();
        assert_eq!(later.target, 3);
        assert_eq!(work.len(), 2);
    }

    #[test]
    fn individually_known_successors_meet_again_in_the_same_activation() {
        use serde_json::json;
        let (entry, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPIF", "args": [1, 2]}),
            json!({"pc": 2, "op": "LOADTRUE", "args": [2]}),
            json!({"pc": 3, "op": "JMP", "args": [1]}),
            json!({"pc": 4, "op": "LOADFALSE", "args": [2]}),
            json!({"pc": 5, "op": "RETNIL"}),
        ]);
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, None).unwrap();
        for flag in [false, true] {
            let mut arm = entry.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = Value::Bool(flag);
            cut.suspend(plan.push(Node::Response), arm);
        }
        let mut work = Vec::new();
        let mut later = cut.resume(&mut plan, &mut work, &mut None).unwrap();
        assert_eq!(work.len(), 2);
        for (slot, mut arm) in work.drain(..) {
            let branch = arm.stack[0].pc;
            assert!(matches!(branch, 2 | 4));
            assert_eq!(later.stop(&arm), Some(5));
            arm.step().unwrap();
            if branch == 2 { arm.step().unwrap(); }
            assert!(later.arrived(&arm));
            assert_eq!(arm.stack[0].registers[2], Value::Bool(branch == 2));
            later.suspend(slot, arm);
        }
        assert!(later.resume(&mut plan, &mut work, &mut None).is_none());
        assert_eq!(work.len(), 1);
    }

    #[test]
    fn pending_cut_only_limits_transfers_that_can_still_reach_it_from_below() {
        use serde_json::json;
        let (mut machine, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "RETNIL"}), json!({"pc": 2, "op": "RETTRUE"}),
        ]);
        let boundary = Boundary::dispatch(&machine, &Plan::default(), None).unwrap();
        assert_eq!(boundary.stop(&machine), Some(1));
        machine.stack[0].pc = 2;
        assert_eq!(boundary.stop(&machine), None);
        assert!(!boundary.arrived(&machine));
        machine.stack[0].pc = 1;
        assert!(boundary.arrived(&machine));
    }

    #[test]
    fn both_writes_reach_one_continuation_with_a_present_key() {
        use crate::hash_read_facts::Key;
        let (machine, _) = dispatch_caller();
        let mut plan = Plan::default();
        plan.expressions = machine.expressions.clone();
        let literal = Value::text("message");
        let key = Key::new(&machine.expressions.borrow(), &literal);
        let hash = machine.expressions.borrow_mut().fresh(
            Expr::CollectionSlot { event: 0, values: None }, Types::HASH);
        let mut boundary = Boundary::dispatch(&machine, &plan, None).unwrap();
        for value in [Value::text("first"), Value::int(2)] {
            let mut arm = machine.clone();
            arm.stack[0].pc = 1;
            let pair = plan.expressions.borrow_mut().fresh(
                Expr::ArrayLiteral { items: vec![literal.clone(), value.clone()] }, Types::ARRAY);
            let action = Action::Write { hash: hash.clone(), pair, current_key: None, allocations: vec![] };
            let exit = NodeId(plan.nodes.len() as u32 + 1);
            plan.push(Node::IteratorHash { action: action.into(), next: exit });
            assert_eq!(plan.push(Node::Response), exit);
            arm.iterator_hash_reads.edit(hash.clone(), key.clone(), value, true);
            boundary.suspend(exit, arm);
        }
        let mut continuations = Vec::new();
        boundary.resume(&mut plan, &mut continuations, &mut None);
        assert_eq!(continuations.len(), 1);
        let facts = &continuations[0].1.iterator_hash_reads;
        assert_eq!(facts.get(&hash, &key, true), Some(&Value::Bool(true)));
        assert_eq!(facts.get(&hash, &key, false), None);
        assert_eq!(facts.postcondition(&hash, &key), Some(Types::BYTES.union(Types::INT)));
    }

    #[test]
    fn a_guard_and_a_default_write_prove_the_type_of_the_next_lookup() {
        use crate::hash_read_facts::Key;
        let (mut machine, _) = dispatch_caller();
        let literal = Value::text("header");
        let (hash, value, pair, key) = {
            let mut arena = machine.expressions.borrow_mut();
            let hash = arena.fresh(Expr::CollectionSlot { event: 0, values: None }, Types::HASH);
            let value = arena.fresh(Expr::HashReadSlot {
                event: 1, types: Types::OPTIONAL_BYTES, encoding: None,
                environment_string: false, owned_string: false,
            }, Types::OPTIONAL_BYTES);
            let key = Key::new(&arena, &literal);
            let pair = arena.fresh(Expr::ArrayLiteral { items: vec![literal, Value::text("default")] }, Types::ARRAY);
            (hash, value, pair, key)
        };
        machine.iterator_hash_reads.observe(hash.clone(), key.clone(), false, value.clone());
        let mut plan = Plan::default();
        plan.expressions = machine.expressions.clone();
        let mut boundary = Boundary::dispatch(&machine, &plan, None).unwrap();
        let mut present = machine.clone();
        let test = crate::symbolic::condition(&present, &value, false);
        crate::symbolic::refine(&mut present, &value, &test, false, true);
        present.stack[0].pc = 1;
        boundary.suspend(plan.push(Node::Response), present);

        let mut absent = machine;
        crate::symbolic::refine(&mut absent, &value, &test, false, false);
        absent.stack[0].pc = 1;
        absent.iterator_hash_reads.edit(hash.clone(), key.clone(), Value::text("default"), true);
        let exit = NodeId(plan.nodes.len() as u32 + 1);
        plan.push(Node::IteratorHash {
            action: Action::Write { hash: hash.clone(), pair, current_key: None, allocations: vec![] }.into(),
            next: exit,
        });
        assert_eq!(plan.push(Node::Response), exit);
        boundary.suspend(exit, absent);

        let mut continuations = Vec::new();
        boundary.resume(&mut plan, &mut continuations, &mut None);
        assert_eq!(continuations.len(), 1);
        let facts = &continuations[0].1.iterator_hash_reads;
        assert_eq!(facts.get(&hash, &key, false), None);
        assert_eq!(facts.get(&hash, &key, true), None);
        assert_eq!(facts.postcondition(&hash, &key), Some(Types::BYTES));
    }

    #[test]
    fn ordered_writes_preserve_only_dominating_immutable_predicates() {
        let (mut machine, _) = dispatch_caller();
        let (request, changed) = {
            let mut arena = machine.expressions.borrow_mut();
            let field = arena.fresh(Expr::Field(b"HTTP_X_FLAG".to_vec()), Types::OPTIONAL_BYTES);
            let request = arena.apply(expr::PureOp::IsNil, vec![field], Types::BOOL);
            let hash = arena.fresh(Expr::CollectionSlot { event: 2, values: None }, Types::HASH);
            let changed = arena.fresh(Expr::HashLookup {
                hash, key: Value::text("key"), contains: true,
            }, Types::BOOL);
            (request, changed)
        };
        machine.state.assume(request.clone(), true);
        machine.state.assume(changed.clone(), true);
        let boundary = Boundary::dispatch(&machine, &Plan::default(), None).unwrap();
        machine.stack[0].pc = 1;
        let projected = boundary.project(&machine, JoinEffects::Writes, &Default::default(),
            &mut Default::default()).unwrap();
        assert_eq!(projected.state.assumptions.get(&request), Some(&Value::Bool(true)));
        assert_eq!(projected.state.assumptions.get(&changed), None);
        machine.state.assumptions.remove(&request);
        let projected = boundary.project(&machine, JoinEffects::Writes, &Default::default(),
            &mut Default::default()).unwrap();
        assert_eq!(projected.state.assumptions.get(&request), None);
    }

    #[test]
    fn retains_path_facts_at_a_known_branch() {
        use serde_json::json;
        let (machine, attempts) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "JMPIF", "args": [1, 1]}),
            json!({"pc": 2, "op": "RETNIL"}),
            json!({"pc": 3, "op": "RETTRUE"}),
        ]);
        let test = machine.expressions.borrow_mut().fresh(Expr::Field(b"X".to_vec()), Types::BOOL);
        let mut plan = Plan::default();
        plan.expressions = machine.expressions.clone();
        let mut boundary = Boundary::dispatch(&machine, &plan, None).unwrap();
        for outcome in [Some(true), Some(false), None] {
            let mut arm = machine.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = test.clone();
            if let Some(outcome) = outcome {
                arm.state.assume(test.clone(), outcome);
            }
            boundary.suspend(plan.push(Node::Response), arm);
        }
        let mut work = Vec::new();
        boundary.resume(&mut plan, &mut work, &mut None);
        assert_eq!(attempts.get(), 0);
        let mut outcomes = work.iter().map(|(_, arm)| {
            (arm.stack[0].pc, arm.resolve(&arm.stack[0].registers[1]).truth_known())
        }).collect::<Vec<_>>();
        outcomes.sort_unstable();
        assert_eq!(outcomes, [(1, None), (2, Some(false)), (3, Some(true))]);
    }

    #[test]
    fn joins_captured_scalars_after_ordered_mutations() {
        let (machine, attempts) = dispatch_caller();
        let mut plan = Plan::default();
        plan.expressions = machine.expressions.clone();
        let (event, array, test) = {
            let mut arena = machine.expressions.borrow_mut();
            let event = arena.nodes.len() as u32;
            let array = arena.fresh(Expr::CollectionSlot { event, values: Some(Types::INT) }, Types::ARRAY);
            let field = arena.intern(Expr::Field(b"X".to_vec()), Types::OPTIONAL_BYTES);
            let test = arena.apply(expr::PureOp::IsNil, vec![field], Types::BOOL);
            (event, array, test)
        };
        plan.root = Some(plan.push(Node::IteratorHash {
            action: (Action::FreshCollection { allocations: vec![
                Allocation::Array { event, items: vec![], frozen: false },
            ]}).into(),
            next: NodeId(1),
        }));
        let branch = plan.push(Node::Response);
        let mut boundary = Boundary::dispatch(&machine, &plan, None).unwrap();
        let mut arms = Vec::new();
        for read_first in [true, false] {
            let mut arm = machine.clone();
            let (event, value) = {
                let mut arena = machine.expressions.borrow_mut();
                let event = arena.nodes.len() as u32;
                let value = arena.fresh(Expr::HashReadSlot {
                    event, types: Types::BOOL, encoding: None, environment_string: false, owned_string: false,
                }, Types::BOOL);
                (event, value)
            };
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = value;
            let read = Action::Count { event, hash: array.clone(), empty: true };
            let write = Action::PushArray { array: array.clone(), items: vec![Value::int(1)], allocations: vec![] };
            let (first, second) = if read_first { (read, write) } else { (write, read) };
            let start = plan.nodes.len() as u32;
            arms.push(plan.push(Node::IteratorHash { action: (first).into(), next: NodeId(start + 1) }));
            plan.push(Node::IteratorHash { action: (second).into(), next: NodeId(start + 2) });
            let exit = plan.push(Node::Response);
            boundary.suspend(exit, arm);
        }
        plan.nodes[branch.0 as usize] = Node::Branch { test, yes: arms[0], no: arms[1] };
        let mut work = Vec::new();
        boundary.resume(&mut plan, &mut work, &mut None);
        assert_eq!(attempts.get(), 1);
        assert_eq!(work.len(), 1);
        let (result, continuation) = work.pop().unwrap();
        let status = machine.expressions.borrow_mut().select(
            continuation.stack[0].registers[1].clone(), Value::int(201), Value::int(202),
        ).unwrap();
        let app = Application {
            plan, source_records: 0, nested_shared_arrays: false,
            regexp_definitions: None,
            responses: [(result.0 as usize, Some(Response {
                status, headers: ResponseHeaders::Fields(vec![]), body: ResponseBody::Chunks(vec![]),
            }))].into_iter().collect(),
        };
        let wasm = crate::wasm::emit(&app).unwrap().wasm;
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            std::fs::write(std::path::Path::new(&directory).join("value-after-write.wasm"), wasm).unwrap();
        }
    }

    #[test]
    fn carries_the_original_array_on_each_effectful_edge() {
        let (machine, attempts) = dispatch_caller();
        let mut plan = Plan::default();
        plan.expressions = machine.expressions.clone();
        let mut boundary = Boundary::dispatch(&machine, &plan, None).unwrap();
        let mut arrivals = Vec::new();
        for item in [Value::int(7), Value::int(9)] {
            let mut arena = machine.expressions.borrow_mut();
            let event = arena.nodes.len() as u32;
            let array = arena.fresh(Expr::CollectionSlot { event, values: Some(Types::INT) }, Types::ARRAY);
            arena.set_heap_regions(&array, crate::heap_regions::Regions::shared(Types::INT, Types(0)));
            drop(arena);
            let mut arm = machine.clone();
            arm.stack[0].pc = 1;
            arm.stack[0].registers[1] = array.clone();
            let next = plan.push(Node::Response);
            plan.push(Node::IteratorHash {
                action: (Action::PushArray { array: array.clone(), items: vec![item], allocations: vec![] }).into(),
                next,
            });
            boundary.suspend(next, arm);
            arrivals.push((next, array));
        }
        let mut work = Vec::new();
        boundary.resume(&mut plan, &mut work, &mut None);
        assert_eq!(attempts.get(), 1);
        let [(continuation, _)] = work.as_slice() else { panic!("one continuation expected") };
        for (edge, array) in arrivals {
            let Node::IteratorHash { action, next } = &plan.nodes[edge.0 as usize] else {
                panic!("reference must cross the edge once")
            };
            let Action::HandlerValues { values, .. } = action.as_ref() else { unreachable!() };
            assert_eq!((values.as_slice(), next), (std::slice::from_ref(&array), continuation));
        }
    }
}
