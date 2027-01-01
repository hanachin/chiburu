//! An isolated solve owns two contiguous intervals: the formals and private
//! expressions, and the functions allocated while solving the root. References
//! are relative to these bases. Local graph node numbers do not change.
use super::*;
use crate::{expr::{Expr, Expressions, relocate::Tail}, ids::ExprId, machine::Completion,
    plan::{Node, Plan}, runtime_hashes::{Action, Allocation}, value::Value};

pub(super) struct Image {
    pub(super) functions: Vec<Function>,
    pub(super) tail: Tail,
    pub(super) rejections: Vec<RejectedProjection>,
}

struct Slots {
    links: Option<Rc<Links>>,
    from: ExprId,
    to: ExprId,
    end: usize,
    first: usize,
    count: usize,
    target: usize,
    imports: BTreeMap<ExprId, ExprId>,
    external: BTreeMap<usize, usize>,
}

impl Group {
    pub(super) fn rebind(&self, registry: &Registry, root: &Function, old: &Expressions, arena: &Expressions, external: &BTreeMap<usize, usize>)
        -> Result<Image, &'static str>
    {
        let cached = &self.functions[0];
        let inputs = self.input.extension.as_ref().ok_or("missing_inputs")?;
        if root.id + self.functions.len() > crate::return_region::NATIVE_EVENT_FUNCTIONS {
            return Err("function_capacity");
        }
        let mut counts = BTreeMap::new();
        for f in registry.functions[..root.id].iter().chain(&self.functions) {
            let count = counts.entry(f.rid).or_insert(0);
            *count += 1;
            if *count > super::super::SOURCE_SIGNATURE_LIMIT { return Err("signature_capacity"); }
        }
        let rejections = inputs.projections.stage(&self.input.rejections, &self.rejections, &registry.rejected_projections)
            .ok_or("projection_dependency")?;
        let mut slots = Slots {
            links: self.links.clone(), imports: BTreeMap::new(), external: external.clone(),
            from: *cached.parameters.iter().min().ok_or("missing_formals")?,
            to: *root.parameters.iter().min().ok_or("missing_formals")?,
            end: self.end.len, first: self.input.first, count: self.functions.len(), target: root.id,
        };
        slots.bind_imports(old, &self.input.arena, arena);
        let mut functions = self.functions.clone();
        for f in &mut functions {
            slots.function(f).ok_or("plan_dependency")?;
        }
        // A leaf may be called under a new catch or with more snapshot
        // objects marked dirty. Recheck actual permission queries, even
        // those that folded away, before adopting the caller's contract.
        if let [leaf] = functions.as_mut_slice() {
            // A recursive step was proved under its original signature.
            let independent = self.steps.is_empty() && inputs.projections.is_empty() && external.is_empty();
            if independent && !inputs.throw_targets && leaf.summary.throws().next().is_none() {
                leaf.transfer_targets.tags.clone_from(&root.transfer_targets.tags);
            }
            if independent && leaf.excluded_objects.is_subset(&root.excluded_objects)
                && leaf.snapshot_reads.permits(&leaf.excluded_objects, &root.excluded_objects)
            {
                leaf.excluded_objects.clone_from(&root.excluded_objects);
            }
        }
        if !same_signature(root, &functions[0]) || root.store_tag != functions[0].store_tag {
            return Err("native_signatures");
        }
        let tail = arena.bind_tail(old, &self.input.arena, &self.end, slots.from, slots.to,
            |id| slots.boundary(id), |expr| slots.expression(expr))?;
        Ok(Image { functions, tail, rejections })
    }
}

impl Slots {
    // Request fields, the request body and derived pure operations form
    // an ordered DAG. Resolve operands first, then look up the translated
    // expression in the caller. No evaluation or effect is replayed here.
    fn bind_imports(&mut self, old: &Expressions, entry: &expr::ArenaCheckpoint, arena: &Expressions) {
        for i in 0..self.from.0 {
            let id = ExprId(i);
            if !entry.imports(id) || old.scopes.contains_key(&id) || old.return_choices.contains(&id)
                || old.row_shapes.contains_key(&id) { continue; }
            let expr = &old.nodes[i as usize];
            if !matches!(expr, Expr::Field(_) | Expr::TextInput | Expr::Body | Expr::SavedArray(_) | Expr::SavedHash(_) | Expr::ClassName { .. } | Expr::Encoded { .. }
                | Expr::Apply { .. } | Expr::Select { .. } | Expr::TypeTest { .. } | Expr::EncodingIs { .. }
                | Expr::StringRange { .. } | Expr::InputLength { .. } | Expr::KnownBytes { .. })
            { continue; }
            let mut node = expr.clone();
            if self.expression(&mut node).is_some() {
                if let Some(target) = entry.resolve_import(id, &node, arena, self.to) {
                    self.imports.insert(id, target);
                }
            }
        }
    }

    fn boundary(&self, id: ExprId) -> Option<ExprId> {
        if id.0 as usize > self.end { return None; }
        Some(ExprId(self.to.0.checked_add(id.0.checked_sub(self.from.0)?)?))
    }

    fn slot(&self, id: ExprId) -> Option<ExprId> {
        if id.0 as usize == self.end { return None; }
        self.boundary(id)
    }

    fn event(&self, id: &mut u32) -> Option<()> {
        *id = self.slot(ExprId(*id))?.0;
        Some(())
    }

    fn callee(&self, id: usize) -> Option<usize> {
        if id < self.first { return self.external.get(&id).copied(); }
        let offset = id.checked_sub(self.first)?;
        (offset < self.count).then_some(self.target + offset)
    }

    fn function(&self, f: &mut Function) -> Option<()> {
        f.id = self.callee(f.id)?;
        for id in f.parameters.iter_mut().chain(&mut f.store_tag) { *id = self.slot(*id)?; }
        self.value(&mut f.receiver)?;
        self.values(&mut f.arguments)?;
        self.value(&mut f.trace)?;
        f.excluded_objects = f.excluded_objects.iter().cloned().map(|mut v| {
            self.value(&mut v)?;
            Some(v)
        }).collect::<Option<_>>()?;
        f.cell_demands.rebind(|id| self.slot(id))?;
        for writes in [&mut f.cell_writes, &mut f.array_writes, &mut f.hash_writes].into_iter().flatten() {
            writes.rebind(|id| self.callee(id))?;
        }
        if let Some(keys) = &mut f.hash_insertions { keys.rebind(|id| self.callee(id))?; }
        f.returns_by_input.take();
        if let Some(entry) = &mut f.body_entry_expression {
            *entry = self.boundary(ExprId(*entry as u32))?.0 as usize;
        }
        if let Some(value) = &mut f.summary.constant { self.value(value)?; }
        if f.summary.array_shape.as_ref().is_some_and(|shape| !shape.scalar_only()) { return None; }
        self.plan(Rc::make_mut(f.body.as_mut()?))
    }

    fn value(&self, value: &mut Value) -> Option<()> {
        match value {
            Value::Dynamic { id, .. } => *id = if *id < self.from {
                *self.imports.get(id)?
            } else { self.slot(*id)? },
            Value::Pointer { id, .. } => self.value(id)?,
            // Error identities carry the producing expression as an integer.
            // Other integers, including Ruby object IDs, are never shifted.
            Value::Record(kind, items) if matches!(kind.as_ref(), "handler-error" | "host-error") => {
                let [item] = Rc::make_mut(items).as_mut_slice() else { return None };
                let mut event = u32::try_from(item.small().ok()?).ok()?;
                self.event(&mut event)?;
                *item = Value::int(event.into());
            }
            Value::Record(kind, _) if matches!(kind.as_ref(),
                "element" | "hash_key" | "hash_value" | "accumulator") => return None,
            Value::Record(_, items) | Value::Sequence(items) => self.values(Rc::make_mut(items).as_mut_slice())?,
            Value::Error { message, identity, backtrace, cause, .. } => {
                for v in [message, identity, backtrace, cause] { self.value(v)?; }
            }
            Value::Transfer { value, target, .. } => { self.value(value)?; self.value(target)?; }
            Value::Block { rid, receiver, incoming, .. } => {
                // The frame and copy refer to the activation's own State
                // heap. Only the block definition and its values move.
                *rid = self.links.as_ref()?.current(*rid).ok()?;
                self.value(receiver)?;
                self.value(incoming)?;
            }
            Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Bytes(_)
            | Value::Symbol(_) | Value::Local(_) | Value::Saved(_) | Value::Environment | Value::Class(_) => {}
        }
        Some(())
    }

    fn values(&self, values: &mut [Value]) -> Option<()> {
        values.iter_mut().try_for_each(|v| self.value(v))
    }

    fn expression(&self, expr: &mut Expr) -> Option<()> {
        use Expr::*;
        match expr {
            Parameter { .. } | ArrayParameter { .. } | HeapParameter { .. } | HashPairParameter { .. }
            | Field(_) | TextInput | Body | ClassName { .. } | SavedArray(_) | SavedHash(_) | SharedEmptyArray => {}
            Apply { args, .. } | ArrayLiteral { items: args } | RegionPack { items: args } => self.values(args)?,
            NativeErrorIn { status: value, .. } | NativeErrorField { pointer: value, .. }
            | TypeTest { value, .. } | EncodingIs { value, .. } | Encoded { value, .. }
            | KnownBytes { value, .. } | Copy { value } | ArrayCopy { value }
            | StringFrozen { value } | CollectionFrozen { value } | ReadBacktrace { value }
            | SplitSpans { value } | SplitFields { value, .. } | StringUnits { value, .. }
            | IvarDecimalSnapshot { source: value } | InputLength { value }
            | StringOrdinal { value } | StringCharacter { value } => self.value(value)?,
            BacktracePrefix { items, tail, .. } => { self.values(items)?; self.value(tail)?; }
            ArrayConcat { left, right } | BacktraceConcat { left, right } | SamePointer { left, right }
            | Split { value: left, separator: right, .. } | HashLookup { hash: left, key: right, .. } => {
                self.value(left)?; self.value(right)?;
            }
            Select { test, yes, no } => { self.value(Rc::make_mut(test))?; self.value(yes)?; self.value(no)?; }
            StringRange { value, start, end, .. } => {
                self.value(value)?; self.value(start)?; self.value(Rc::make_mut(end))?;
            }
            FiniteStringLookup { key, entries, .. } => {
                self.value(key)?;
                for (_, value) in Rc::make_mut(entries) { self.value(value)?; }
            }
            WireField { value, .. } | ResponseField { packed: value, .. } | DecimalCompare { value, .. }
            | InstanceView { row: value, .. } | LoadField { row: value, .. }
            | Flatten { value, .. } | DiagnosticText { value, .. } | DotStarSpans { value, .. }
            | LineLiteralSpans { value, .. } | WordSlashSpans { value } | TextLoop { input: value, .. }
            | HexSubstitute { value } | AsciiStringOp { value, .. } | StackPop { stack: value }
            | ScanOutput { scan: value, .. } => self.value(value)?,
            MatchCapture { subject: value, spans: table, .. } | CaptureList { subject: value, spans: table }
            | FiniteMatch { value, table, .. } | DfaSpans { value, table, .. } | DfaTest { value, table, .. }
            | PrefixCaptureSpans { value, table, .. } | AffixCaptureSpans { value, table, .. }
            | ByteMaskSpans { value, table, .. } | LookaheadSpans { value, table }
            | TableMatched { value, table } | TranslateAscii { value, table, .. }
            | TableSubstitute { value, table, .. } | CalendarTime { seconds: value, offset: table, .. }
            | StackPush { stack: value, item: table } | ScanRead { history: value, position: table, .. } => {
                self.value(value)?;
                self.value(table)?;
            }
            SpanPairs { value, capture_origin, capture_alphabets, .. } => {
                self.value(value)?;
                if let Some(origin) = capture_origin { self.value(&mut Rc::make_mut(origin).0)?; }
                if let Some(alphabets) = capture_alphabets { self.value(&mut Rc::make_mut(alphabets).0)?; }
            }
            Substitute { value, pattern, replacement, .. } | FirstSubstitute { value, spans: pattern, replacement } => {
                self.value(value)?;
                self.value(pattern)?;
                self.value(Rc::make_mut(replacement))?;
            }
            StringSetByte { value, index: mask, byte: position }
            | StringSearch { value, needle: mask, offset: position, .. }
            | CharClassIndex { value, mask, position } => {
                self.value(value)?;
                self.value(mask)?;
                self.value(position)?;
            }
            StringIndex { value, needle, offset, .. } => {
                self.value(value)?;
                self.value(needle)?;
                if let Some(v) = offset { self.value(Rc::make_mut(v))?; }
            }
            // A temporary promotion root has no producer event.
            CollectionSlot { event: u32::MAX, values: None } => {}
            StringSplice { value, replacement, span } => {
                use expr::StringEditSpan::*;
                self.value(value)?;
                self.value(replacement)?;
                match span {
                    Index { start, count, .. } => { self.value(start)?; self.value(count)?; }
                    Match { needle } => self.value(needle)?,
                }
            }
            Snapshot { event, value, .. } => { self.event(event)?; self.value(value)?; }
            EachArray { event, .. } | EachValue { event, .. } | EachCursor { event, .. } | EachHash { event, .. } =>
                *event = self.slot(*event)?,
            IterationIndex { parameter, array } => {
                *parameter = self.slot(*parameter)?;
                *array = self.slot(*array)?;
            }
            StackEmpty { .. } | StackParameter { .. } => {}
            Iterate { array, parameter, body, guard, mode } => {
                self.value(array)?;
                *parameter = self.slot(*parameter)?;
                self.value(body)?;
                if let Some(v) = guard { self.value(Rc::make_mut(v))?; }
                if let expr::Iteration::MapLive(id) = mode { *id = self.slot(*id)?; }
            }
            Fold { array, initial, parameter, accumulator, body, .. } => {
                self.value(array)?;
                self.value(initial)?;
                *parameter = self.slot(*parameter)?;
                *accumulator = self.slot(*accumulator)?;
                self.value(Rc::make_mut(body))?;
            }
            FoldFields { array, parameter, fields } => {
                self.value(array)?;
                *parameter = self.slot(*parameter)?;
                for (id, initial, update) in fields {
                    *id = self.slot(*id)?;
                    self.value(initial)?;
                    self.value(update)?;
                }
            }
            Scan { array, parameter, previous, history, seed, update, capture, .. } => {
                self.value(array)?;
                for id in [parameter, previous, history] { *id = self.slot(*id)?; }
                if let Some(v) = seed { self.value(v)?; }
                self.value(update)?;
                if let Some((id, initial, updated)) = capture.as_deref_mut() {
                    *id = self.slot(*id)?;
                    self.value(initial)?;
                    self.value(updated)?;
                }
            }
            ArrayEdit { array, edit } => {
                use expr::ArrayEdit::*;
                self.value(array)?;
                match Rc::make_mut(edit) {
                    Clear | Pop | Reverse | UniqueIntegers => {}
                    Rotate(v) | Append(v) | Replace(v) => self.value(v)?,
                    Set { index, item, .. } => { self.value(index)?; self.value(item)?; }
                    Splice { start, count, replacement, .. } => {
                        self.value(start)?;
                        self.value(count)?;
                        if let Some(v) = replacement { self.value(v)?; }
                    }
                }
            }
            ArrayWindow { array, start, count } => {
                self.value(array)?;
                self.value(start)?;
                self.value(Rc::make_mut(count))?;
            }
            ArrayWithPrefix { original, prefix } => { self.value(original)?; self.value(prefix)?; }
            HashSearch { hash, query, .. } => { self.value(hash)?; self.value(query)?; }
            HashPairs { hash, .. } | HashValues { hash, .. } | HashFromPairs { pairs: hash }
            | SharedArrayContents { array: hash, .. } => self.value(hash)?,
            RegionValue { event, .. } => {
                let (owner, node) = crate::return_region::native_event_parts(*event)?;
                *event = crate::return_region::native_event(self.callee(owner)?, node).ok()?;
            }
            HashShiftSlot { event, .. } | NativeValue { event, .. } | HostSlot { event, .. } | HandlerValue { event, .. } | CollectionSlot { event, .. }
            | ScannerCount { event } | HashReadSlot { event, .. } | Clock { event } => self.event(event)?,
            AddressText(_) | TextParameter(_) => return None,
        }
        Some(())
    }

    fn allocations(&self, allocations: &mut [Allocation]) -> Option<()> {
        for entry in allocations {
            match entry {
                Allocation::Instance { event, items, .. } | Allocation::Array { event, items, .. } | Allocation::Hash { event, pairs: items, .. } => {
                    self.event(event)?;
                    self.values(items)?;
                }
                Allocation::Binding { event, fields } | Allocation::Exception { event, fields } => {
                    self.event(event)?;
                    self.values(fields)?;
                }
                Allocation::SplitArray { event, source } | Allocation::ArrayCopy { event, source, .. }
                | Allocation::HashCopy { event, source } => {
                    self.event(event)?;
                    self.value(source)?;
                }
            }
        }
        Some(())
    }

    fn host(&self, call: &mut Rc<crate::host::Invocation>) -> Option<()> {
        let call = Rc::make_mut(call);
        if call.continue_with.is_some() || call.substitution.is_some() { return None; }
        self.event(&mut call.event)?;
        for arg in &mut call.args { self.value(&mut arg.value)?; }
        for output in &mut call.outputs { self.value(&mut output.value)?; }
        self.value(&mut call.result)?;
        self.value(&mut call.error)?;
        if let Some(span) = &mut call.expected_span { self.value(span)?; }
        Some(())
    }

    fn action(&self, action: &mut Rc<Action>) -> Option<()> {
        match Rc::make_mut(action) {
            Action::NativeCall { function, event, args, trace, allocations, .. } => {
                self.allocations(allocations)?;
                *function = self.callee(*function)?;
                self.event(event)?;
                self.values(args)?;
                self.value(trace)?;
            }
            Action::InspectCollection { event, value } | Action::Snapshot { event, value } | Action::ReadBinding { event, binding: value, .. }
            | Action::ReadExceptionBinding { event, binding: value }
            | Action::DeleteBinding { event, binding: value } => {
                self.event(event)?;
                self.value(value)?;
            }
            Action::WriteBinding { binding, value, tag, allocations } => {
                self.value(binding)?;
                self.value(value)?;
                if let Some(t) = tag { self.value(t)?; }
                self.allocations(allocations)?;
            }
            Action::FreshCollection { allocations } | Action::Materialize { allocations } =>
                self.allocations(allocations)?,
            Action::HandlerValues { event, values } | Action::Scanner { event, args: values, .. } => {
                self.event(event)?;
                self.values(values)?;
            }
            Action::Read { event, hash, key, .. } | Action::Delete { event, hash, key }
            | Action::JoinArray { event, array: hash, separator: key }
            | Action::ArrayAt { event, array: hash, index: key } => {
                self.event(event)?;
                self.value(hash)?;
                self.value(key)?;
            }
            Action::Count { event, hash, .. } | Action::Copy { event, hash, .. }
            | Action::ShiftHash { event, hash } | Action::LastArray { event, array: hash }
            | Action::ShiftArray { event, array: hash } | Action::PopArray { event, array: hash }
            | Action::EditArray { event, array: hash, .. } => {
                self.event(event)?;
                self.value(hash)?;
            }
            Action::FreezeString { event, value } => {
                if let Some(id) = event { self.event(id)?; }
                self.value(value)?;
            }
            Action::RetagString { target, .. } | Action::Clear { hash: target }
            | Action::FreezeCollection { value: target } => self.value(target)?,
            Action::StoreField { row, value, allocations, .. } => {
                self.allocations(allocations)?;
                self.value(row)?;
                self.value(value)?;
            }
            Action::ReplaceString { target, source, .. } => {
                self.value(target)?;
                self.value(source)?;
            }
            Action::ExceptionCause { target, value, allocations } => {
                self.value(target)?;
                self.value(value)?;
                self.allocations(allocations)?;
            }
            Action::Write { hash, pair, current_key, allocations } => {
                self.value(hash)?;
                self.value(pair)?;
                if let Some(key) = current_key { *key = self.slot(*key)?; }
                self.allocations(allocations)?;
            }
            Action::ClearArray { array } => { self.value(array)?; }
            Action::ConcatArray { array, source } => { self.value(array)?; self.value(source)?; }
            Action::PushArray { array, items, allocations } => {
                self.value(array)?;
                self.values(items)?;
                self.allocations(allocations)?;
            }
            Action::Merge { hash, inputs, allocations, .. } => {
                use crate::runtime_hashes::MergeInput;
                self.value(hash)?;
                for input in inputs {
                    match input {
                        MergeInput::Hash(v) | MergeInput::StoredEntries(v) => self.value(v)?,
                        MergeInput::Pairs(values) => self.values(values)?,
                    }
                }
                self.allocations(allocations)?;
            }
        }
        Some(())
    }

    fn iteration(&self, iter: &mut crate::plan::ArrayEach) -> Option<()> {
        use crate::plan::{EachNode, HashInitializer};
        self.value(&mut iter.array)?;
        iter.parameter = self.slot(iter.parameter)?;
        if let Some(v) = &mut iter.input_start { self.value(v)?; }
        if let Some(hash) = &mut iter.hash {
            match hash {
                HashInitializer::Existing(v) => self.value(v)?,
                HashInitializer::New(items) | HashInitializer::NewParams(items)
                | HashInitializer::NewIndifferent(items) => self.values(items)?,
            }
        }
        for node in &mut iter.nodes {
            match node {
                EachNode::Jump(_) | EachNode::Invalid => {}
                EachNode::Advance { append, cursor } => {
                    for v in [append, cursor].into_iter().flatten() { self.value(v)?; }
                }
                EachNode::Stop { append, cursor, value, .. } => {
                    for v in [append, cursor, value].into_iter().flatten() { self.value(v)?; }
                }
                EachNode::Host { call, .. } => self.host(call)?,
                EachNode::Hash { action, .. } => self.action(action)?,
                EachNode::Loop { iteration, .. } => self.iteration(Rc::make_mut(iteration))?,
                EachNode::Branch { test, .. } => self.value(test)?,
            }
        }
        Some(())
    }

    fn plan(&self, plan: &mut Plan) -> Option<()> {
        if !plan.native_functions.is_empty() || !plan.ordered_hash_iterations.is_empty()
            || !plan.rack_responses.is_empty() || !plan.iterator_materializations.is_empty()
            || plan.native_exit_array_shapes.values().any(|shape| !shape.scalar_only()) { return None; }
        plan.hash_promotion_guards = plan.hash_promotion_guards.iter().map(|&id| self.slot(id)).collect::<Option<_>>()?;
        let valid = std::cell::Cell::new(true);
        let mut relocate_state = crate::plan::state_mapper(|v| {
            if self.value(v).is_none() { valid.set(false); }
        });
        for node in &mut plan.nodes {
            match node {
                Node::Jump(_) | Node::RegionExit(_) | Node::Region { .. } => {}
                Node::Branch { test, .. } | Node::RegionReturn(test) => self.value(test)?,
                Node::Host { call, .. } => self.host(call)?,
                Node::IteratorHash { action, .. } => self.action(action)?,
                Node::ArrayEach { iteration, .. } => self.iteration(Rc::make_mut(iteration))?,
                Node::Exit(exit) => {
                    let exit = Rc::make_mut(exit);
                    for effect in &mut exit.effects {
                        match effect {
                            crate::plan::Effect::Barrier => {}
                            crate::plan::Effect::HeapSet { target, key, value } => {
                                self.value(target)?;
                                self.value(key)?;
                                self.value(value)?;
                            }
                            crate::plan::Effect::Call { .. } => return None,
                        }
                    }
                    let (Completion::Return(v) | Completion::Raise(v) | Completion::Control(v)) = &mut exit.completion;
                    self.value(v)?;
                    let state = &mut exit.state;
                    if state.string_write_end != 0 {
                        state.string_write_end = self.boundary(ExprId(state.string_write_end as u32))?.0 as usize;
                    }
                    if !state.code.is_empty() { return None; }
                    for (&key, object) in &state.heap.clone() {
                        if matches!(object.kind.as_str(), "BoundMethod" | "UnboundMethod") {
                            let id = object.data.get(5)?.small().ok()?;
                            if id >= 0 {
                                let new = self.links.as_ref()?.current(id as u64).ok()?.try_into().ok()?;
                                if new != id {
                                    Rc::make_mut(state.heap.get_mut(&key)?).data[5] = Value::int(new);
                                }
                            }
                        }
                    }
                    relocate_state(state);
                    if !valid.get() { return None; }
                }
                _ => return None,
            }
        }
        Some(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::expr::{PureOp, Types};

    fn parameter(arena: &mut Expressions) -> Value {
        arena.fresh(Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false }, Types::INT)
    }

    #[test]
    fn a_smaller_prefix_preserves_scope_interning_and_the_new_callers_facts() {
        let mut old = Expressions::default();
        parameter(&mut old);
        old.saved_strings.insert(ExprId(0));
        parameter(&mut old);
        let input = parameter(&mut old);
        let entry = old.checkpoint();
        old.scope = Some(ExprId(2));
        old.fresh(Expr::Copy { value: input.clone() }, Types::INT);
        old.frozen_strings.insert(ExprId(3));
        old.row_shapes.insert(ExprId(3), crate::host::Scalar::Bool);
        old.return_choices.insert(ExprId(3));
        old.intern(Expr::Apply { op: PureOp::Add, args: vec![input, Value::int(1)] }, Types::INT);
        let mut new = Expressions::default();
        parameter(&mut new);
        new.backtraces.insert(ExprId(0));
        let actual = parameter(&mut new);
        let slots = Slots { links: None, imports: BTreeMap::new(), external: BTreeMap::new(), from: ExprId(2), to: ExprId(1), end: 5, first: 7, target: 2, count: 2 };
        let tail = new.bind_tail(&old, &entry, &old.checkpoint(), slots.from, slots.to,
            |id| slots.boundary(id), |expr| slots.expression(expr)).unwrap();
        assert_eq!(new.nodes.len(), 2);
        tail.install(&mut new);
        assert_eq!(new.scopes[&ExprId(2)], ExprId(1));
        assert!(new.backtraces.contains(&ExprId(0)));
        assert!(new.saved_strings.is_empty());
        assert!(new.frozen_strings.contains(&ExprId(2)));
        assert_eq!(new.row_shapes[&ExprId(2)], crate::host::Scalar::Bool);
        assert!(new.return_choices.contains(&ExprId(2)));
        let repeated = new.intern(Expr::Apply { op: PureOp::Add, args: vec![actual, Value::int(1)] }, Types::INT);
        assert_eq!(repeated, Value::Dynamic { id: ExprId(3), types: Types::INT });
        assert_eq!(new.nodes.len(), 4);
        assert_eq!(slots.callee(8), Some(3));
        assert_eq!(slots.callee(6), None);
        assert_eq!(slots.callee(9), None);
    }

    #[test]
    fn an_import_follows_its_operands_and_requires_the_same_header_facts() {
        let mut old = Expressions::default();
        let body = crate::request_resources::body(&mut old, true);
        let mut value = old.intern(Expr::InputLength { value: body }, Types::INT);
        parameter(&mut old);
        let entry = old.checkpoint();
        let mut new = Expressions::default();
        parameter(&mut new);
        let moved = crate::request_resources::body(&mut new, true);
        let expected = new.intern(Expr::InputLength { value: moved }, Types::INT);
        parameter(&mut new);
        let mut slots = Slots {
            links: None, imports: BTreeMap::new(), external: BTreeMap::from([(2, 5)]),
            from: ExprId(3), to: ExprId(4), end: 4, first: 4, target: 6, count: 1,
        };
        slots.bind_imports(&old, &entry, &new);
        slots.value(&mut value).unwrap();
        assert_eq!(value, expected);
        assert_eq!(slots.callee(2), Some(5));
        assert_eq!(slots.callee(3), None);
        new.frozen_strings.insert(ExprId(1));
        slots.imports.clear();
        slots.bind_imports(&old, &entry, &new);
        assert!(slots.imports.is_empty());
    }

    #[test]
    fn exits_share_a_relocated_table_but_a_changed_branch_is_checked_again() {
        use crate::{plan::Exit, state::State};

        let item = |id| Value::Dynamic { id: ExprId(id), types: Types::INT };
        let slots = Slots {
            links: None, imports: BTreeMap::new(), external: BTreeMap::new(),
            from: ExprId(4), to: ExprId(8), end: 7, first: 0, target: 0, count: 1,
        };
        let mut state = State::default();
        state.env.insert(item(4), item(5));
        state.assumptions.insert(item(4), Value::Bool(true));
        state.frozen_bytes.insert(Value::Saved(1));
        let (object, state) = state.allocate("Box", "Instance", Default::default(), vec![item(4)]);
        let (fixed, state) = state.allocate("Box", "Instance", Default::default(), vec![Value::Nil]);
        let mut branch = state.write(&fixed, "@n", item(6)).unwrap();
        branch.env.insert(item(4), item(6));
        let exit = |state| Node::Exit(Rc::new(Exit {
            completion: Completion::Return(Value::Nil), state, effects: vec![],
        }));
        let mut plan = Plan {
            nodes: vec![exit(state.clone()), exit(state.clone()), exit(branch.clone())], ..Default::default()
        };
        slots.plan(&mut plan).unwrap();
        let [Node::Exit(a), Node::Exit(b), Node::Exit(c)] = plan.nodes.as_slice() else { panic!() };
        assert!(a.state.env.ptr_eq(&b.state.env));
        assert!(b.state.assumptions.ptr_eq(&c.state.assumptions));
        assert!(a.state.heap.ptr_eq(&b.state.heap));
        assert!(a.state.frozen_bytes.ptr_eq(&state.frozen_bytes));
        assert!(a.state.runtime_arrays.ptr_eq(&state.runtime_arrays));
        assert!(Rc::ptr_eq(a.state.object_ref(&fixed).unwrap(), state.object_ref(&fixed).unwrap()));
        assert!(Rc::ptr_eq(b.state.object_ref(&object).unwrap(), c.state.object_ref(&object).unwrap()));
        assert_eq!(state.object(&object).unwrap().data, [item(4)]);
        assert_eq!(a.state.object(&object).unwrap().data, [item(8)]);
        assert_eq!(a.state.env[&item(8)], item(9));
        assert_eq!(c.state.env[&item(8)], item(10));
        assert_eq!(c.state.object(&fixed).unwrap().ivars["@n"], item(10));

        // The same local ID now contains an unresolved caller reference.
        let bad = branch.write(&object, "@n", item(2)).unwrap();
        let mut plan = Plan { nodes: vec![exit(branch), exit(bad)], ..Default::default() };
        assert!(slots.plan(&mut plan).is_none());
    }

    #[test]
    fn blocks_and_iteration_operands_move_but_local_frames_and_sentinels_do_not() {
        use crate::plan::{ArrayEach, EachNode};
        use crate::ids::NodeId;
        let image = |id| crate::world::World::new(serde_json::json!({
            "classes": {}, "objects": [], "methods":{"A#run":1},
            "ireps":[{"id":1,"children":[id]}, {"id":id}]
        })).unwrap();
        let links = Definitions::capture(&image(7)).link(&image(10));
        let slots = Slots {
            links: Some(Rc::new(links)), imports: BTreeMap::new(), external: BTreeMap::new(),
            from: ExprId(3), to: ExprId(8), end: 9, first: 1, target: 2, count: 1,
        };
        let item = |id| Value::Dynamic { id: ExprId(id), types: Types::INT };
        let block = |rid, id| Value::Block {
            rid, receiver: Box::new(item(id)), incoming: Box::new(Value::Nil),
            frame: 7, copy: Some(7), strict: false,
        };
        let mut retained = block(7, 4);
        slots.value(&mut retained).unwrap();
        assert_eq!(retained, block(10, 9));
        let mut iter = ArrayEach {
            array: item(3), hash_input: false, shared_array_input: false, reverse: false,
            in_place: None, indexed: false, input_start: None, hash: None, collect: true, shared_output: false,
            parameter: ExprId(4), root: NodeId(0),
            nodes: vec![EachNode::Advance { append: Some(item(5)), cursor: None }],
        };
        slots.iteration(&mut iter).unwrap();
        assert_eq!(iter.parameter, ExprId(9));
        assert_eq!(iter.array, item(8));
        let EachNode::Advance { append, .. } = &iter.nodes[0] else { panic!() };
        assert_eq!(*append, Some(item(10)));
        let mut root = Expr::CollectionSlot { event: u32::MAX, values: None };
        let original = root.clone();
        slots.expression(&mut root).unwrap();
        assert_eq!(root, original);
    }

    #[test]
    fn region_results_follow_the_function_but_keep_the_local_node() {
        use crate::{ids::NodeId, return_region::native_event};
        let slots = Slots { links: None, imports: BTreeMap::new(), external: BTreeMap::new(),
            from: ExprId(4), to: ExprId(11), end: 12, first: 33, target: 31, count: 2 };
        let region = |event| Expr::RegionValue {
            event, alphabet: None, field: Some(2), modes: Default::default(), integer_bounds: None,
        };
        let result = |owner| region(native_event(owner, NodeId(24)).unwrap());
        let mut value = result(34);
        slots.expression(&mut value).unwrap();
        assert_eq!(value, result(32));
        assert!(slots.expression(&mut result(32)).is_none());
        assert!(slots.expression(&mut region(7)).is_none());
    }

    #[test]
    fn an_exception_identity_tracks_the_relocated_event_without_changing_ruby_integers() {
        let slots = Slots { links: None, imports: BTreeMap::new(), external: BTreeMap::new(), from: ExprId(4), to: ExprId(11), end: 12, first: 2, target: 0, count: 1 };
        let identity = |event| Value::Record("handler-error".into(), Rc::new(vec![Value::int(event)]));
        let mut args = [identity(7), Value::int(7), Value::Saved(7)];
        slots.values(&mut args).unwrap();
        assert_eq!(args, [identity(14), Value::int(7), Value::Saved(7)]);
        assert!(slots.value(&mut identity(1)).is_none());
    }

    #[test]
    fn borrowing_an_outer_expression_or_mutating_caller_metadata_forces_analysis() {
        let mut old = Expressions::default();
        let outer = parameter(&mut old);
        parameter(&mut old);
        let entry = old.checkpoint();
        old.fresh(Expr::Copy { value: outer }, Types::INT);
        let mut new = Expressions::default();
        parameter(&mut new);
        let untouched = new.clone();
        let slots = Slots { links: None, imports: BTreeMap::new(), external: BTreeMap::new(), from: ExprId(1), to: ExprId(0), end: 3, first: 0, target: 0, count: 1 };
        let attempt = |arena: &Expressions| {
            new.bind_tail(arena, &entry, &arena.checkpoint(), slots.from, slots.to,
                |id| slots.boundary(id), |expr| slots.expression(expr)).err()
        };
        assert_eq!(attempt(&old), Some("expression_dependency"));
        old.saved_strings.insert(ExprId(0));
        assert_eq!(attempt(&old), Some("caller_write"));
        assert_eq!(new, untouched);
    }
}
