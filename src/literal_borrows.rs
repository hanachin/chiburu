//! Identify fresh literal String copies whose Ruby identity is unobservable.
use crate::{
    expr::{Expr, Expressions, PureOp, Types},
    ids::ExprId,
    machine::Completion,
    plan::{ArrayEach, EachNode, Effect, HashInitializer, Node, Plan},
    recursive_methods::Function,
    runtime_hashes::{Action, Allocation, MergeInput},
    value::Value,
};
use std::{collections::{HashMap, HashSet}, rc::Rc};

#[derive(Default)]
pub(crate) struct Borrows {
    literals: Vec<bool>,
    frozen_headers: HashSet<ExprId>,
    pub(crate) skipped: Option<&'static str>,
}

impl Borrows {
    pub(crate) fn allows(&self, id: ExprId) -> bool {
        self.literals.get(id.0 as usize).copied().unwrap_or(false)
    }

    pub(crate) fn shares_frozen_header(&self, id: ExprId) -> bool {
        self.frozen_headers.contains(&id)
    }

    pub(crate) fn allows_any(&self) -> bool {
        self.literals.contains(&true) || !self.frozen_headers.is_empty()
    }

    pub(crate) fn analyze(plan: &Plan, arena: &Expressions, observed: Option<&[bool]>) -> Self {
        let mut uses = Uses::new(arena.nodes.len());
        for (id, expr) in arena.nodes.iter().enumerate() {
            uses.expression(id, expr, observed.is_none_or(|observed| observed[id]));
        }
        uses.control(plan, &plan.native_functions, None);
        for (function, body) in plan.native_functions.iter().filter_map(|f| f.body.as_ref().map(|p| (f, p))) {
            if !Rc::ptr_eq(&body.expressions, &plan.expressions) {
                return Self { skipped: Some("separate native expression arena"), ..Self::default() };
            }
            uses.control(body, &plan.native_functions, Some(function.id));
        }
        if uses.unknown_effect {
            return Self { skipped: Some("unmodeled control effect"), ..Self::default() };
        }
        let mut protected = vec![false; uses.inputs.len()];
        uses.propagate_protection(&mut protected);
        // Observing a frozen Ruby object's identity (also through an alias)
        // requires its own header. Merely being frozen does not.
        let frozen_headers = arena.frozen_strings.iter().copied()
            .filter(|id| !protected[id.0 as usize] && !arena.source_frames.contains(id))
            .collect();
        // A mutable literal borrow points at an unfrozen constant, so it
        // must still be excluded when the Ruby value has been frozen.
        uses.pending.extend(arena.frozen_strings.iter().map(|id| id.0 as usize));
        uses.propagate_protection(&mut protected);
        // An identity-sensitive operation on a parameter we could not bind
        // might be a copy transported through an unmodeled path.
        if protected[uses.unknown_value] {
            return Self { skipped: Some("unmodeled identity-sensitive value"), ..Self::default() };
        }
        if uses.parameters.iter().any(|&id| protected[id] && !uses.bound.contains(&id)) {
            return Self { skipped: Some("unbound identity-sensitive parameter"), ..Self::default() };
        }
        let literals = arena.nodes.iter().enumerate().map(|(id, expr)| {
            let Expr::Copy { value: Value::Bytes(bytes) } = expr else { return false };
            !protected[id] && !arena.source_frames.contains(&ExprId(id as u32))
                && !uses.constants.get(bytes).is_some_and(|&id| protected[id])
        }).collect();
        Self { literals, frozen_headers, skipped: None }
    }
}

struct Uses {
    inputs: Vec<Vec<usize>>,
    events: HashMap<u32, usize>,
    each: HashMap<u32, usize>,
    returns: HashMap<usize, usize>,
    constants: HashMap<Rc<Vec<u8>>, usize>,
    parameters: Vec<usize>,
    bound: HashSet<usize>,
    pending: Vec<usize>,
    region_return: usize,
    unknown_value: usize,
    unknown_effect: bool,
}

impl Uses {
    fn new(expressions: usize) -> Self {
        Self { inputs: vec![Vec::new(); expressions + 2], events: HashMap::new(), each: HashMap::new(),
            returns: HashMap::new(), constants: HashMap::new(), parameters: Vec::new(), bound: HashSet::new(), pending: Vec::new(),
            region_return: expressions, unknown_value: expressions + 1, unknown_effect: false }
    }

    fn propagate_protection(&mut self, protected: &mut [bool]) {
        while let Some(id) = self.pending.pop() {
            if !std::mem::replace(&mut protected[id], true) {
                self.pending.extend(&self.inputs[id]);
            }
        }
    }

    fn vertex<K: std::hash::Hash + Eq>(inputs: &mut Vec<Vec<usize>>, map: &mut HashMap<K, usize>, key: K) -> usize {
        *map.entry(key).or_insert_with(|| { let id = inputs.len(); inputs.push(Vec::new()); id })
    }

    fn event(&mut self, key: u32) -> usize { Self::vertex(&mut self.inputs, &mut self.events, key) }
    fn iteration(&mut self, key: ExprId) -> usize { Self::vertex(&mut self.inputs, &mut self.each, key.0) }
    fn returned(&mut self, key: usize) -> usize { Self::vertex(&mut self.inputs, &mut self.returns, key) }

    fn values(&mut self, value: &Value, visit: &mut impl FnMut(&mut Self, usize)) {
        match value {
            Value::Dynamic { id, .. } => visit(self, id.0 as usize),
            Value::Bytes(bytes) => {
                let id = Self::vertex(&mut self.inputs, &mut self.constants, bytes.clone());
                visit(self, id);
            }
            Value::Sequence(items) | Value::Record(_, items) => {
                for item in items.iter() { self.values(item, visit); }
            }
            Value::Error { message, identity, backtrace, cause, .. } => {
                for item in [message, identity, backtrace, cause] { self.values(item, visit); }
            }
            Value::Transfer { value, target, .. } => {
                self.values(value, visit);
                self.values(target, visit);
            }
            Value::Pointer { id, .. } => self.values(id, visit),
            Value::Local(_) | Value::Saved(_) => visit(self, self.unknown_value),
            _ => (),
        }
    }

    fn add(&mut self, result: usize, source: &Value) {
        self.values(source, &mut |this, id| this.inputs[result].push(id));
    }

    fn alias(&mut self, a: usize, b: usize) {
        self.inputs[a].push(b);
        self.inputs[b].push(a);
    }

    fn bind(&mut self, result: usize, value: &Value) {
        // A value used to name a mutable container may carry later writes
        // to other references to that container. Two loads of a row field
        // can name the same Array even across different iterations.
        const CONTAINERS: Types = Types(Types::ARRAY.0 | Types::HASH.0 | Types::QUERY_PARAMS.0
            | Types::INDIFFERENT_HASH.0 | Types::INSTANCE.0);
        if let Value::Dynamic { id, types } = value {
            if types.contains(CONTAINERS) || *types == Types(0) {
                self.alias(result, id.0 as usize);
                return;
            }
        }
        self.add(result, value);
    }

    fn protect(&mut self, value: &Value) {
        self.values(value, &mut |this, id| this.pending.push(id));
    }

    fn parameter(&mut self, parameter: ExprId, value: &Value) {
        let index = parameter.0 as usize;
        self.bound.insert(index);
        self.bind(index, value);
    }

    fn expression(&mut self, id: usize, expr: &Expr, observed: bool) {
        match expr {
            Expr::SamePointer { left, right } => if observed { self.protect(left); self.protect(right); },
            Expr::StringFrozen { value } => if observed { self.protect(value); },
            // These String constructors and parsers publish fresh headers,
            // including when their immutable byte payload is a view.
            Expr::Copy { .. } | Expr::Encoded { .. } | Expr::Split { .. } | Expr::TextLoop { .. }
            | Expr::CaptureList { .. } | Expr::MatchCapture { .. }
            // A concatenated String can escape through a shared exception
            // handler. Its operands supply bytes, never the result's identity.
            | Expr::Apply { op: PureOp::Concat, .. } => (),
            Expr::Snapshot { value, .. } | Expr::KnownBytes { value, .. } => self.bind(id, value),
            Expr::Select { yes, no, .. } => { self.bind(id, yes); self.bind(id, no); }
            Expr::InstanceView { row, .. } | Expr::LoadField { row, .. } => self.bind(id, row),
            Expr::Apply { op: PureOp::ArrayAt, args } => self.bind(id, &args[0]),
            Expr::HashLookup { hash, contains: false, .. } => self.bind(id, hash),
            Expr::ResponseField { packed: array, .. } | Expr::SharedArrayContents { array, .. }
            | Expr::ArrayCopy { value: array } | Expr::ReadBacktrace { value: array }
            | Expr::NativeErrorField { pointer: array, .. } => self.bind(id, array),
            Expr::CollectionSlot { event, .. } | Expr::HashReadSlot { event, .. }
            | Expr::HandlerValue { event, .. } | Expr::NativeValue { event, .. } => {
                let slot = self.event(*event);
                self.alias(id, slot);
            }
            Expr::EachValue { event, .. } => self.alias(id, event.0 as usize),
            Expr::EachArray { event, .. } | Expr::EachHash { event, .. } => {
                let slot = self.iteration(*event);
                self.alias(id, slot);
            }
            Expr::RegionValue { .. } => self.alias(id, self.region_return),
            Expr::Parameter { .. } | Expr::ArrayParameter { .. } | Expr::HeapParameter { .. }
            | Expr::HashPairParameter { .. } | Expr::StackParameter { .. } => self.parameters.push(id),
            Expr::Scan { array, parameter, previous, history, seed, update, capture, .. } => {
                self.parameter(*parameter, array);
                self.parameter(*previous, seed.as_deref().unwrap_or(array));
                self.parameter(*previous, update);
                self.parameter(*history, update);
                self.alias(id, previous.0 as usize);
                if let Some((slot, initial, body)) = capture.as_deref() {
                    self.parameter(*slot, initial);
                    self.parameter(*slot, body);
                    self.alias(id, slot.0 as usize);
                }
            }
            Expr::Fold { array, initial, parameter, accumulator, body, .. } => {
                self.parameter(*parameter, array);
                self.parameter(*accumulator, initial);
                self.parameter(*accumulator, body);
                self.alias(id, accumulator.0 as usize);
            }
            Expr::Iterate { array, parameter, body, mode, .. } => {
                self.parameter(*parameter, array);
                self.add(id, array);
                self.add(id, body);
                if let crate::expr::Iteration::MapLive(live) = mode {
                    self.bound.insert(live.0 as usize);
                    self.alias(id, live.0 as usize);
                }
            }
            // Preserve all operand provenance for other derived values.
            _ => expr.visit_inputs(|value| self.add(id, value)),
        }
    }

    fn allocation(&mut self, allocation: &Allocation) {
        let (event, inputs): (_, &[_]) = match allocation {
            Allocation::Hash { event, pairs, .. } => (event, pairs),
            Allocation::Instance { event, items, .. } | Allocation::Array { event, items, .. } => (event, items),
            Allocation::Exception { event, fields } | Allocation::Binding { event, fields } => (event, fields),
            Allocation::SplitArray { event, source } | Allocation::HashCopy { event, source }
            | Allocation::ArrayCopy { event, source, .. } => {
                self.event_value(*event, source);
                return;
            }
        };
        let slot = self.event(*event);
        for input in inputs { self.add(slot, input); }
    }

    fn event_value(&mut self, event: u32, value: &Value) {
        let slot = self.event(event);
        self.bind(slot, value);
    }

    fn store(&mut self, target: &Value, values: &[Value]) {
        let Value::Dynamic { id, .. } = target else { self.unknown_effect = true; return };
        for value in values { self.add(id.0 as usize, value); }
    }

    fn action(&mut self, action: &Action, functions: &[Function]) {
        use Action::*;
        let allocations = match action {
            NativeCall { function, event, args, trace, allocations, .. } => {
                let Some(callee) = functions.get(*function).filter(|f| f.body.is_some()) else {
                    self.unknown_effect = true;
                    return;
                };
                if callee.parameters.len() != args.len() + 1 {
                    self.unknown_effect = true;
                    return;
                }
                let result = self.event(*event);
                let returned = self.returned(*function);
                self.alias(result, returned);
                for (parameter, arg) in callee.parameters.iter().zip(args.iter().chain(std::iter::once(trace))) {
                    self.parameter(*parameter, arg);
                }
                allocations
            }
            Materialize { allocations } | FreshCollection { allocations } => allocations,
            ExceptionCause { target, value, allocations } => {
                self.store(target, std::slice::from_ref(value));
                allocations
            }
            WriteBinding { binding, value, allocations, .. } => {
                self.store(binding, std::slice::from_ref(value));
                allocations
            }
            Write { hash, pair, allocations, .. } => {
                self.store(hash, std::slice::from_ref(pair));
                allocations
            }
            Merge { hash, inputs, allocations, .. } => {
                for input in inputs {
                    let values = match input { MergeInput::Hash(source) | MergeInput::StoredEntries(source) => std::slice::from_ref(source),
                                               MergeInput::Pairs(pairs) => pairs.as_slice() };
                    self.store(hash, values);
                }
                allocations
            }
            StoreField { row, value, allocations, .. } => { self.store(row, std::slice::from_ref(value)); allocations }
            ClearArray { array } => { self.store(array, &[]); return; }
            ConcatArray { array, source } => {
                self.store(array, std::slice::from_ref(source));
                return;
            }
            PushArray { array, items, allocations } => { self.store(array, items); allocations }
            Scanner { event, args, .. } => {
                for arg in args { self.event_value(*event, arg); self.protect(arg); }
                return;
            }
            Snapshot { event, value } | FreezeString { event: Some(event), value } => {
                self.event_value(*event, value);
                if matches!(action, FreezeString { .. }) { self.protect(value); }
                return;
            }
            RetagString { target: value, .. } | ReplaceString { target: value, .. }
            | FreezeString { event: None, value } => { self.protect(value); return; }
            HandlerValues { event, values } => {
                let slot = self.event(*event);
                for value in values { self.bind(slot, value); }
                return;
            }
            Read { event, hash, contains: false, .. }
            | Delete { event, hash, .. } | ShiftHash { event, hash } | Copy { event, hash, .. } => { self.event_value(*event, hash); return; }
            ReadBinding { event, binding, .. } | ReadExceptionBinding { event, binding }
            | DeleteBinding { event, binding } => { self.event_value(*event, binding); return; }
            LastArray { event, array } | ArrayAt { event, array, .. } | PopArray { event, array }
            | ShiftArray { event, array } | EditArray { event, array, .. } => {
                self.event_value(*event, array);
                return;
            }
            Count { .. } | Read { .. } | Clear { .. } | FreezeCollection { .. } | InspectCollection { .. } | JoinArray { .. } => return,
        };
        for allocation in allocations { self.allocation(allocation); }
    }

    fn loop_body(&mut self, each: &ArrayEach, functions: &[Function]) {
        let result = self.iteration(each.parameter);
        self.parameter(each.parameter, &each.array);
        self.add(result, &each.array);
        if each.in_place.is_some() { self.bind(result, &each.array); }
        match &each.hash {
            Some(HashInitializer::New(pairs) | HashInitializer::NewParams(pairs) | HashInitializer::NewIndifferent(pairs)) => {
                for pair in pairs { self.add(result, pair); }
            }
            Some(HashInitializer::Existing(hash)) => self.bind(result, hash),
            None => (),
        }
        for node in &each.nodes {
            match node {
                EachNode::Advance { append, .. } => {
                    if let Some(value) = append { self.add(result, value); }
                }
                EachNode::Stop { value, append, .. } => {
                    for value in value.iter().chain(append) { self.add(result, value); }
                }
                EachNode::Hash { action, .. } => self.action(action, functions),
                EachNode::Loop { iteration, .. } => self.loop_body(iteration, functions),
                _ => (),
            }
        }
    }

    fn control(&mut self, plan: &Plan, functions: &[Function], function: Option<usize>) {
        for node in &plan.nodes {
            match node {
                Node::IteratorHash { action, .. } => self.action(action, functions),
                Node::ArrayEach { iteration, .. } => self.loop_body(iteration, functions),
                Node::RegionReturn(value) => self.bind(self.region_return, value),
                Node::Exit(exit) => {
                    self.unknown_effect |= exit.effects.iter().any(|effect| !matches!(effect, Effect::Barrier));
                    let Some(id) = function else { continue };
                    let out = self.returned(id);
                    // Match the native return ABI. Opaque Ruby values only
                    // participate in symbolic execution and are returned as nil.
                    match &exit.completion {
                        Completion::Return(value) if crate::native_results::opaque(value) => (),
                        Completion::Return(value) => self.bind(out, value),
                        Completion::Raise(error) => {
                            if let Some(pointer) = crate::shared_exceptions::argument_pointer(error) {
                                self.bind(out, pointer);
                            } else if let Value::Error { message, backtrace, .. } = error {
                                self.bind(out, message);
                                self.bind(out, backtrace);
                            } else {
                                self.inputs[out].push(self.unknown_value);
                            }
                        }
                        Completion::Control(Value::Transfer { value, .. }) => self.bind(out, value),
                        Completion::Control(_) => self.inputs[out].push(self.unknown_value),
                    }
                }
                Node::Loop { .. } | Node::LoopNext { .. } => self.unknown_effect = true,
                _ => (),
            }
        }
    }

}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{application::Application, ids::NodeId, wit_values::{Response, ResponseBody, ResponseHeaders}};

    fn id(value: &Value) -> ExprId {
        let Value::Dynamic { id, .. } = value else { panic!("expected expression") };
        *id
    }

    #[test]
    fn repeated_read_only_literals_emit_without_copy_memo_slots() {
        let mut plan = Plan::default();
        let chunks: Vec<_> = {
            let mut arena = plan.expressions.borrow_mut();
            (0..64).map(|i| arena.fresh_copy(Value::text(if i % 2 == 0 { "x-test" } else { "日本語" }))).collect()
        };
        let ids: Vec<_> = chunks.iter().map(id).collect();
        let root = plan.push(Node::Response);
        plan.root = Some(root);
        let app = Application { source_records: 0, nested_shared_arrays: false, regexp_definitions: None,
            plan, responses: [(root.0 as usize, Some(Response { status: Value::int(200),
                headers: ResponseHeaders::Fields(vec![]), body: ResponseBody::Chunks(chunks) }))].into() };
        use wast::{core::{FuncKind, ModuleField, Instruction as I}, token::Index};
        let symbols = crate::wasm::Symbols::default();
        let module = crate::wasm::lower(&app, None, &symbols).unwrap();
        for field in module.fields() {
            match field {
                ModuleField::Global(g) => assert!(!g.id.is_some_and(|name|
                    ids.iter().any(|id| name.name() == format!("v{}", id.0)))),
                ModuleField::Func(f) => {
                    assert!(!f.id.is_some_and(|name| ids.iter().any(|id| name.name() == format!("e{}", id.0))));
                    if let FuncKind::Inline { expression, .. } = &f.kind {
                        assert!(!expression.instrs.windows(2).any(|pair| matches!(pair,
                            [I::i32_const(_), I::call(Index::Id(id))] if matches!(id.name(), "copy" | "copy_present"))));
                    }
                }
                _ => (),
            }
        }
        let output = module.assemble(None).unwrap();
        assert!(output.emission_optimization["borrowed_literal_sites"].as_u64().unwrap() >= 64);
    }

    #[test]
    fn observing_a_concatenation_does_not_observe_the_operands_identity() {
        let plan = Plan::default();
        let mut arena = plan.expressions.borrow_mut();
        let borrowed = arena.fresh_copy(Value::text("suffix"));
        let observed = arena.fresh_copy(Value::text("prefix"));
        let joined = arena.fresh(Expr::Apply {
            op: PureOp::Concat, args: vec![observed.clone(), borrowed.clone()].into(),
        }, Types::BYTES);
        arena.fresh(Expr::SamePointer { left: joined, right: observed.clone() }, Types::BOOL);
        let borrows = Borrows::analyze(&plan, &arena, None);
        assert!(borrows.allows(id(&borrowed)));
        assert!(!borrows.allows(id(&observed)));
    }

    #[test]
    fn frozen_headers_follow_identity_observations_through_a_join() {
        let plan = Plan::default();
        let mut arena = plan.expressions.borrow_mut();
        let protected = arena.fresh_copy(Value::text("header-field"));
        let safe = arena.fresh_copy(Value::text("header-field"));
        let other = arena.fresh_copy(Value::text("header-field"));
        for value in [&protected, &safe, &other] {
            arena.frozen_strings.insert(id(value));
        }
        let joined = arena.fresh(Expr::Select {
            test: Rc::new(Value::Bool(true)), yes: protected.clone(), no: other.clone(),
        }, Types::BYTES);
        arena.fresh(Expr::SamePointer { left: joined, right: protected.clone() }, Types::BOOL);
        let borrows = Borrows::analyze(&plan, &arena, None);
        assert!(!borrows.shares_frozen_header(id(&protected)));
        assert!(!borrows.shares_frozen_header(id(&other)));
        assert!(borrows.shares_frozen_header(id(&safe)));
        assert!(!borrows.allows(id(&safe)));
    }

    #[test]
    fn later_field_load_can_mutate_a_string_appended_through_an_alias() {
        let mut plan = Plan::default();
        let mut arena = plan.expressions.borrow_mut();
        let row = arena.fresh(Expr::CollectionSlot { event: 1, values: None }, Types::INSTANCE);
        let write = arena.fresh(Expr::LoadField { row: row.clone(), field: crate::expr::FieldKey::ivar("Row", "@parts"), modes: None }, Types::ARRAY);
        let read = arena.fresh(Expr::LoadField { row, field: crate::expr::FieldKey::ivar("Row", "@parts"), modes: None }, Types::ARRAY);
        let text = arena.fresh_copy(Value::text(""));
        let other = arena.fresh_copy(Value::text(""));
        let last = arena.fresh(Expr::HashReadSlot { event: 2, types: Types::BYTES, encoding: None,
            environment_string: false, owned_string: false }, Types::BYTES);
        let actions = [
            Action::PushArray { array: write, items: vec![text.clone()], allocations: vec![] },
            Action::LastArray { event: 2, array: read },
            Action::RetagString { target: last, encoding: crate::expr::Encoding::Binary },
        ];
        for action in actions {
            plan.nodes.push(Node::IteratorHash { action: Rc::new(action), next: NodeId(0) });
        }
        let borrows = Borrows::analyze(&plan, &arena, None);
        assert!(!borrows.allows(id(&text)));
        assert!(borrows.allows(id(&other)));
    }

    #[test]
    fn mutation_and_identity_follow_container_results() {
        let mut plan = Plan::default();
        let (copy, safe, result, identity, allocation) = {
            let mut arena = plan.expressions.borrow_mut();
            let copy = arena.fresh_copy(Value::text("same"));
            let safe = arena.fresh_copy(Value::text("same"));
            let pair = arena.fresh(Expr::ArrayLiteral { items: vec![Value::text("header"), copy.clone()] }, Types::ARRAY);
            let hash = arena.fresh(Expr::CollectionSlot { event: 10, values: Some(Types::BYTES) }, Types::HASH);
            let result = arena.fresh(Expr::HashReadSlot { event: 11, types: Types::BYTES, encoding: None,
                environment_string: false, owned_string: false }, Types::BYTES);
            let identity = arena.fresh_copy(Value::text("identity"));
            arena.fresh(Expr::SamePointer { left: identity.clone(), right: Value::text("identity") }, Types::BOOL);
            let allocation = Allocation::Hash { event: 10, pairs: vec![pair], types: Types::HASH, frozen: false };
            (copy, safe, result, identity, (hash, allocation))
        };
        let (hash, allocation) = allocation;
        let tail = NodeId(0);
        plan.nodes = vec![
            Node::IteratorHash { action: Rc::new(Action::Materialize { allocations: vec![allocation] }), next: tail },
            Node::IteratorHash { action: Rc::new(Action::Read { event: 11, hash, key: Value::text("header"), contains: false }), next: tail },
            Node::IteratorHash { action: Rc::new(Action::RetagString { target: result, encoding: crate::expr::Encoding::Binary }), next: tail },
        ];
        let borrows = Borrows::analyze(&plan, &plan.expressions.borrow(), None);
        assert!(!borrows.allows(id(&copy)));
        assert!(!borrows.allows(id(&identity)));
        assert!(borrows.allows(id(&safe)));
    }
}
