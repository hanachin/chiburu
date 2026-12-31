//! Preflight object inputs before isolating the first activation. Follow the
//! actual receiver classes forward, then pull reads back across the argument
//! mapping of each send. Only paths survive this walk. A hint is never evidence
//! of a dispatch target, a field value, the absence of a write or a return.
use super::{instance, ArgumentReads, Path, LIMIT};
use crate::{flow::{self, Flow, Record}, ivar_getter::Reader, machine::{Call, Machine}, opcode::Opcode, value::Value};
use std::collections::{btree_map::Entry, BTreeMap, BTreeSet, VecDeque};

// Slot zero is self. Object IDs are local to this preflight, including when
// multiple formals refer to the same Ruby object.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct Root { record: u64, slot: usize, object: u64 }

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct Origin { root: Root, path: Path, object: u64 }

#[derive(Default)]
struct Walk {
    callers: BTreeMap<Root, BTreeSet<Origin>>,
    reads: BTreeSet<(Root, Path)>,
    decisions: usize,
    pending: VecDeque<(u64, Vec<Option<u64>>)>,
}

impl Walk {
    fn read(&mut self, m: &Machine, mut origin: Origin, field: &str) -> Option<Origin> {
        if origin.path.len() >= LIMIT { return None; }
        origin.path.push(field.into());
        self.reads.insert((origin.root, origin.path.clone()));
        let child = m.state.heap.get(&origin.object)?.ivars.get(field)?;
        if !instance(&m.state, child) { return None; }
        origin.object = child.local().ok()?;
        Some(origin)
    }

    fn send(
        &mut self, m: &Machine, receiver: Origin, name: &str, implicit: bool, args: &[Option<Origin>],
    ) -> Option<Origin> {
        let owner = m.world.owner(&Value::Local(receiver.object), &m.state).ok()?;
        let (rid, closure, entry) = m.world.clone().lookup(&owner, name, implicit, true, false, None).ok()??;
        if !closure.is_null() || m.world.snapshot["core_methods"][entry].as_u64() == Some(rid) {
            return None;
        }
        if args.is_empty() {
            match m.ivar_readers.get(&rid) {
                Some(Reader::Instance(index)) => return self.read(m, receiver, m.records.get(&rid)?.symbols.get(*index)?),
                Some(Reader::SelfValue) => return Some(receiver),
                _ => {}
            }
        }
        let mut inputs = Vec::with_capacity(1 + args.len());
        for (slot, origin) in std::iter::once(Some(&receiver)).chain(args.iter().map(Option::as_ref)).enumerate() {
            inputs.push(origin.map(|o| o.object));
            if let Some(actual) = origin {
                let root = Root { record: rid, slot, object: actual.object };
                self.callers.entry(root).or_default().insert(actual.clone());
            }
        }
        self.pending.push_back((rid, inputs));
        None
    }

    fn scan(&mut self, m: &Machine, rid: u64, inputs: &[Option<u64>]) -> Option<()> {
        use Opcode::*;
        let record = m.records.get(&rid)?.clone();
        let enter = record.instructions.first()?;
        if enter.op != Enter || enter.args.as_ref() != [((inputs.len() - 1) as i64) << 18]
            || record.instructions.len() > 256 || record.nregs > 256 || !record.catch_handlers.is_empty()
        { return None; }
        let flow = m.flow_for(&record);
        if !flow.valid { return None; }
        let mut entry = vec![None; record.nregs];
        for (slot, &input) in inputs.iter().enumerate() {
            *entry.get_mut(slot)? = input.map(|object| Origin {
                root: Root { record: rid, slot, object }, path: vec![], object,
            });
        }
        // Intersect provenance at joins. Loops, unknown results and unsupported
        // operations can leave holes, filled by the normal projection proof.
        let mut incoming = vec![None; record.instructions.len()];
        incoming[0] = Some(entry);
        for (pc, ins) in record.instructions.iter().enumerate() {
            let Some(mut regs) = incoming[pc].take() else { continue };
            if ins.aot_jump_target.is_some() || ins.core_operation.is_some() || ins.core_fixed.is_some() { continue; }
            self.decisions += usize::from(flow::conditional(&ins.op));
            if !matches!(ins.op, Enter | Jump | JumpIf | JumpNot | JumpNil) && !crate::flow::terminal(&ins.op) {
                let dst = *ins.args.first()? as usize;
                let value = match (&ins.op, ins.args.as_ref()) {
                    (Move, [_, from]) => regs.get(*from as usize)?.clone(),
                    (LoadSelf, _) => regs.first()?.clone(),
                    (GetIvar, [_, sym]) => self.read(m, regs.first()?.clone()?, record.symbols.get(*sym as usize)?),
                    (Send | SendSelf | SendZero | SendSelfZero, [_, sym, rest @ ..]) => {
                        let implicit = matches!(ins.op, SendSelf | SendSelfZero);
                        let count = rest.first().copied().unwrap_or(0) as usize;
                        let receiver = regs.get(if implicit { 0 } else { dst })?.clone();
                        match receiver {
                            Some(receiver) if count < 15 => self.send(m, receiver, record.symbols.get(*sym as usize)?,
                                implicit, regs.get(dst + 1..dst + 1 + count)?),
                            _ => None,
                        }
                    }
                    _ => None,
                };
                *regs.get_mut(dst)? = value;
            }
            for &next in &flow.normal[pc] {
                if next <= pc || next == incoming.len() { continue; }
                match incoming.get_mut(next)? {
                    Some(previous) => for (old, new) in previous.iter_mut().zip(&regs) {
                        if old != new { *old = None; }
                    },
                    empty => *empty = Some(regs.clone()),
                }
            }
        }
        Some(())
    }

    fn demands(&self, entry: u64) -> (BTreeSet<Path>, ArgumentReads) {
        let mut receiver = BTreeSet::new();
        let mut arguments = ArgumentReads::new();
        for (leaf, path) in &self.reads {
            // A repeated root denotes the same actual object. One witness per
            // leaf and root suffices, even when recursion grows an access path.
            let mut seen = BTreeSet::from([*leaf]);
            let mut work = VecDeque::from([(*leaf, path.clone())]);
            while let Some((root, path)) = work.pop_front() {
                if root.record == entry {
                    if root.slot == 0 {
                        receiver.insert(path.clone());
                    } else {
                        arguments.entry(root.slot - 1).or_default().insert(path.clone());
                    }
                }
                for edge in self.callers.get(&root).into_iter().flatten() {
                    if edge.path.len() + path.len() <= LIMIT && seen.insert(edge.root) {
                        work.push_back((edge.root, edge.path.iter().chain(&path).cloned().collect()));
                    }
                }
            }
        }
        (receiver, arguments)
    }
}

/// Count matching sends along *one* forward path. Mutually exclusive arms
/// and repeated execution of one loop site do not duplicate the callee body.
/// A name match predicts cost only. Dispatch and aliases are checked per call.
fn sites(record: &Record, flow: &Flow, selector: &str, args: &[Option<u64>], current: usize) -> usize {
    let arity = args.len();
    use Opcode::*;
    let send = |ins: &flow::Instruction| {
        matches!(ins.op, Send | SendSelf | SendZero | SendSelfZero)
            && ins.args.get(2).copied().unwrap_or_default() as usize == arity
            && ins.args.get(1).and_then(|i| record.symbols.get(*i as usize)).is_some_and(|s| s == selector)
    };
    if !flow.valid || arity >= 15 || record.instructions.iter().filter(|ins| send(ins)).nth(1).is_none() {
        return 0;
    }
    let mut paths = vec![None; record.instructions.len() + 1];
    paths[0] = Some(0usize);
    // An unchanged local feeding a scalar parameter can let the caller
    // reuse branch outcomes. Look for the same direct MOVE at each send.
    // This only predicts reuse: it never proves the local is unchanged.
    let mut common = None::<BTreeSet<(usize, i64)>>;
    let mut best = 0;
    for (pc, ins) in record.instructions.iter().enumerate() {
        let Some(prior) = paths[pc] else { continue };
        let matched = send(ins);
        if matched && common.as_ref().is_none_or(|set| !set.is_empty()) {
            let sources = record.instructions[..pc].iter().rev().take_while(|i| i.op == Move)
                .filter_map(|i| {
                    let [dst, src] = *i.args else { return None };
                    let slot = dst.checked_sub(*ins.args.first()?)?.checked_sub(1)? as usize;
                    (args.get(slot)?.is_none() && (src as usize) < record.nlocals).then_some((slot, src))
                }).collect::<BTreeSet<_>>();
            match &mut common {
                None => common = Some(sources),
                Some(set) => set.retain(|source| sources.contains(source)),
            }
        }
        let count = prior + usize::from(matched);
        best = best.max(count);
        for &next in &flow.normal[pc] {
            if next > pc { paths[next] = paths[next].max(Some(count)); }
        }
    }
    if common.is_some_and(|set| !set.is_empty()) {
        // Inline the first use. Only the remaining copies can pay for a
        // boundary, even when this particular call is the last one.
        if paths.get(current).copied().flatten().unwrap_or_default() == 0 { return 0; }
        return best.saturating_sub(1);
    }
    best
}

/// Compare duplicated decisions with a fixed allowance for the standalone
/// body and return handling, plus the operands at each call. These are cost
/// estimates, never a condition for correctness.
fn profitable(sites: usize, decisions: usize, operands: usize) -> bool {
    const BOUNDARY_COST: usize = 32;
    sites.saturating_sub(1) * decisions >= BOUNDARY_COST + sites * operands
}

/// A single source send can be reached with many different continuations.
/// Count analysis work, not runtime invocations. Keep profitable sites as
/// hints across discovery passes, never their arguments or inferred facts.
#[derive(Default, Clone, Debug)]
pub(crate) struct Sites {
    counts: BTreeMap<crate::native_admission::ProducerSite, usize>,
    shared: BTreeSet<crate::native_admission::ProducerSite>,
}

impl Sites {
    pub(crate) fn begin_pass(&mut self) {
        self.counts.clear();
    }

    fn observe(&mut self, site: crate::native_admission::ProducerSite, work: usize, inputs: usize) -> bool {
        if self.shared.contains(&site) { return true; }
        let count = self.counts.entry(site).or_default();
        *count += 1;
        if !profitable(*count, work, inputs) { return false; }
        self.shared.insert(site);
        true
    }
}

/// Include calls on a local receiver whose collection input already has
/// storage or can be promoted by argument binding. A send may split into
/// normal and exceptional successors. This only schedules a probe.
/// Projection still proves every access.
pub(crate) fn repeated_reader(m: &Machine, call: &Call, record: &Record) -> bool {
    let Some(caller) = m.stack.last() else { return false };
    let [arg] = call.args.as_slice() else { return false };
    let collection = match arg {
        Value::Local(_) => m.state.object(arg).is_ok_and(|object|
            object.kind == object.class && matches!(object.kind.as_str(), "Hash" | "Array")),
        Value::Dynamic { types, .. } => matches!(*types, crate::expr::Types::HASH | crate::expr::Types::ARRAY),
        _ => false,
    };
    if !collection {
        return false;
    }
    let mut fields = 0;
    let mut work = 0;
    for ins in &record.instructions {
        match ins.op {
            Opcode::GetIvar => fields += 1,
            Opcode::Send | Opcode::SendZero | Opcode::SendSelf | Opcode::SendSelfZero => work += 1,
            _ if flow::conditional(&ins.op) => work += 1,
            _ => {}
        }
    }
    let inputs = 2 + fields;
    fields > 0 && work > inputs && m.native_admission.borrow_mut().continuation_sites
        .observe((caller.record.id, caller.pc, call.rid), work, inputs)
}

pub(crate) struct Inputs {
    receiver: BTreeSet<Path>,
    arguments: ArgumentReads,
    environment: Option<std::rc::Rc<str>>,
}

impl Inputs {
    /// Hints only belong to the selected boundary. Inlined callees need no
    /// persistent contracts. Actual reads can still widen this contract.
    pub(crate) fn seed(self, m: &Machine, rid: u64) {
        let mut pass = m.native_admission.borrow_mut();
        if !self.receiver.is_empty() {
            if let Entry::Vacant(entry) = pass.fields.reads.entry(rid) {
                entry.insert(self.receiver);
                pass.revision += 1;
            }
        }
        if !self.arguments.is_empty() {
            if let Entry::Vacant(entry) = pass.fields.arguments.entry(rid) {
                entry.insert(self.arguments);
                pass.revision += 1;
            }
        }
        if let Some(key) = self.environment {
            crate::load_hints::inputs::environment(rid);
            if let Entry::Vacant(entry) = pass.environment.entry(rid) {
                entry.insert(crate::request_environment::Keys::from([(key, (false, None))]));
                pass.revision += 1;
            }
        }
    }
}

pub(crate) fn plan(m: &Machine, call: &Call) -> Option<Inputs> {
    let caller = m.stack.last()?;
    let (_, selector) = call.entry.as_deref()?.rsplit_once('#')?;
    let inputs = std::iter::once(&call.receiver).chain(&call.args)
        .map(|v| v.local().ok().filter(|_| instance(&m.state, v))).collect::<Vec<_>>();
    let sites = sites(&caller.record, &caller.flow, selector, &inputs[1..], caller.pc);
    if sites < 2 { return None; }
    let scalars = inputs.iter().filter(|v| v.is_none()).count();
    let mut walk = Walk::default();
    walk.pending.push_back((call.rid, inputs));
    let mut visited = BTreeSet::new();
    while let Some((rid, inputs)) = walk.pending.pop_front() {
        if !visited.insert((rid, inputs.clone())) { continue; }
        if visited.len() > LIMIT { return None; }
        walk.scan(m, rid, &inputs);
        if walk.reads.len() > LIMIT || walk.callers.len() > LIMIT * 4 { return None; }
    }
    if !profitable(sites, walk.decisions, 1 + scalars) { return None; }
    let (receiver, arguments) = walk.demands(call.rid);
    // Intermediate objects are graph nodes, not runtime parameters. Charge
    // for the leaves, the ordinary scalar arguments and the result.
    fn leaves(paths: &BTreeSet<Path>) -> usize {
        // Lexicographic order puts every non-leaf next to a descendant.
        paths.len() - paths.iter().zip(paths.iter().skip(1))
            .filter(|(path, next)| next.starts_with(path)).count()
    }
    let fields = leaves(&receiver) + arguments.values().map(leaves).sum::<usize>();
    if fields == 0 || !profitable(sites, walk.decisions, 1 + scalars + fields) { return None; }
    let environment = crate::recursive_methods::entry_key(m, &call.receiver, m.records.get(&call.rid)?);
    Some(Inputs { receiver, arguments, environment })
}

// Recursive entries with optional arguments or private save stacks
// need not admit a full provenance walk. Collect lexical block reads
// and those of one directly called helper. These are only preflight
// hints: dispatch, field membership and all stores are checked again.
pub(crate) fn helper_fields(m: &Machine, call: &Call) -> (BTreeSet<String>, bool) {
    let mut fields = BTreeSet::new();
    let mut indirect = false;
    let Ok(owner) = m.world.owner(&call.receiver, &m.state) else { return (fields, false) };
    let mut world = m.world.clone();
    let mut seen = BTreeSet::new();
    let mut pending = vec![(call.rid, true)];
    while let Some((rid, direct)) = pending.pop() {
        if seen.len() == LIMIT { break; }
        if !seen.insert((rid, direct)) { continue; }
        let Some(record) = m.records.get(&rid) else { continue };
        for ins in &record.instructions {
            match ins.op {
                Opcode::GetIvar => { fields.insert(record.symbols[ins.args[1] as usize].clone()); }
                Opcode::Block => {
                    if let Some(child) = record.children.get(ins.args[1] as usize) {
                        pending.push((*child, direct));
                    }
                }
                Opcode::SendSelf | Opcode::SendSelfZero | Opcode::Send | Opcode::SendZero
                    if matches!(record.symbols[ins.args[1] as usize].as_str(), "send" | "__send__" | "public_send") =>
                {
                    indirect = true;
                }
                Opcode::SendSelf | Opcode::SendSelfZero if direct => {
                    let name = &record.symbols[ins.args[1] as usize];
                    let Ok(Some((callee, closure, entry))) = world.lookup(&owner, name, true, true, false, None)
                        else { continue };
                    if closure.is_null() && m.world.snapshot["core_methods"][entry].as_u64() != Some(callee) {
                        pending.push((callee, false));
                    }
                }
                _ => {}
            }
        }
    }
    (fields, indirect)
}

/// On an actual miss at a.b[:key], seed the whole read for the next
/// invocation. Keep the original call, branch, and Hash lookup in the
/// proof. A different dispatch or an incomplete object just loses the hint.
pub(crate) fn chained_input(m: &Machine, receiver: &Value, demand: &super::Demand) -> Option<Path> {
    use Opcode::*;
    let [root] = demand.path.as_slice() else { return None };
    let (rid, pc) = demand.reader?;
    let record = m.records.get(&rid)?;
    let [load, call, rest @ ..] = record.instructions.get(pc..)? else { return None };
    let ([reg, field], [dst, selector]) = (load.args.as_ref(), call.args.as_ref()) else { return None };
    if load.op != GetIvar || call.op != SendZero || dst != reg
        || record.symbols.get(*field as usize)? != root || !plain(call) { return None; }
    let object = m.state.object(receiver).ok()?.ivars.get(root)?;
    if !instance(&m.state, object) || &m.resolve(object) != object { return None; }
    let owner = m.world.owner(object, &m.state).ok()?;
    let selector = record.symbols.get(*selector as usize)?;
    let (method, closure, _) = m.world.clone().lookup(&owner, selector, false, true, false, None).ok()??;
    if !closure.is_null() { return None; }
    let code = m.records.get(&method)?;
    let [enter, get, next, ..] = code.instructions.as_slice() else { return None };
    if !code.catch_handlers.is_empty() || enter.op != Enter || enter.args.as_ref() != [0]
        || get.op != GetIvar || ![enter, get, next].into_iter().all(plain) { return None; }
    let [result, member] = get.args.as_ref() else { return None };
    let field = code.symbols.get(*member as usize)?;
    let table = m.state.object(object).ok()?.ivars.get(field)?;
    if !super::recursive_symbol_hash(&m.state, table) { return None; }
    // A known non-nil Hash can also be the fast arm of an ||= getter.
    let ret = if next.op == JumpIf && next.args.first() == Some(result) {
        let target = m.flow_for(code).targets[2]?;
        if target <= 2 { return None; }
        code.instructions.get(target)?
    } else { next };
    if ret.op != Return || ret.args.as_ref() != [*result] || !plain(ret) { return None; }
    let key = literal_index(record, rest, *dst)?;
    let object = m.state.object(table).ok()?;
    let slot = format!(":{key}");
    if object.kind != "Hash" { return None; }
    if let Some(value) = super::field_value(object, &slot) {
        if !matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_))
            && !super::literal_collection(&m.state, value) { return None; }
    }
    Some(vec![root.clone(), field.clone(), slot])
}

fn plain(row: &flow::Instruction) -> bool {
    row.aot_jump_target.is_none() && row.core_fixed.is_none() && row.core_operation.is_none()
}

fn literal_index<'a>(record: &'a Record, tail: &[flow::Instruction], base: i64) -> Option<&'a str> {
    use Opcode::*;
    #[derive(Clone, Copy)]
    enum Source { Table, Symbol(usize) }
    let mut regs = vec![None; record.nregs];
    *regs.get_mut(base as usize)? = Some(Source::Table);
    for op in tail {
        if !plain(op) { return None; }
        let index = match (&op.op, op.args.as_ref()) {
            (LoadSymbol, [dst, symbol]) => {
                *regs.get_mut(*dst as usize)? = Some(Source::Symbol(*symbol as usize));
                continue;
            }
            (Move, [dst, src]) => {
                let source = *regs.get(*src as usize)?;
                *regs.get_mut(*dst as usize)? = source;
                continue;
            }
            (GetIndex, [dst]) => *dst as usize,
            (Send, [dst, name, 1]) if record.symbols.get(*name as usize)? == "[]" => *dst as usize,
            _ => return None,
        };
        let [Some(Source::Table), Some(Source::Symbol(key)), ..] = regs.get(index..)? else { return None };
        return record.symbols.get(*key).map(String::as_str);
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn indexed_reader_tracks_both_operands_and_stops_before_unknown_effects() {
        let mut record: Record = serde_json::from_value(serde_json::json!({
            "id": 7, "nregs": 7, "ilen": 4, "symbols": ["flags", "[]"],
            "instructions": [
                {"pc":0, "op":"LOADSYM", "args":[2,0]},
                {"pc":1, "op":"MOVE", "args":[4,1]},
                {"pc":2, "op":"MOVE", "args":[5,2]},
                {"pc":3, "op":"SEND", "args":[4,1,1]}
            ]
        })).unwrap();
        let lookup = |record: &Record, reg| literal_index(record, &record.instructions, reg).map(str::to_owned);
        assert_eq!(lookup(&record, 1).as_deref(), Some("flags"));
        assert_eq!(lookup(&record, 2), None);
        record.instructions[2].op = Opcode::JumpIf;
        assert_eq!(lookup(&record, 1), None);
        record.instructions[2].op = Opcode::Move;
        record.instructions[1].op = Opcode::LoadSymbol;
        assert_eq!(lookup(&record, 1), None);
    }

    #[test]
    fn transitive_reads_follow_slots_fields_and_recursive_edges() {
        let outer = Root { record: 1, slot: 2, object: 10 };
        let inner = Root { record: 2, slot: 1, object: 11 };
        let leaf = Root { record: 3, slot: 0, object: 11 };
        let mut walk = Walk::default();
        walk.reads.insert((leaf, vec!["@name".into()]));
        for (callee, caller, prefix) in [
            (leaf, inner, vec![]),
            (inner, outer, vec!["@profile".into()]),
            (outer, inner, vec!["@parent".into()]),
        ] {
            walk.callers.entry(callee).or_default().insert(Origin {
                root: caller, path: prefix, object: callee.object,
            });
        }
        let (receiver, _) = walk.demands(3);
        assert_eq!(receiver, BTreeSet::from([vec!["@name".into()]]));
        assert_eq!(walk.demands(2).1[&0], receiver);
        assert_eq!(walk.demands(1).1, BTreeMap::from([
            (1, BTreeSet::from([vec!["@profile".into(), "@name".into()]])),
        ]));
    }

    #[test]
    fn exclusive_sends_and_backedges_do_not_multiply_call_sites() {
        let record: Record = serde_json::from_value(serde_json::json!({
            "id": 7, "nregs": 5, "ilen": 8, "symbols": ["work", "other"],
            "instructions": [
                {"pc":0, "op":"JMPIF", "args":[1,2]},
                {"pc":1, "op":"SEND", "args":[2,0,1]},
                {"pc":2, "op":"JMP", "args":[1]},
                {"pc":3, "op":"SSEND", "args":[2,0,1]},
                {"pc":4, "op":"SEND", "args":[2,0,1]},
                {"pc":5, "op":"JMPNOT", "args":[1,-2]},
                {"pc":6, "op":"SEND", "args":[2,0,2]},
                {"pc":7, "op":"RETURN", "args":[2]}
            ]
        })).unwrap();
        let flow = Flow::decode(&record);
        assert_eq!(sites(&record, &flow, "work", &[None], 4), 2);
        assert_eq!(sites(&record, &flow, "work", &[None, None], 4), 0);
        assert_eq!(sites(&record, &flow, "other", &[None], 4), 0);
    }

    #[test]
    fn reserve_one_inline_use_for_a_repeated_scalar_source() {
        let mut record: Record = serde_json::from_value(serde_json::json!({
            "id": 7, "nregs": 5, "nlocals": 3, "ilen": 5, "symbols": ["work"],
            "instructions": [
                {"pc":0, "op":"MOVE", "args":[4,1]},
                {"pc":1, "op":"SEND", "args":[3,0,1]},
                {"pc":2, "op":"MOVE", "args":[4,1]},
                {"pc":3, "op":"SEND", "args":[3,0,1]},
                {"pc":4, "op":"RETURN", "args":[3]}
            ]
        })).unwrap();
        let flow = Flow::decode(&record);
        assert_eq!(sites(&record, &flow, "work", &[None], 1), 0);
        assert_eq!(sites(&record, &flow, "work", &[None], 3), 1);
        assert_eq!(sites(&record, &flow, "work", &[Some(7)], 1), 2);
        record.instructions[2].args = [4, 2].into();
        assert_eq!(sites(&record, &flow, "work", &[None], 1), 2);
    }

    #[test]
    fn repeated_work_is_local_to_a_send_and_its_selected_method() {
        let mut sites = Sites::default();
        let site = (1, 4, 7);
        assert!(!sites.observe(site, 48, 3));
        sites.begin_pass();
        assert!(!sites.observe(site, 48, 3));
        assert!(!sites.observe((1, 5, 7), 48, 3));
        assert!(!sites.observe((1, 4, 8), 48, 3));
        assert!(sites.observe(site, 48, 3));
        sites.begin_pass();
        assert!(sites.observe(site, 48, 3));
        assert!(!sites.observe((1, 5, 7), 48, 3));
    }

    #[test]
    fn duplication_must_pay_for_the_boundary_and_its_inputs() {
        assert!(!profitable(1, 100, 1));
        assert!(!profitable(8, 2, 1));
        assert!(profitable(8, 16, 3));
        assert!(!profitable(8, 16, 16));
    }
}
