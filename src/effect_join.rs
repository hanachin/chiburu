//! Resume a common source continuation after its incoming effects have run.
use crate::{
    analysis_profile::Profile,
    effect_properties::JoinEffects,
    expr::{self, Expr, Expressions, Types},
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

struct RackArrival {
    fields: Vec<(Value, Value)>,
    binding: Option<(Value, Value)>,
    saved_keys: Vec<(Value, Value)>,
}

pub(crate) struct Boundary {
    pub(crate) floor: usize,
    pub(crate) handlers: crate::handler_flow::Queue,
    site: (u64, usize),
    depth: usize,
    frame: std::rc::Rc<()>,
    target: usize,
    dispatch: bool,
    extended: bool,
    extended_joins: Option<std::rc::Rc<std::cell::Cell<usize>>>,
    first_node: usize,
    first_expression: usize,
    state: State,
    materializations: Option<crate::return_region::Materializations>,
    inherited_arrays: crate::array_facts::Facts,
    inherited_hashes: crate::hash_read_facts::Facts,
    headers: Option<Value>,
    frame_options: Option<Value>,
    arrivals: Vec<(NodeId, Machine)>,
    compact_exhausted: bool,
    pub(crate) trial_inputs: Option<usize>,
}

impl Boundary {
    pub(crate) fn new(m: &Machine, plan: &Plan, floor: usize, stop: Option<usize>) -> Option<Self> {
        let frame = m.stack.last()?;
        if !m.rack_resources
            || (m.array_callback_depth != 0
                && !(m.array_callback_depth == 1 && m.native_frame.is_some() && m.iterator_return.is_none()))
        {
            return None;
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
        )?;
        let extended_joins = m.native_admission.borrow().extended_continuation_joins.clone();
        if !has_call && (stop == Some(target) || extended_joins.is_none()) {
            return None;
        }
        // The CFG proves an unchanged protection context across the region.
        // Liveness also retains locals captured by child blocks and handlers.
        m.register_liveness(frame)?;
        let headers = (m.array_callback_depth == 0)
            .then(|| crate::rack_native::continuation_headers(m, target)).flatten();
        let frame_options = headers.as_ref().and_then(|_| crate::rack_native::frame_options_receiver(m));
        Some(Self {
            floor,
            handlers: Default::default(),
            site: (frame.record.id, frame.pc),
            depth: m.stack.len(),
            frame: frame.identity.clone(),
            target,
            dispatch: false,
            extended: !has_call,
            extended_joins,
            first_node: plan.nodes.len(),
            first_expression: m.expressions.borrow().nodes.len(),
            state: m.state.clone(),
            materializations: m.region_materializations.clone(),
            inherited_arrays: m.array_facts.clone(),
            inherited_hashes: m.iterator_hash_reads.clone(),
            headers,
            frame_options,
            arrivals: Vec::new(),
            compact_exhausted: false,
            trial_inputs: None,
        })
    }

    /// Run the existing join proofs at a later point of the same activation.
    /// Only the diagnostic experiment asks for this additional queue boundary.
    pub(crate) fn trial(m: &Machine, plan: &Plan, floor: usize, stop: Option<usize>, target: usize) -> Option<Self> {
        let f = m.stack.last()?;
        if target <= f.pc || target >= f.record.instructions.len() || stop.is_some_and(|s| target >= s)
            || !f.record.catch_handlers.is_empty()
            || f.flow.normal[f.pc..target].iter().enumerate().any(|(i, edges)|
                edges.iter().any(|next| *next <= f.pc+i))
        { return None; }
        let mut b = Self::dispatch(m, plan, floor, stop)?;
        b.target = target;
        b.trial_inputs = Some(0);
        Some(b)
    }

    /// Hold the successful exits of one send at its successor. Unwinding is
    /// still handled by the owner of the rescue or ensure.
    pub(crate) fn dispatch(m: &Machine, plan: &Plan, floor: usize, stop: Option<usize>) -> Option<Self> {
        let frame = m.stack.last()?;
        let instruction = frame.record.instructions.get(frame.pc)?;
        let target = frame.pc + 1;
        if !m.rack_resources
            || (m.array_callback_depth != 0
                && !(m.array_callback_depth == 1 && m.native_frame.is_some() && m.iterator_return.is_none()))
            || !matches!(instruction.op, Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero
                | Opcode::SendBlock | Opcode::SendSelfBlock)
            || instruction.args.get(2).is_some_and(|encoded| *encoded >= 16)
            || !frame.flow.valid
            || !frame.flow.context_known
            || target >= frame.record.instructions.len()
            || stop.is_some_and(|stop| target >= stop)
            || frame.flow.protection[frame.pc] != frame.flow.protection[target]
        {
            return None;
        }
        m.register_liveness(frame)?;
        Some(Self {
            floor,
            handlers: Default::default(),
            site: (frame.record.id, frame.pc),
            depth: m.stack.len(),
            frame: frame.identity.clone(),
            target,
            dispatch: true,
            extended: false,
            extended_joins: m.native_admission.borrow().extended_continuation_joins.clone(),
            first_node: plan.nodes.len(),
            first_expression: m.expressions.borrow().nodes.len(),
            state: m.state.clone(),
            materializations: m.region_materializations.clone(),
            inherited_arrays: m.array_facts.clone(),
            inherited_hashes: m.iterator_hash_reads.clone(),
            headers: None,
            frame_options: None,
            arrivals: Vec::new(),
            compact_exhausted: false,
            trial_inputs: None,
        })
    }

    /// Share a source continuation after a call with runtime references
    /// or a callback owned by the current frame.
    pub(crate) fn for_call(
        m: &Machine, call: &crate::machine::Call, plan: &Plan, floor: usize,
        stop: Option<usize>,
    ) -> Option<Self> {
        if !call.keywords.is_empty() {
            return None;
        }
        m.native_admission.borrow().extended_continuation_joins.as_ref()?;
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
            || !std::iter::once(&call.receiver).chain(&call.args).any(is_runtime_reference))
        {
            return None;
        }
        let mut boundary = Self::dispatch(m, plan, floor, stop)?;
        boundary.extended = true;
        Some(boundary)
    }

    /// Keep a bounded set of incoming versions for one activation. Once the
    /// set fills, try the existing liveness, store and edge-assignment proofs
    /// before specializing the next conditional. Incompatible paths stay live.
    pub(crate) fn compact(&mut self, policy: BlockVersions, plan: &mut Plan, profile: &mut Option<Profile>) {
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
        let limit = if self.dispatch && self.extended { DISPATCH_ARRIVAL_LIMIT } else { ARRIVAL_LIMIT };
        self.arrivals.len() < limit
            && self.stop(m).is_some_and(|target| m.stack.last().unwrap().pc == target)
    }

    pub(crate) fn for_catch(m: &Machine, plan: &Plan, floor: usize, stop: Option<usize>) -> Option<Self> {
        m.native_admission.borrow().extended_continuation_joins.as_ref()?;
        let mut boundary = Self::dispatch(m, plan, floor, stop)?;
        boundary.extended = true;
        Some(boundary)
    }

    pub(crate) fn covers_rack_arrivals(&self, inner: &Self) -> bool {
        if self.depth != inner.depth || !std::rc::Rc::ptr_eq(&self.frame, &inner.frame)
            || self.target != inner.target || self.headers != inner.headers
            || self.frame_options != inner.frame_options
        {
            return false;
        }
        self.headers.as_ref().and_then(|header| header.local().ok()).is_some_and(|id| {
            let hash = self.state.runtime_hashes.get(&id);
            hash.is_some() && hash == inner.state.runtime_hashes.get(&id)
        })
    }

    pub(crate) fn stop(&self, m: &Machine) -> Option<usize> {
        (m.stack.len() == self.depth
            && m.stack.last().is_some_and(|frame| {
                // An unwind can resume beyond this cut while siblings still
                // await it. Only a cut ahead can limit a forward transfer.
                frame.pc <= self.target && std::rc::Rc::ptr_eq(&frame.identity, &self.frame)
            }))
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

    pub(crate) fn resume(
        mut self,
        plan: &mut Plan,
        work: &mut Vec<(NodeId, Machine)>,
        profile: &mut Option<Profile>,
    ) {
        if self.arrivals.len() > 1 && self.headers.is_none() {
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
        if self.share_response_headers(plan, work, profile) {
            self.record_extended_join(false);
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
                self.share_caller_state(plan, work, profile, &hashes, kind, compact);
            }
        } else if compact {
            if let Some(profile) = profile { profile.version_reason(self.site, self.target, "unsupported_effect"); }
        }
        let mut resumed: Vec<Arrival> = Vec::new();
        let mut scan = crate::reference_scan::Scan::default();
        for (slot, machine) in std::mem::take(&mut self.arrivals) {
            let Some(mut shared) = effects.and_then(|effects| self.project(&machine, effects, &hashes, &mut scan)) else {
                resumed.push(Arrival { edges: vec![slot], original: machine, projected: None });
                continue;
            };
            let all_prior = shared.stack.last().unwrap().registers.iter().all(|value| self.prior(value));
            let group = all_prior.then(|| resumed.iter_mut().find(|arrival| {
                arrival.projected.as_ref().is_some_and(|prior| {
                    shared.same_forward_continuation(prior) && shared.state == prior.state
                })
            })).flatten();
            if let Some(group) = group {
                crate::handler_flow::merge_visits(&mut shared, group.projected.as_ref().unwrap());
                group.original.state.next_id = group.original.state.next_id.max(machine.state.next_id);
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

    /// Paths with ordered effects can still have the same caller-visible
    /// store. Abstract the incoming scalar values at their common successor.
    fn share_caller_state(
        &mut self, plan: &mut Plan, work: &mut Vec<(NodeId, Machine)>, profile: &mut Option<Profile>,
        hashes: &crate::hash_read_facts::Facts, kind: JoinEffects, compact: bool,
    ) {
        if self.arrivals.len() < 2 { return; }
        let mut scan = crate::reference_scan::Scan::default();
        let mut groups: Vec<Vec<(usize, Machine)>> = Vec::new();
        for (index, (_, arm)) in self.arrivals.iter().enumerate() {
            let mut m = match self.caller_exit(arm, hashes, &mut scan, compact, &plan.nodes[self.first_node..]) {
                Ok(m) => m,
                Err(reason) => {
                    if compact {
                        if let Some(profile) = profile { profile.version_reason(self.site, self.target, reason); }
                    }
                    continue;
                }
            };
            m.state.escaped_bytes = self.state.escaped_bytes.clone();
            if let Some(group) = groups.iter_mut().find(|group| {
                let first = &group[0].1;
                m.active_enumerators == first.active_enumerators && m.same_value_continuation(first)
                    && crate::value_join::same_shape(first, &m, false)
            }) {
                group.push((index, m));
            } else {
                groups.push(vec![(index, m)]);
            }
        }
        let mut shared = vec![false; self.arrivals.len()];
        for group in groups.into_iter().filter(|group| group.len() > 1) {
            let machines: Vec<_> = group.iter().map(|(_, m)| m).collect();
            let edges: Vec<_> = group.iter().map(|(i, _)| &self.arrivals[*i].1).collect();
            // Preserve the ordinary readonly join when it already accepts the
            // incoming shapes. It needs no speculative representation retry.
            if kind == JoinEffects::Readonly {
                let mut ordinary = edges.iter().map(|arm| self.project(arm, kind, hashes, &mut scan));
                if let Some(Some(first)) = ordinary.next() {
                    if ordinary.all(|arm| arm.is_some_and(|arm| arm.same_value_continuation(&first)
                        && crate::value_join::same_shape(&first, &arm, false))) { continue; }
                }
            }
            let first = machines[0];
            let same = first.stack.last().unwrap().registers.iter().all(|v| self.prior(v))
                && machines[1..].iter().all(|m| first.same_forward_continuation(m) && first.state == m.state);
            let (mut joined, actions) = if same {
                (first.clone(), None)
            } else if self.extended_joins.is_some() {
                let Some((m, actions, _)) =
                    crate::value_join::merge(&machines, &edges, self.first_expression, false)
                else { continue };
                self.record_extended_join(true);
                (m, Some(actions))
            } else {
                continue;
            };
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
            joined.flush().expect("shared caller frame");
            let reason = if same { "joined_caller_state" } else { "joined_caller_values" };
            plan.continuation_boundary_diagnostics.record(self.site, Status::Joined, reason, &[self.target]);
            if let Some(profile) = profile { profile.join(self.site, reason, 0); }
            work.push((target, joined));
        }
        let mut indices = shared.into_iter();
        self.arrivals.retain(|_| !indices.next().unwrap());
    }

    fn caller_exit(
        &self, arm: &Machine, hashes: &crate::hash_read_facts::Facts,
        scan: &mut crate::reference_scan::Scan, compact: bool, nodes: &[Node],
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
        // Outside an outlined method there is no materialization log. A saved
        // collection still in its initialized state is only a cache if its
        // local identity disappears when we project the caller's roots.
        let unused: Vec<_> = m.state.aliases.iter().filter_map(|(key, value)| {
            let (Value::Saved(id), Value::Local(local)) = (key, value) else { return None };
            (!self.state.aliases.contains_key(key) && !self.state.heap.contains_key(local)
                && !m.state.runtime_hashes.contains_key(local) && !m.state.runtime_arrays.contains_key(local)
                && arm.saved_unchanged(*id)).then(|| key.clone())
        }).collect();
        for key in unused { m.state.aliases.remove(&key); }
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
            && m.state.captures.len() > base.captures.len()
        {
            if let Some(state) = self.discard_restored_captures(&m, &base, &arena, nodes, scan) {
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
        base.escaped_bytes = projected.escaped_bytes.clone();
        if !crate::value_join::compatible_store(&base, &projected) {
            // Siblings may make the same caller-visible change. Admit this
            // post-state only when all surviving identities already dominate
            // the cut. The group must still pass the peer store/alias proof.
            if !compact || !self.prior_state(&arena, &projected) {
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
        m.state = projected;
        Ok(m)
    }

    fn discard_restored_captures(
        &self, machine: &Machine, entry: &State, arena: &Expressions, nodes: &[Node],
        scan: &mut crate::reference_scan::Scan,
    ) -> Option<State> {
        // Drop restored lexical slots only if their initial values are intact
        // and no continuation root retains the restored frame.
        let mut state = machine.state.clone();
        crate::capture::discard_restored(&machine.world, entry, &mut state).ok()?;
        let roots = crate::handler_flow::continuation_roots(machine);
        state = state.project_with(&roots, entry, false, scan);
        if machine.state.captures.iter().any(|(saved, frame)| !entry.captures.contains_key(saved)
            && state.heap.contains_key(frame))
            || state.capture_slots.values().any(|cell| !state.capture_cells.contains_key(cell))
        {
            return None;
        }
        let functions = machine.recursive_methods.try_borrow().ok()?;
        let fresh: Vec<_> = state.aliases.iter().filter_map(|(saved, value)| {
            let (Value::Saved(id), Value::Dynamic { id: allocation, types: Types::BYTES }) = (saved, value)
                else { return None };
            (!entry.aliases.contains_key(saved) && (allocation.0 as usize) >= self.first_expression)
                .then_some((*id, *allocation, value.clone()))
        }).collect();
        for (saved, allocation, value) in fresh {
            let object = machine.world.objects.get(&saved)?;
            if object["kind"] != "String" || object["frozen"] != false
                || object["string_mode"].as_str().unwrap_or("utf8") != "utf8"
                || !arena.saved_strings.contains(&allocation)
            {
                continue;
            }
            let Expr::Copy { value: Value::Bytes(bytes) } = &arena.nodes[allocation.0 as usize] else { continue };
            if crate::value::unhex(object["bytes"].as_str()?).ok().as_ref() != Some(bytes.as_ref())
            {
                continue;
            }
            // The alias can be reconstructed from the snapshot on first
            // use after the cut. Check effects as well as live values, since
            // externally retained IR values do not appear in the store.
            let mut proof = crate::native_string_use::Proof::new(arena, allocation);
            if nodes.iter().any(|node| proof.node(node, &functions.functions, false).is_err())
                || roots.iter().any(|value| proof.contains(value))
                || state.frozen_bytes.iter().any(|value| proof.contains(value))
            {
                continue;
            }
            let key = Value::Saved(saved);
            state.aliases.remove(&key);
            if proof.retained_by_state(&state, true) {
                state.aliases.insert(key, value);
            }
        }
        Some(state)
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

    fn share_response_headers(
        &self, plan: &mut Plan, work: &mut Vec<(NodeId, Machine)>, profile: &mut Option<Profile>,
    ) -> bool {
        let Some(headers) = &self.headers else { return false };
        if self.arrivals.len() < 2 {
            return false;
        }
        if let Some(hash) = headers.local().ok().and_then(|id| self.state.runtime_hashes.get(&id)) {
            return self.share_runtime_headers(plan, work, profile, hash);
        }
        if crate::effect_properties::join_effects(&plan.nodes[self.first_node..]) != Some(JoinEffects::Readonly) {
            return false;
        }
        let (mut common, mut incoming, id) = match self.response_arrivals(headers) {
            Ok(joined) => joined,
            Err(reason) => {
                plan.continuation_boundary_diagnostics.record(
                    self.site, Status::KeepSeparate, reason, &[self.target],
                );
                if let Some(profile) = profile {
                    profile.join(self.site, reason, 0);
                }
                return false;
            }
        };
        Self::bind_saved_header_keys(&mut common, &mut incoming);
        let (event, shared, binding) = {
            let mut arena = common.expressions.borrow_mut();
            let event = arena.nodes.len() as u32;
            let mut field = |field, types| arena.fresh(Expr::HandlerValue {
                event, field, encoding: None, modes: None, element: None,
                joined_string: false, shared_heap_read: false,
            }, types);
            let shared = field(0, Types::HASH);
            let binding = self.frame_options.as_ref().map(|receiver| {
                (receiver, field(1, Types::OPTIONAL_BYTES), field(2, Types::BOOL))
            });
            (event, shared, binding)
        };
        if let Some((receiver, value, present)) = binding {
            common.expressions.borrow_mut().note_string_escape(&value);
            common.state.escaped_bytes.insert(value.clone());
            let slot = crate::instance_projection::slot(value, present).unwrap();
            common.state.world_ivars.entry(receiver.clone()).or_default()
                .insert(crate::rack_native::FRAME_OPTIONS.into(), slot);
        }
        common.state.runtime_hashes.insert(id, shared.clone());
        common.iterator_hash_reads.clear();
        crate::rack_native::common_header_reads(&mut common, &shared, incoming.iter().map(|arm| arm.fields.as_slice()));
        let assignments: Vec<_> = incoming.iter().map(|_| plan.push(Node::Response)).collect();
        let target = plan.push(Node::Response);
        for (((edge, _), arrival), assign) in self.arrivals.iter().zip(incoming).zip(assignments) {
            let (value, allocation) = crate::runtime_hashes::response_headers(&mut common, arrival.fields);
            let mut values = vec![value];
            if let Some((value, present)) = arrival.binding {
                values.extend([value, present]);
            }
            plan.nodes[assign.0 as usize] = Node::IteratorHash {
                action: (crate::runtime_hashes::Action::HandlerValues { event, values }).into(),
                next: target,
            };
            plan.nodes[edge.0 as usize] = Node::IteratorHash {
                action: (crate::runtime_hashes::Action::FreshCollection { allocations: vec![allocation] }).into(),
                next: assign,
            };
        }
        common.flush().expect("joined response continuation frame");
        plan.continuation_boundary_diagnostics.record(
            self.site, Status::Joined, "shared_rack_headers", &[self.target],
        );
        if let Some(profile) = profile {
            profile.join(self.site, "shared_rack_headers", 0);
        }
        work.push((target, common));
        true
    }

    fn share_runtime_headers(
        &self, plan: &mut Plan, work: &mut Vec<(NodeId, Machine)>, profile: &mut Option<Profile>,
        hash: &Value,
    ) -> bool {
        use crate::runtime_hashes::Action;
        let mut has_write = false;
        for node in &plan.nodes[self.first_node..] {
            if let Some(Action::Write { hash: written, allocations, .. }) = node.hash_operation() {
                if written != hash || !allocations.is_empty() {
                    return false;
                }
                has_write = true;
            } else if crate::effect_properties::join_effects(std::slice::from_ref(node)) != Some(JoinEffects::Readonly) {
                return false;
            }
        }
        if !has_write {
            return false;
        }
        let Some((mut common, mut incoming)) = self.runtime_arrivals() else { return false };
        self.include_joined_read_types(&mut common.iterator_hash_reads);
        Self::bind_saved_header_keys(&mut common, &mut incoming);
        let binding_event = self.frame_options.as_ref().map(|receiver| {
            let mut arena = common.expressions.borrow_mut();
            let event = arena.nodes.len() as u32;
            let mut field = |field, types| arena.fresh(Expr::HandlerValue {
                event, field, encoding: None, modes: None, element: None,
                joined_string: false, shared_heap_read: false,
            }, types);
            let value = field(0, Types::OPTIONAL_BYTES);
            let present = field(1, Types::BOOL);
            drop(arena);
            crate::runtime_hashes::mark_escape(&mut common, &value);
            let slot = crate::instance_projection::slot(value, present).expect("dynamic ivar presence");
            common.state.world_ivars.entry(receiver.clone()).or_default()
                .insert(crate::rack_native::FRAME_OPTIONS.into(), slot);
            event
        });
        let target = plan.push(Node::Response);
        for ((edge, _), arm) in self.arrivals.iter().zip(incoming) {
            plan.nodes[edge.0 as usize] = match binding_event {
                Some(event) => {
                    let (value, present) = arm.binding.expect("incoming frame options");
                    Node::IteratorHash {
                        action: (Action::HandlerValues { event, values: vec![value, present] }).into(),
                        next: target,
                    }
                }
                None => Node::Jump(target),
            };
        }
        common.flush().expect("joined runtime response continuation frame");
        let reason = "shared_runtime_rack_headers";
        plan.continuation_boundary_diagnostics.record(self.site, Status::Joined, reason, &[self.target]);
        if let Some(profile) = profile {
            profile.join(self.site, reason, 0);
        }
        work.push((target, common));
        true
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

    fn runtime_arrivals(&self) -> Option<(Machine, Vec<RackArrival>)> {
        let mut common: Option<Machine> = None;
        let mut incoming = Vec::with_capacity(self.arrivals.len());
        let mut escapes = self.state.escaped_bytes.clone();
        let mut scan = crate::reference_scan::Scan::default();
        for (_, machine) in &self.arrivals {
            let mut normalized = machine.clone();
            let binding = if let Some(receiver) = &self.frame_options {
                Some(crate::rack_native::restore_frame_options(&self.state, &mut normalized, receiver)?)
            } else {
                None
            };
            let saved_keys = self.restore_saved_header_keys(&mut normalized, |m, value| {
                matches!(m.expressions.borrow().literal_bytes(value).as_deref(),
                    Some(b"x-frame-options" | b"x-xss-protection" | b"x-content-type-options"))
            });
            // Runtime writes have already captured the actual String references.
            // Preserve the union of escaped identities but discard path-local
            // observations of the Hash after a possible write.
            escapes.extend(normalized.state.escaped_bytes.iter().cloned());
            normalized.state.escaped_bytes = self.state.escaped_bytes.clone();
            normalized.iterator_hash_reads.forget_values();
            normalized.forget_array_reads();
            let mut projected = self.project(&normalized, JoinEffects::Readonly, &self.inherited_hashes, &mut scan)?;
            if !projected.stack.last()?.registers.iter().all(|value| self.prior(value)) {
                return None;
            }
            projected.state.next_id = machine.state.next_id;
            if let Some(previous) = &mut common {
                projected.state.next_id = projected.state.next_id.max(previous.state.next_id);
                previous.state.next_id = projected.state.next_id;
                if !previous.same_forward_continuation(&projected) || previous.state != projected.state {
                    return None;
                }
                crate::handler_flow::merge_visits(previous, &projected);
            } else {
                common = Some(projected);
            }
            incoming.push(RackArrival { fields: Vec::new(), binding, saved_keys });
        }
        let mut common = common?;
        common.state.escaped_bytes = escapes;
        Some((common, incoming))
    }

    fn restore_saved_header_keys(
        &self, machine: &mut Machine, matches: impl Fn(&Machine, &Value) -> bool,
    ) -> Vec<(Value, Value)> {
        let keys = machine.state.aliases.iter().filter_map(|(saved, literal)| {
            let Value::Saved(id) = saved else { return None };
            if self.state.aliases.contains_key(saved)
                || !matches(machine, literal)
                || machine.world.objects[id]["kind"] != "String"
                || machine.world.objects[id]["frozen"] != true
                || !machine.saved_unchanged(*id)
            {
                return None;
            }
            Some((saved.clone(), literal.clone()))
        }).collect::<Vec<_>>();
        for (saved, literal) in &keys {
            machine.state.aliases.remove(saved);
            machine.state.frozen_bytes.remove(literal);
        }
        keys
    }

    fn response_arrivals(
        &self, headers: &Value,
    ) -> Result<(Machine, Vec<RackArrival>, u64), &'static str> {
        let original = self.state.object(headers).map_err(|_| "missing_rack_headers")?;
        let mut incoming = Vec::with_capacity(self.arrivals.len());
        let mut common: Option<Machine> = None;
        let mut scan = crate::reference_scan::Scan::default();
        for (_, machine) in &self.arrivals {
            let mut normalized = machine.clone();
            // Keep the object identity and compare every other visible field.
            // Each edge constructs its own ordered table from its exact pairs.
            let after = normalized.state.object(headers).map_err(|_| "changed_rack_headers")?;
            if after.class != original.class || after.default != Value::Nil
                || normalized.state.frozen != self.state.frozen
            {
                return Err("changed_rack_header_shape");
            }
            let fields = crate::rack_native::represented_headers(&mut normalized, headers)
                .ok_or("unrepresented_rack_header_fields")?;
            normalized.state = normalized.state.update(headers, |object| {
                object.pairs = original.pairs.clone();
            }).map_err(|_| "changed_rack_headers")?;
            let binding = self.frame_options.as_ref().map(|receiver| {
                crate::rack_native::restore_frame_options(&self.state, &mut normalized, receiver)
                    .ok_or("unrepresented_rack_frame_options")
            }).transpose()?;
            let saved_keys = self.restore_saved_header_keys(&mut normalized,
                |_, literal| fields.iter().any(|(key, _)| key == literal));
            // Hash assignment also freezes freshly copied keys. Other
            // roots of a new key are rejected by the store/liveness proof.
            for (key, _) in &fields {
                if !self.prior(key) {
                    normalized.state.frozen_bytes.remove(key);
                }
            }
            // The outgoing header and ivar values already resolve aliases.
            // The store comparison and liveness check below reject any
            // other escape of an expression created within this branch.
            normalized.state.aliases.retain(|key, _| {
                !matches!(key, Value::Dynamic { id, types }
                    if id.0 as usize >= self.first_expression && types.subset(Types::OPTIONAL_BYTES))
            });
            let mut projected = self.project(&normalized, JoinEffects::Readonly, &self.inherited_hashes, &mut scan).ok_or_else(|| {
                if normalized.state.world_ivars != self.state.world_ivars {
                    "rack_headers_change_saved_ivars"
                } else if normalized.state.frozen_bytes != self.state.frozen_bytes {
                    "rack_headers_change_string_freeze"
                } else if normalized.state.aliases != self.state.aliases {
                    normalized.state.aliases.iter().find_map(|(key, value)| {
                        let Value::Saved(id) = key else { return None };
                        if self.state.aliases.get(key) == Some(value) {
                            return None;
                        }
                        Some(match normalized.world.objects[id]["kind"].as_str() {
                            Some("String") => "rack_headers_saved_string_alias",
                            Some("Hash") => "rack_headers_saved_hash_alias",
                            Some("Array") => "rack_headers_saved_array_alias",
                            _ => "rack_headers_change_aliases",
                        })
                    }).unwrap_or("rack_headers_change_aliases")
                } else {
                    "changed_rack_header_store"
                }
            })?;
            if !projected.stack.last().unwrap().registers.iter().all(|value| self.prior(value)) {
                return Err("new_live_rack_header_values");
            }
            projected.state.next_id = machine.state.next_id;
            if let Some(previous) = &mut common {
                projected.state.next_id = projected.state.next_id.max(previous.state.next_id);
                previous.state.next_id = projected.state.next_id;
                if !previous.same_forward_continuation(&projected) || previous.state != projected.state {
                    return Err("different_rack_header_continuations");
                }
                crate::handler_flow::merge_visits(previous, &projected);
            } else {
                common = Some(projected);
            }
            incoming.push(RackArrival { fields, binding, saved_keys });
        }
        if incoming[1..].iter().all(|arm| arm.fields == incoming[0].fields && arm.binding == incoming[0].binding) {
            return Err("same_rack_header_fields");
        }
        Ok((common.unwrap(), incoming, headers.local().map_err(|_| "missing_rack_headers")?))
    }

    fn bind_saved_header_keys(common: &mut Machine, incoming: &mut [RackArrival]) {
        // Rack's known-header table supplies the same frozen String on every
        // path. Reuse the first materialization even where the source never
        // accessed the table. Its literal has no branch-specific inputs.
        for arm in incoming {
            for (saved, materialized) in &arm.saved_keys {
                let canonical = common.state.aliases
                    .get_or_insert_with(saved.clone(), || materialized.clone());
                common.state.frozen_bytes.insert(canonical.clone());
                let replace = |value: &mut Value| {
                    if value == materialized {
                        *value = canonical.clone();
                    }
                };
                for (key, value) in &mut arm.fields {
                    replace(key);
                    replace(value);
                }
                if let Some((value, _)) = &mut arm.binding {
                    replace(value);
                }
            }
        }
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
            let Some((mut machine, assignments, mixed_references)) =
                crate::value_join::merge(&machines, &edges, self.first_expression, allow_mixed)
            else { continue };
            if let Some(attempts) = mixed.as_ref().filter(|_| mixed_references) {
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
            self.record_extended_join(after_writes);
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

    fn materialized_scalar(arena: &Expressions, value: &Value) -> bool {
        Self::joinable_scalar(value) && matches!(value, Value::Dynamic { id, .. } if matches!(
            arena.nodes[id.0 as usize],
            Expr::HashReadSlot { .. } | Expr::NativeValue { field: 0 | 1 | 4, .. } | Expr::HandlerValue { .. }
        ))
    }

    fn materialized_collection(arena: &Expressions, value: &Value) -> bool {
        expr::types(value).is_some_and(|types| matches!(types, Types::ARRAY | Types::HASH)
            && crate::value_join::represented_collection(arena, value, types).is_some())
    }

    fn decision(&self, decision: &'static str) -> &'static str {
        match (self.dispatch, decision) {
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
            if !self.prior_state(&arena, &projected.state)
                || !frame.registers.iter().all(|value| {
                    self.prior(value) && self.stable(&arena, value)
                        // Edge assignments carry an already computed value
                        // or reference, even after writes through an alias.
                        || self.extended_joins.is_some() && (Self::materialized_scalar(&arena, value)
                            || Self::materialized_collection(&arena, value) || crate::value_join::stored_string(&arena, value))
                })
            {
                return None;
            }
        }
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
            "ireps": [{"id": 1, "nregs": 3, "ilen": instructions.len(), "symbols": ["observation"],
                "instructions": instructions}]
        })).unwrap();
        let mut machine = Machine::new(world).unwrap();
        machine.rack_resources = true;
        let attempts = Rc::new(Cell::new(0));
        machine.native_admission.borrow_mut().extended_continuation_joins = Some(attempts.clone());
        machine.enter(Call {
            rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil, block: Value::Nil,
            keywords: vec![], entry: None, destination: 0,
        }).unwrap();
        (machine, attempts)
    }

    #[test]
    fn compacted_edges_keep_the_post_store_and_remain_forward() {
        let (entry, _) = dispatch_caller();
        let mut plan = Plan::default();
        let mut cut = Boundary::dispatch(&entry, &plan, 0, None).unwrap();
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
        let mut cut = Boundary::dispatch(&entry, &plan, 0, None).unwrap();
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
        let mut boundary = Boundary::dispatch(&entry, &plan, 0, None).unwrap();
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
        boundary.share_caller_state(&mut plan, &mut work, &mut None, &Default::default(), JoinEffects::Writes, false);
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
        plan.push(Node::IteratorHash { action: Action::ReplaceString { target: output.clone(), source: Value::text("after") }.into(), next: NodeId(8) });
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
    fn pending_cut_only_limits_transfers_that_can_still_reach_it_from_below() {
        use serde_json::json;
        let (mut machine, _) = dispatch_caller_with_tail(vec![
            json!({"pc": 1, "op": "RETNIL"}), json!({"pc": 2, "op": "RETTRUE"}),
        ]);
        let boundary = Boundary::dispatch(&machine, &Plan::default(), 0, None).unwrap();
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
        let mut boundary = Boundary::dispatch(&machine, &plan, 0, None).unwrap();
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
        let mut boundary = Boundary::dispatch(&machine, &plan, 0, None).unwrap();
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
        let boundary = Boundary::dispatch(&machine, &Plan::default(), 0, None).unwrap();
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
        let mut boundary = Boundary::dispatch(&machine, &plan, 0, None).unwrap();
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
        let mut boundary = Boundary::dispatch(&machine, &plan, 0, None).unwrap();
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
        let mut boundary = Boundary::dispatch(&machine, &plan, 0, None).unwrap();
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
