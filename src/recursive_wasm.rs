// Native recursion uses ordinary Wasm calls and locals. Mutable event slots are
// saved on entry and restored on every return, so a recursive activation cannot
// overwrite its caller's intermediate values. Heap writes intentionally survive.
#[chiburu_wasm_templates::lower]
fn status_range(status: &Code, first: u32, last: u32) -> Code {
    if first == last {
        format!("(i32.eq {status} (i32.const {first}))")
    } else {
        format!("(i32.le_u (i32.sub {status} (i32.const {first})) (i32.const {}))", last - first)
    }
}

#[chiburu_wasm_templates::lower]
impl Emitter<'_> {
    fn native_fragment(
        &mut self, fragments: Option<&mut BTreeMap<usize, Code>>, id: usize, targets: &[Code],
        emit: impl FnOnce(&mut Self, &[Code]) -> R<Code>,
    ) -> R<Code> {
        let Some(fragments) = fragments else { return emit(self, targets) };
        // Variants use the same event slots and helpers. Emit those
        // definitions once with facts valid at every entry to the block.
        let placeholder = |index| format!("@native-edge:{index}@");
        let code = match fragments.entry(id) {
            std::collections::btree_map::Entry::Occupied(found) => found.into_mut(),
            std::collections::btree_map::Entry::Vacant(missing) => {
                let labels = (0..targets.len()).map(|i|Code::from(placeholder(i))).collect::<Vec<_>>();
                let presence = std::mem::take(&mut self.presence);
                let result = emit(self, &labels);
                self.presence = presence;
                missing.insert(result?)
            }
        };
        Ok(targets.iter().enumerate().fold(code.clone(), |code, (index, target)| {
            code.replace(&placeholder(index), target)
        }))
    }

    fn recursive_function(
        &mut self, function: &crate::recursive_methods::Function, suffix: &str,
        guard_values: Option<&crate::native_specialization::Guards>,
        mut fragments: Option<&mut BTreeMap<usize, Code>>,
    ) -> R<Code> {
        use crate::native_cfg::Payload;
        let plan = function
            .body
            .as_ref()
            .ok_or_else(|| format!("recursive body is not stable for {} ({:?}, irep {})", function.id, function.entry, function.rid))?;
        let root = plan.root.ok_or("recursive entry missing")?.0 as usize;
        let value_only = self.native_return_abi.value_only_functions.contains(&function.id);
        let mut enclosing = BTreeMap::new();
        let mut pending = vec![(root, None)];
        while let Some((id, region)) = pending.pop() {
            if let Some(previous) = enclosing.insert(id, region) {
                if previous != region {
                    return Err("native region has incompatible continuations".into());
                }
                continue;
            }
            let mut follow = |target: NodeId| pending.push((target.0 as usize, region));
            match &plan.nodes[id] {
                Node::Jump(next) | Node::IteratorHash { next, .. } => follow(*next),
                Node::Branch { yes, no, .. } => { follow(*yes); follow(*no); }
                Node::Host { success, error, range, .. } => {
                    follow(*success); follow(*error); follow(*range);
                }
                Node::ArrayEach { next, failures, .. } => {
                    follow(*next);
                    failures.iter().copied().for_each(follow);
                }
                Node::Region { entry, next, failures } => {
                    next.iter().chain(failures).copied().for_each(follow);
                    pending.push((entry.0 as usize, Some(id)));
                }
                _ => {}
            }
        }
        let continuation = |id: usize, failure: Option<usize>| -> R<(usize, NodeId)> {
            let region = enclosing[&id].ok_or("native region exit has no owner")?;
            let Node::Region { next, failures, .. } = &plan.nodes[region] else {
                return Err("invalid native region owner".into());
            };
            let next = match failure {
                Some(index) => failures.get(index).copied(),
                None => *next,
            }.ok_or("native region exit has no continuation")?;
            Ok((region, next))
        };
        let successors = |id: usize| -> R<Vec<usize>> {
            let node = &plan.nodes[id];
            Ok(match node {
                Node::Jump(next) | Node::IteratorHash { next, .. } => vec![next.0 as usize],
                Node::Branch { yes, no, .. } => vec![yes.0 as usize, no.0 as usize],
                Node::Host {
                    success,
                    error,
                    range,
                    ..
                } => vec![success.0 as usize, error.0 as usize, range.0 as usize],
                Node::ArrayEach { next, failures, .. } => std::iter::once(next)
                    .chain(failures)
                    .map(|n| n.0 as usize)
                    .collect(),
                Node::Exit(_) | Node::RegionExit(usize::MAX) => vec![],
                Node::Region { entry, .. } => vec![entry.0 as usize],
                Node::RegionReturn(_) => vec![continuation(id, None)?.1.0 as usize],
                Node::RegionExit(index) => vec![continuation(id, Some(*index))?.1.0 as usize],
                _ => return Err("recursive native CFG contains an unsupported endpoint".into()),
            })
        };
        let mut live = BTreeSet::new();
        let mut pending = vec![root];
        while let Some(id) = pending.pop() {
            if live.insert(id) {
                pending.extend(successors(id)?);
            }
        }
        let edges = live.iter().map(|&id| Ok((id, successors(id)?)))
            .collect::<R<BTreeMap<_, _>>>()?;
        let terminals = live.iter().filter_map(|&id| {
            let Node::Exit(exit) = &plan.nodes[id] else { return None; };
            Some(self.native_terminal(function, exit).map(|terminal| (id, terminal)))
        }).collect::<R<BTreeMap<_, _>>>()?;
        let graph = crate::native_cfg::Layout::build(
            &plan.nodes, root, &edges, &enclosing, terminals, &self.app.plan.expressions.borrow(), &mut self.native_cfg,
            guard_values,
        )?;
        self.native_cfg.functions.push(crate::native_cfg::BodyReport {
            entry: function.entry.clone(),
            record: function.rid,
            blocks_before: edges.len(),
            blocks_after: graph.order.len(),
            branches_after: graph.order.iter().filter(|&&id| matches!(plan.nodes[id], Node::Branch { .. })).count(),
            host_sites_after: graph.order.iter().filter(|&&id| matches!(plan.nodes[id], Node::Host { .. })).count(),
        });
        let root = graph.root;
        let order = &graph.order;
        let presence = crate::lower_presence::solve(&self.expressions(), plan.nodes.len(), root, |id| {
            let (test, barrier) = crate::lower_presence::node(&plan.nodes[id]);
            let targets = &graph.edges[&id];
            (test.filter(|_| targets.len() == 2), barrier, targets.clone())
        });
        self.active_parameters = function.parameters.iter().map(|p| p.0).collect();
        let signature = function.parameters.iter()
            .map(|p| format!("(param $p{} i32)", p.0)).collect::<Code>();
        let locals = "(local $native_s i32)(local $native_v i32)(local $native_error i32)(local $host_reply i32)(local $s i32)(local $array i32)(local $length i32)(local $i i32)";
        let mut globals = BTreeSet::new();
        let mut render = |emitter: &mut Self, id: usize, transfer: &dyn Fn(NodeId) -> Code,
                      locals: &mut Code, globals: &mut BTreeSet<String>| -> R<Code> {
            emitter.presence = presence[id].clone();
            let node = &plan.nodes[id];
            native_node_globals(node, globals, &emitter.native_return_abi.value_only_functions);
            let targets = || graph.targets(id);
            Ok(match node {
                Node::Jump(_) => transfer(targets().next().unwrap()),
                Node::RegionExit(usize::MAX) => "unreachable".into(),
                Node::Region { next, .. } => {
                    if next.is_some() {
                        let event = crate::return_region::native_event(function.id, NodeId(id as u32))?;
                        globals.insert(format!("region{event}"));
                        emitter.native_fragment(fragments.as_deref_mut(), id, &[], |emitter, _| {
                            emitter.host_functions.push_str(&format!("(global $region{event} (mut i32)(i32.const 0))"));
                            Ok(Code::new())
                        })?;
                    }
                    transfer(targets().next().unwrap())
                }
                Node::RegionReturn(value) => {
                    let (region, _) = continuation(id, None)?;
                    let event = crate::return_region::native_event(function.id, NodeId(region as u32))?;
                    format!("(global.set $region{event} {}){}", emitter.value(value)?, transfer(targets().next().unwrap()))
                }
                Node::RegionExit(_) => transfer(targets().next().unwrap()),
                Node::IteratorHash { action, .. } => {
                    let action = emitter.native_fragment(fragments.as_deref_mut(), id, &[], |emitter, _| emitter.hash_action(action))?;
                    format!("{action}{}", transfer(targets().next().unwrap()))
                }
                Node::Branch { test, .. } => {
                    let test = emitter.condition(test)?;
                    if let Some(&(status, [yes, no])) = graph.value_joins.get(&id) {
                        let (Payload::Value(yes), Payload::Value(no)) =
                            (&graph.terminals[&yes].payload, &graph.terminals[&no].payload)
                        else { unreachable!("only direct terminal values can be selected") };
                        let yes = emitter.value(yes)?;
                        let no = emitter.value(no)?;
                        let value = format!("(if (result i32) {test}(then {yes})(else {no}))");
                        if value_only {
                            format!("(return {value})")
                        } else if function.environment {
                            format!("(return (i32.const {status}) {value})")
                        } else {
                            format!("(local.set $native_v {value})(local.set $native_s (i32.const {status}))(br $native_done)")
                        }
                    } else {
                        match targets().collect::<Vec<_>>().as_slice() {
                            [target] => format!("(drop {test}){}", transfer(*target)),
                            [yes, no] => format!("(if {test}(then {})(else {}))", transfer(*yes), transfer(*no)),
                            _ => return Err("invalid native branch".into()),
                        }
                    }
                }
                Node::Host { call, .. } => {
                    let targets: Vec<_> = targets().map(transfer).collect();
                    emitter.native_fragment(fragments.as_deref_mut(), id, &targets, |emitter, targets| {
                        let [success, error, range] = targets else { return Err("invalid native host edges".into()) };
                        if let Some((definitions, code)) = emitter.regexp_transfer(
                            call, "$s", success, error, range, &"unreachable",
                        )? {
                            emitter.host_functions.push_str(&definitions);
                            return Ok(code);
                        }
                        let helper = emitter.host(call, None)?;
                        emitter.host_functions.push_str(&helper);
                        let args = emitter.active_parameters.iter().map(|p| format!("(local.get $p{p})")).collect::<Code>();
                        Ok(format!("(local.set $s (call $h{} {args}))
                            (if (i32.eqz (local.get $s))(then {}))
                            (if (i32.eq (local.get $s)(i32.const 1))(then {}))
                            (if (i32.eq (local.get $s)(i32.const 2))(then {}))unreachable",
                            call.event, success, error, range))
                    })?
                }
                Node::ArrayEach { iteration, .. } => {
                    locals.push_str(&format!("(local $p{} i32)", iteration.parameter.0));
                    let targets: Vec<_> = targets().map(transfer).collect();
                    emitter.native_fragment(fragments.as_deref_mut(), id, &targets, |emitter, targets| {
                        let (next, failures) = targets.split_first().ok_or("native iterator has no continuation")?;
                        emitter.array_each_targets(iteration, next.clone(), failures.to_vec(), "unreachable".into())
                    })?
                }
                Node::Exit(_) => {
                    let terminal = &graph.terminals[&id];
                    let status = (!value_only).then(|| emitter.native_terminal_status(&terminal.status)).transpose()?;
                    let payload = match &terminal.payload {
                        Payload::Value(value) => emitter.value(value)?,
                        Payload::BoxException { message, backtrace } => {
                            let message = emitter.value(message)?;
                            let trace = emitter.value(backtrace)?;
                            format!("(block (result i32)
                                (local.set $native_error (call $alloc (i32.const 16)))
                                (i32.store (local.get $native_error)(i32.const 12))
                                (i32.store offset=4 (local.get $native_error){message})
                                (i32.store offset=8 (local.get $native_error){trace})
                                (i32.store offset=12 (local.get $native_error)(i32.const 0))
                                (local.get $native_error))")
                        }
                    };
                    match status {
                        None => format!("(return {payload})"),
                        Some(status) if function.environment => format!("(return {status} {payload})"),
                        Some(status) => format!("(local.set $native_s {status})(local.set $native_v {payload})(br $native_done)"),
                    }
                }
                _ => return Err("unsupported recursive instruction".into()),
            })
        };
        // A request method can return directly from any continuation. A
        // recursive frame must restore its own temporaries before returning.
        let indices: BTreeMap<_, _> = order.iter().enumerate().map(|(new, old)| (*old, new)).collect();
        let edges: Vec<Vec<_>> = order.iter().map(|id| {
            graph.edges[id].iter().map(|target| indices[target]).collect()
        }).collect();
        let name = format!("$native{}{suffix}", function.id);
        if let Some((parts, owners)) = function.environment.then(||
            crate::cfg_structure::native_regions(indices[&root], &edges)).flatten()
        {
            let args = function.parameters.iter().map(|p| format!("(local.get $p{})", p.0)).collect::<Code>();
            let result = if value_only { "(result i32)" } else { "(result i32 i32)" };
            let mut bodies = Code::new();
            let mut local = vec![0; order.len()];
            for (i, part) in parts.iter().enumerate() {
                for (position, &block) in part.blocks.iter().enumerate() { local[block] = position; }
                let intra: Vec<Vec<_>> = part.blocks.iter().map(|&id| {
                    edges[id].iter().filter(|&&dst| owners[dst] == Some(i)).map(|&dst| local[dst]).collect()
                }).collect();
                let steps = crate::cfg_regions::structure(0, &intra)?;
                let transfer = |id: NodeId| {
                    let target = indices[&(id.0 as usize)];
                    if owners[target] == Some(i) {
                        format!("(br $cfg{})", local[target])
                    } else {
                        let next = owners[target].unwrap();
                        debug_assert_eq!(target, parts[next].blocks[0]);
                        format!("(return (call {name}_part{next} {args}))")
                    }
                };
                let mut locals = locals.to_owned();
                let code = crate::cfg_regions::emit(&steps, |id|
                    render(self, order[part.blocks[id]], &transfer, &mut locals, &mut globals))?;
                let part_name = if i == 0 { name.clone() } else { format!("{name}_part{i}") };
                bodies.push_str(&format!("(func {part_name} {signature}{result}{locals}{code} unreachable)"));
            }
            self.active_parameters.clear();
            return Ok(bodies);
        }
        let steps = crate::cfg_regions::structure(indices[&root], &edges)?;
        let transfer = |id: NodeId| format!("(br $cfg{})", indices[&(id.0 as usize)]);
        let mut locals = locals.to_owned();
        let code = crate::cfg_regions::emit(&steps, |id| render(self, order[id], &transfer, &mut locals, &mut globals))?;
        self.active_parameters.clear();
        if function.environment {
            let result = if value_only { "(result i32)" } else { "(result i32 i32)" };
            return Ok(format!("(func {name} {signature}{result}{locals}{code} unreachable)"));
        }
        let mut save = Code::new();
        let mut restore = Code::new();
        for (index, global) in globals.into_iter().enumerate() {
            locals.push_str(&format!("(local $saved{index} i32)"));
            save.push_str(&format!("(local.set $saved{index} (global.get ${global}))"));
            restore.push_str(&format!("(global.set ${global} (local.get $saved{index}))"));
        }
        Ok(format!("(func {name} {signature}(result i32 i32){locals}{save}(block $native_done {code} unreachable){restore}(local.get $native_s)(local.get $native_v))"))
    }
    fn native_status_event(&self, value: &Value) -> Option<u32> {
        let Value::Dynamic { id, .. } = value else { return None };
        match &self.expressions().nodes[id.0 as usize] {
            Expr::NativeValue { event, field: 1, .. } => Some(*event),
            _ => None,
        }
    }

    fn native_status_operand(&self, event: u32) -> Code {
        if self.native_return_abi.has_fixed_zero_status(event) {
            "(i32.const 0)".into()
        } else {
            format!("(global.get $native_status{event})")
        }
    }

    fn native_status(&mut self, value: &Value) -> R<Code> {
        match self.native_status_event(value) {
            Some(event) => Ok(self.native_status_operand(event)),
            None => self.array_i32(value),
        }
    }

    fn native_status_test(&mut self, source: &Value, mut codes: Vec<u32>) -> R<Code> {
        let (status, direct) = match self.native_status_event(source) {
            Some(event) => (self.native_status_operand(event), true),
            None => (self.array_i32(source)?, false),
        };
        let tests = |codes: Vec<u32>| {
            let mut items = codes.into_iter().map(|code| status_range(&status, code, code));
            let first = items.next().ok_or("empty native status test")?;
            Ok(items.fold(first, |left, right| format!("(i32.or {left} {right})")))
        };
        // Only direct reads of the status slot can be merged here. The
        // generic expression path keeps its previous evaluation order.
        if !direct {
            return tests(codes);
        }
        codes.sort_unstable();
        codes.dedup();
        let first = *codes.first().ok_or("empty native status test")?;
        let last = *codes.last().unwrap();
        let width = last - first;
        if width as usize == codes.len() - 1 {
            return Ok(status_range(&status, first, last));
        }
        if codes.len() <= 2 {
            return tests(codes);
        }
        let next = self.native_status_sets.len();
        let id = *self.native_status_sets.entry(codes.clone()).or_insert(next);
        if id == next {
            let body = if width < 64 {
                let mask = codes.into_iter().fold(0u64, |mask, code| mask | (1u64 << (code - first)));
                format!("(local $relative i32)
                    (i32.and
                      (i32.le_u (local.tee $relative (i32.sub (local.get $status) (i32.const {first}))) (i32.const {width}))
                      (i32.and (i32.wrap_i64 (i64.shr_u (i64.const {mask})
                        (i64.extend_i32_u (local.get $relative)))) (i32.const 1)))")
            } else {
                let mut ranges = Vec::<(u32, u32)>::new();
                for code in codes {
                    if let Some((_, end)) = ranges.last_mut().filter(|(_, end)| end.checked_add(1) == Some(code)) {
                        *end = code;
                    } else {
                        ranges.push((code, code));
                    }
                }
                let mut items = ranges.into_iter().map(|(start, end)| status_range(&"(local.get $status)", start, end));
                let first = items.next().unwrap();
                items.fold(first, |left, right| format!("(i32.or {left} {right})"))
            };
            self.host_functions.push_str(&format!("(func $native_status_set{id} (param $status i32) (result i32){body})"));
        }
        Ok(format!("(call $native_status_set{id} {status})"))
    }

    fn native_terminal_status(&mut self, status: &crate::native_cfg::Status) -> R<Code> {
        use crate::native_cfg::Status;
        let Status::Forward { source, mapping } = status else {
            let Status::Fixed(code) = status else { unreachable!() };
            return Ok(format!("(i32.const {code})"));
        };
        let (&(from, to), remaining) = mapping.split_last().ok_or("empty forwarded exception")?;
        if remaining.iter().all(|&(_, next)| next == to) {
            return Ok(format!("(i32.const {to})"));
        }
        let source = self.native_status(source)?;
        let delta = to.wrapping_sub(from) as i32;
        if remaining.iter().all(|&(from, to)| to.wrapping_sub(from) as i32 == delta) {
            return Ok(if delta == 0 { source } else {
                format!("(i32.add {source}(i32.const {delta}))")
            });
        }
        // Canonicalize the explicit cases while keeping the first match and
        // the original default. Call sites forwarding the same summary can
        // use one status translation even when their result slots differ.
        let mut entries = BTreeMap::new();
        for &(from, to) in remaining {
            entries.entry(from).or_insert(to);
        }
        let entries: Vec<_> = entries.into_iter().filter(|&(_, target)| target != to).collect();
        if entries.is_empty() {
            return Ok(format!("(block (result i32) (drop {source}) (i32.const {to}))"));
        }
        let next = self.native_status_maps.len();
        let id = *self.native_status_maps.entry((to, entries.clone())).or_insert(next);
        if id == next {
            let mut groups: Vec<(u32, u32, u32, bool)> = Vec::new();
            for (from, target) in entries {
                if let Some((start, end, first, linear)) = groups.last_mut() {
                    if end.checked_add(1) == Some(from) {
                        let same = target == *first;
                        let translated = target.wrapping_sub(from) == first.wrapping_sub(*start);
                        let extends = if *start == *end {
                            same || translated
                        } else if *linear {
                            translated
                        } else {
                            same
                        };
                        if extends {
                            *linear |= translated;
                            *end = from;
                            continue;
                        }
                    }
                }
                groups.push((from, from, target, false));
            }
            let mut result = format!("(i32.const {to})");
            let status = &"(local.get $status)";
            for (first, last, target, linear) in groups.into_iter().rev() {
                let replacement = if linear {
                    format!("(i32.add {status}(i32.const {}))", target.wrapping_sub(first))
                } else {
                    format!("(i32.const {target})")
                };
                result = format!("(select {replacement} {result} {})", status_range(status, first, last));
            }
            self.host_functions.push_str(&format!("(func $native_status_map{id} (param $status i32) (result i32){result})"));
        }
        Ok(format!("(call $native_status_map{id} {source})"))
    }

    fn native_error_status(
        &self, function: &crate::recursive_methods::Function, state: &crate::state::State,
        error: &Value, cause_writes: &[crate::shared_exceptions::CauseWrite],
    ) -> R<(u32, Option<Box<crate::native_arguments::Shape>>)> {
        let Value::Error { class, identity, cause, .. } = error else {
            return Err("recursive exception is not represented".into());
        };
        let arena = self.expressions();
        let shape = crate::native_arguments::describe_cause(&arena, state, cause, 0)
            .map_err(|error| format!("{error:?}"))?;
        let argument = crate::recursive_methods::raised_argument(identity, &function.arguments);
        let status = function.summary.errors.iter().find(|error| {
            &error.class == class && error.cause_writes == cause_writes && error.argument == argument
                && (error.cause == shape || arena.shared_string_retags
                    && crate::native_arguments::join_cause_encodings(error.cause.as_deref(), shape.as_deref())
                        .is_some_and(|joined| joined == error.cause))
        }).ok_or("recursive error missing from stable summary")?.status;
        Ok((status, shape))
    }

    fn native_terminal(
        &self, function: &crate::recursive_methods::Function, exit: &crate::plan::Exit,
    ) -> R<crate::native_cfg::Terminal> {
        use crate::{machine::Completion, native_cfg::{Payload, Status, Terminal}};
        let writes = || crate::shared_exceptions::CauseWrite::observe(
            &self.expressions(), &exit.state, &function.arguments,
        ).map_err(|error| format!("{error:?}"));
        Ok(match &exit.completion {
            Completion::Return(value) => {
                let status = function.summary.status_for_return(&writes()?)
                    .ok_or("recursive return missing from stable summary")?;
                let value = if function.opaque_return(value) { Value::Nil } else {
                    self.native_specializations.integer_return(&self.expressions(), function.id, value)
                        .unwrap_or_else(|| value.clone())
                };
                Terminal::value(status, value)
            }
            Completion::Raise(error @ Value::Error { message, identity, backtrace, .. }) => {
                let cause_writes = writes()?;
                let (status, shape) = self.native_error_status(function, &exit.state, error, &cause_writes)?;
                if let Some((pointer, _)) = crate::exceptions::native_parts(identity) {
                    Terminal::value(status, pointer.clone())
                } else if shape.is_none() {
                    Terminal { status: Status::Fixed(status), payload: Payload::BoxException {
                        message: message.as_ref().clone(), backtrace: backtrace.as_ref().clone(),
                    }}
                } else {
                    return Err("recursive error cause lacks a shared payload".into());
                }
            }
            Completion::Raise(error) => {
                let alternatives = crate::exception_union::Alternatives::exception(error)
                    .ok_or("recursive exception is not represented")?;
                let cases = alternatives.possible_in(&self.expressions(), &exit.state);
                let pointer = cases.first().and_then(|(_, error)|
                    crate::shared_exceptions::argument_pointer(error)).ok_or("forwarded exception needs a reference")?;
                let cause_writes = writes()?;
                let mut mapping = Vec::with_capacity(cases.len());
                for (code, error) in cases {
                    if crate::shared_exceptions::argument_pointer(error) != Some(pointer) {
                        return Err("forwarded exceptions have differing references".into());
                    }
                    let (mapped, _) = self.native_error_status(function, &exit.state, error, &cause_writes)?;
                    mapping.push((code, mapped));
                }
                Terminal {
                    status: Status::Forward { source: alternatives.status.clone(), mapping },
                    payload: Payload::Value(pointer.clone()),
                }
            }
            Completion::Control(Value::Transfer { kind, target, value }) if kind.as_ref() == "throw" => {
                let Value::Symbol(tag) = target.as_ref() else { return Err("native throw needs a Symbol".into()); };
                let status = function.summary.status_for_throw(tag)
                    .ok_or("native throw missing from stable summary")?;
                Terminal::value(status, value.as_ref().clone())
            }
            _ => return Err("recursive native completion not represented".into()),
        })
    }
}

fn native_action_globals(action: &crate::runtime_hashes::Action, globals: &mut BTreeSet<String>, value_only: &BTreeSet<usize>) {
    use crate::runtime_hashes::{Action, Allocation};
    let (event, allocations): (Option<u32>, &[Allocation]) = match action {
        Action::NativeCall {
            function, event, allocations, ..
        } => {
            if !value_only.contains(function) {
                globals.insert(format!("native_status{event}"));
            }
            (Some(*event), allocations)
        }
        Action::ClearArray { .. } | Action::ConcatArray { .. } => (None, &[]),
        Action::Materialize { allocations }
        | Action::FreshCollection { allocations }
        | Action::ExceptionCause { allocations, .. }
        | Action::Merge { allocations, .. }
        | Action::Write { allocations, .. }
        | Action::WriteBinding { allocations, .. }
        | Action::StoreField { allocations, .. } | Action::PushArray { allocations, .. } => (None, allocations),
        Action::HandlerValues { event, values } => {
            globals.extend((0..values.len()).map(|field| format!("handler{event}_{field}")));
            (None, &[])
        }
        Action::ReadExceptionBinding { event, .. } => {
            globals.insert(format!("handler{event}_0"));
            globals.insert(format!("handler{event}_1"));
            (None, &[])
        }
        Action::Scanner { event, .. } | Action::Snapshot { event, .. }
        | Action::Count { event, .. }
        | Action::Read { event, .. }
        | Action::ReadBinding { event, .. }
        | Action::DeleteBinding { event, .. }
        | Action::Delete { event, .. } | Action::ShiftHash { event, .. }
        | Action::Copy { event, .. }
        | Action::LastArray { event, .. }
        | Action::ArrayAt { event, .. }
        | Action::InspectCollection { event, .. } | Action::JoinArray { event, .. }
        | Action::PopArray { event, .. } | Action::ShiftArray { event, .. } | Action::EditArray { event, .. } => (Some(*event), &[]),
        Action::FreezeString { event, .. } => (*event, &[]),
        Action::ReplaceString { .. } | Action::RetagString { .. }
        | Action::Clear { .. } | Action::FreezeCollection { .. } => (None, &[]),
    };
    if let Some(event) = event {
        globals.insert(format!("hr{event}"));
    }
    for allocation in allocations {
        let (Allocation::Instance { event, .. } | Allocation::Array { event, .. } | Allocation::Hash { event, .. } | Allocation::HashCopy { event, .. }
            | Allocation::Exception { event, .. } | Allocation::Binding { event, .. }
            | Allocation::SplitArray { event, .. } | Allocation::ArrayCopy { event, .. }) = allocation;
        globals.insert(format!("hr{event}"));
    }
}

fn native_host_globals(call: &crate::host::Invocation, globals: &mut BTreeSet<String>) {
    if call.error_start.is_none() {
        globals.insert(format!("h{}_error", call.event));
    }
    if call.expected_wire.is_none() || call.chunked_uri {
        for i in 0..call.outputs.len() {
            globals.insert(format!("h{}_{i}", call.event));
        }
    }
}

fn native_node_globals(node: &Node, globals: &mut BTreeSet<String>, value_only: &BTreeSet<usize>) {
    match node {
        Node::IteratorHash { action, .. } => native_action_globals(action, globals, value_only),
        Node::Host { call, .. } => native_host_globals(call, globals),
        Node::ArrayEach { iteration, .. } => {
            globals.insert(format!("each{}_array", iteration.parameter.0));
            globals.insert(format!("each{}_value", iteration.parameter.0));
            if iteration.indexed || iteration.input_start.is_some() {
                globals.insert(format!("each{}_cursor", iteration.parameter.0));
            }
            iteration.walk_nodes(&mut |node| {
                match node {
                    EachNode::Hash { action, .. } => native_action_globals(action, globals, value_only),
                    EachNode::Host { call, .. } => native_host_globals(call, globals),
                    EachNode::Loop { iteration, .. } => {
                        globals.insert(format!("each{}_array", iteration.parameter.0));
                        globals.insert(format!("each{}_value", iteration.parameter.0));
                        if iteration.indexed || iteration.input_start.is_some() {
                            globals.insert(format!("each{}_cursor", iteration.parameter.0));
                        }
                    }
                    _ => {}
                }
            });
        }
        _ => {}
    }
}
