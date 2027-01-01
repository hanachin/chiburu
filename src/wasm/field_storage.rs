//! Decide which fields need storage independently of object identity.
//!
//! The residual IR has two kinds of private addresses: compiler-owned
//! bindings (never Ruby values), and Hashes whose only observers may be
//! literal [] reads. A native parameter can connect several sites, including
//! through recursion. Choose a representation for an entire connected
//! component or leave every use in its original representation.
use super::*;
use crate::{
    host::Invocation, machine::Completion,
    plan::{Effect, HashInitializer, Plan as Graph},
    runtime_hashes::{Action, Allocation, MergeInput},
    wit_values::{ResponseBody, ResponseHeaders},
};
use std::rc::Rc;

#[derive(Default)]
pub(super) struct Storage {
    cells: HashMap<ExprId, Cell>,
    pub declarations: BTreeMap<u32, Cell>,
    projected_hashes: usize,
    // A row keeps just the demanded values, in the same order at all uses.
    rows: HashMap<ExprId, Rc<Vec<Vec<u8>>>>,
    lists: HashMap<ExprId, Rc<Vec<Vec<u8>>>>,
}

// A concrete address may still be necessary, for example when two
// simultaneously live receivers call the same method. The set of fields
// needed at that address is independent of the number of receivers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Cell {
    pub scalar: Option<u32>,
    reads: u8,
}

const VALUE: u8 = 1;
const PRESENT: u8 = 2;
const TAG: u8 = 4;

impl Cell {
    pub fn fields(self) -> impl Iterator<Item = usize> {
        (0..3).filter(move |i| self.reads & (1 << i) != 0)
    }

    fn offset(self, field: usize) -> u32 {
        debug_assert_ne!(self.reads & (1 << field), 0);
        (self.reads & ((1 << field) - 1)).count_ones() * 4
    }
}

fn id(v: &Value) -> Option<ExprId> {
    if let Value::Dynamic { id, .. } = v { Some(*id) } else { None }
}

impl Storage {
    pub fn cell(&self, v: &Value) -> Option<Cell> {
        self.cells.get(&id(v)?).copied()
    }

    pub fn fields(&self, v: &Value) -> Option<&[Vec<u8>]> {
        self.lists.get(&id(v)?).map(|keys| keys.as_slice())
    }

    pub fn offset(&self, arena: &Expressions, owner: &Value, key: &Value) -> Option<usize> {
        let keys = self.rows.get(&id(owner)?)?;
        Some(keys.binary_search(&arena.literal_bytes(key)?).ok()? * 4)
    }

    pub fn width(&self, event: u32) -> Option<usize> {
        self.rows.get(&ExprId(event)).map(|keys| keys.len() * 4)
    }

    pub fn report(&self) -> serde_json::Value {
        serde_json::json!({
            "scalar_cells": self.declarations.values().filter(|c| c.scalar.is_some()).count(),
            "addressed_cells": self.declarations.values().filter(|c| c.scalar.is_none()).count(),
            "omitted_fields": self.declarations.values().map(|c| 3 - c.reads.count_ones()).sum::<u32>(),
            "projected_lists": self.lists.len(),
            "projected_hashes": self.projected_hashes,
        })
    }

    pub fn analyze(app: &Application, arena: &Expressions) -> Self {
        let plan = &app.plan;
        let mut uses = Uses::default();
        // Collect all control uses first, including cold, exceptional and
        // zero-trip paths. A missing body provides no proof of privacy.
        for body in std::iter::once(plan).chain(plan.native_functions.iter().filter_map(|f| f.body.as_deref())) {
            if !Rc::ptr_eq(&body.expressions, &plan.expressions) { return Self::default(); }
            for node in &body.nodes {
                match node {
                    Node::IteratorHash { action, .. } => uses.action(plan, arena, action, std::ptr::eq(body, plan)),
                    Node::ArrayEach { iteration, .. } => uses.iteration(plan, arena, iteration),
                    Node::Host { call, .. } => uses.host(arena, call),
                    Node::Branch { test, .. } => uses.escape(test),
                    Node::TextResult(None) => {},
                    Node::TextResult(Some(value)) | Node::RegionReturn(value) | Node::RackHeaders { hash: value, .. } => uses.escape(value),
                    Node::Exit(exit) => {
                        if exit.effects.iter().any(|e| !matches!(e, Effect::Barrier)) { return Self::default(); }
                        let (Completion::Return(v) | Completion::Raise(v) | Completion::Control(v)) = &exit.completion;
                        uses.escape(v);
                    }
                    Node::Loop { .. } | Node::LoopNext { .. } => return Self::default(),
                    Node::Jump(_) | Node::Response | Node::Region { .. } | Node::RegionExit(_)
                    | Node::RackEncode { .. } | Node::RackResult(_) => {}
                }
            }
        }
        for response in app.responses.values().flatten() {
            uses.escape(&response.status);
            match &response.headers {
                ResponseHeaders::Hash { hash, .. } | ResponseHeaders::RepeatedHash(hash) => uses.escape(hash),
                ResponseHeaders::Fields(fields) => for (k,v) in fields { uses.escape(k); uses.escape(v.value()); },
                ResponseHeaders::Snapshot(_) => {}
            }
            match &response.body {
                ResponseBody::Chunks(chunks) => for v in chunks { uses.escape(v); },
                ResponseBody::Array(v) | ResponseBody::EmptyHash(v) => uses.escape(v),
            }
        }
        if uses.roots.is_empty() { return Self::default(); }
        for (index, expr) in arena.nodes.iter().enumerate() {
            match expr {
                // A single-row read (including first) preserves the same
                // connection as a block parameter. Testing the resulting
                // pointer for nil/truth does not inspect the Hash layout.
                Expr::Apply { op: PureOp::ArrayAt, args }
                    if arena.wire_shape(&args[0]).and_then(|s| s.map_list()).is_some() =>
                {
                    uses.element(&args[0], ExprId(index as u32));
                    uses.escape(&args[1]);
                }
                Expr::Apply { op: PureOp::IsNil | PureOp::Truth | PureOp::Not, args }
                    if matches!(arena.wire_shape(&args[0]), Some(crate::host::Scalar::StringMap(_))) => {}
                Expr::HashLookup { hash, key, contains } => uses.read(arena, hash, key, *contains),
                Expr::Iterate { mode: Iteration::Map, array, parameter, body, guard, .. } => {
                    uses.element(array, *parameter);
                    uses.escape(body);
                    if let Some(v) = guard { uses.escape(v); }
                }
                _ => expr.visit_inputs(|v| uses.escape(v)),
            }
        }
        uses.solve()
    }
}

#[derive(Default)]
struct Uses {
    roots: BTreeMap<ExprId, Root>,
    edges: HashMap<ExprId, Vec<ExprId>>,
    incoming: HashSet<ExprId>,
    escaped: HashSet<ExprId>,
    keys: HashMap<ExprId, BTreeSet<Vec<u8>>>,
    cells: HashMap<ExprId, u8>,
    single: HashSet<ExprId>,
    lists: HashSet<ExprId>,
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum Root { Cell, Hash, List }

impl Uses {
    fn escape(&mut self, v: &Value) {
        match v {
            Value::Dynamic { id, .. } => {
                self.escaped.insert(*id);
            }
            Value::Sequence(vs) | Value::Record(_, vs) => for v in vs.iter() { self.escape(v); },
            Value::Pointer { id, .. } => self.escape(id),
            Value::Error { message, identity, backtrace, cause, .. } =>
                for v in [message, identity, backtrace, cause] { self.escape(v); },
            Value::Transfer { value, target, .. } => { self.escape(value); self.escape(target); }
            _ => {}
        }
    }

    fn connect(&mut self, v: &Value, parameter: ExprId) {
        if let Value::Dynamic { id, types: Types::HASH | Types::ARRAY } = v {
            self.edges.entry(*id).or_default().push(parameter);
            self.edges.entry(parameter).or_default().push(*id);
            self.incoming.insert(parameter);
        } else {
            self.escape(v);
            self.escaped.insert(parameter);
        }
    }

    fn element(&mut self, array: &Value, parameter: ExprId) {
        if let Some(list) = id(array) {
            self.lists.insert(list);
            self.connect(array, parameter);
        } else {
            self.escaped.insert(parameter);
        }
    }

    fn read(&mut self, arena: &Expressions, hash: &Value, key: &Value, contains: bool) {
        self.escape(key);
        let Some(owner) = id(hash) else { return self.escape(hash); };
        if !contains && expr::types(key) == Some(Types::BYTES) {
            if let Some(bytes) = arena.literal_bytes(key).filter(|bytes| bytes.is_ascii()) {
                self.keys.entry(owner).or_default().insert(bytes);
                return;
            }
        }
        // key? distinguishes an absent key from a key containing nil.
        self.escaped.insert(owner);
    }

    fn host(&mut self, arena: &Expressions, call: &Invocation) {
        for arg in &call.args { self.escape(&arg.value); }
        if let Some(span) = &call.expected_span { self.escape(span); }
        for (index, slot) in call.outputs.iter().enumerate() {
            if slot.kind.map_list().is_some() {
                if let Some(list) = id(&slot.value) {
                    if matches!(arena.nodes.get(list.0 as usize),
                        Some(Expr::HostSlot { event, slot: at, kind })
                            if *event == call.event && *at as usize == index && kind == &slot.kind)
                    {
                        self.roots.insert(list, Root::List);
                    }
                }
            }
        }
    }

    fn iteration(&mut self, plan: &Graph, arena: &Expressions, each: &ArrayEach) {
        if !each.shared_array_input && !each.hash_input && each.in_place.is_none() && each.input_start.is_none() {
            self.element(&each.array, each.parameter);
        } else {
            self.escape(&each.array);
            if let Some(v) = &each.input_start { self.escape(v); }
            self.escaped.insert(each.parameter);
        }
        match &each.hash {
            Some(HashInitializer::New(v) | HashInitializer::NewParams(v) | HashInitializer::NewIndifferent(v)) =>
                for item in v { self.escape(item); },
            Some(HashInitializer::Existing(hash)) => self.escape(hash),
            None => {}
        }
        for node in &each.nodes {
            match node {
                EachNode::Hash { action, .. } => self.action(plan, arena, action, false),
                EachNode::Host { call, .. } => self.host(arena, call),
                EachNode::Loop { iteration, .. } => self.iteration(plan, arena, iteration),
                EachNode::Branch { test, .. } => self.escape(test),
                EachNode::Stop { append, cursor, value, .. } =>
                    for v in append.iter().chain(cursor).chain(value) { self.escape(v); },
                EachNode::Advance { append, cursor } => for v in append.iter().chain(cursor) { self.escape(v); },
                EachNode::Invalid | EachNode::Jump(_) => {}
            }
        }
    }

    fn binding(&mut self, binding: &Value, reads: u8) {
        if let Some(at) = id(binding) {
            *self.cells.entry(at).or_default() |= reads;
        } else {
            self.escape(binding);
        }
    }

    fn action(&mut self, plan: &Graph, arena: &Expressions, action: &Action, top: bool) {
        use Action::*;
        let allocations = match action {
            NativeCall { function, args, trace, allocations, .. } => {
                let f = &plan.native_functions[*function];
                if f.body.is_some() && f.parameters.len() == args.len() + 1 {
                    for (arg, &p) in args.iter().chain([trace]).zip(&f.parameters) { self.connect(arg, p); }
                } else {
                    self.escaped.extend(f.parameters.iter().copied());
                    for v in args.iter().chain([trace]) { self.escape(v); }
                }
                allocations
            }
            Materialize { allocations } | FreshCollection { allocations } => allocations,
            Read { hash, key, contains, .. } => return self.read(arena, hash, key, *contains),
            ReadBinding { binding, presence, .. } =>
                return self.binding(binding, if *presence { PRESENT } else { VALUE }),
            ReadExceptionBinding { binding, .. } => return self.binding(binding, VALUE | TAG),
            DeleteBinding { binding, .. } => return self.binding(binding, VALUE),
            WriteBinding { binding, value, tag, allocations } => {
                self.binding(binding, 0);
                self.escape(value);
                if let Some(tag) = tag { self.escape(tag); }
                allocations
            }
            ExceptionCause { target, value, allocations } => { self.escape(target); self.escape(value); allocations }
            Merge { hash, inputs, allocations, .. } => {
                self.escape(hash);
                for input in inputs {
                    match input {
                        MergeInput::Hash(v) | MergeInput::StoredEntries(v) => self.escape(v),
                        MergeInput::Pairs(pairs) => for v in pairs { self.escape(v); },
                    }
                }
                allocations
            }
            Write { hash, pair, allocations, .. } => { self.escape(hash); self.escape(pair); allocations }
            StoreField { row, value, allocations, .. } => { self.escape(row); self.escape(value); allocations }
            PushArray { array, items, allocations } => {
                self.escape(array);
                for v in items { self.escape(v); }
                allocations
            }
            Scanner { args, .. } | HandlerValues { values: args, .. } => {
                for v in args { self.escape(v); }
                return;
            }
            ConcatArray { array: a, source: b } | Delete { hash: a, key: b, .. } | JoinArray { array: a, separator: b, .. }
            | ArrayAt { array: a, index: b, .. } | ReplaceString { target: a, source: b, .. } => {
                self.escape(a);
                return self.escape(b);
            }
            FreezeString { value, .. } | FreezeCollection { value } | RetagString { target: value, .. }
            | InspectCollection { value, .. } | Snapshot { value, .. } | Clear { hash: value } | Count { hash: value, .. }
            | ShiftHash { hash: value, .. } | Copy { hash: value, .. } | LastArray { array: value, .. }
            | ClearArray { array: value } | PopArray { array: value, .. } | ShiftArray { array: value, .. } | EditArray { array: value, .. } =>
                return self.escape(value),
        };
        for alloc in allocations {
            match alloc {
                Allocation::Binding { event, fields } => {
                    // Only entry allocations have one live instance per request.
                    let at = ExprId(*event);
                    let first = self.roots.insert(at, Root::Cell).is_none();
                    if top && first { self.single.insert(at); } else { self.single.remove(&at); }
                    for v in fields { self.escape(v); }
                }
                Allocation::Hash { event, pairs, types, .. } => {
                    if *types == Types::HASH && pairs.iter().all(|p| literal_pair(arena, p).is_some()) {
                        self.roots.insert(ExprId(*event), Root::Hash);
                    }
                    for v in pairs { self.escape(v); }
                }
                Allocation::Instance { items, .. } | Allocation::Array { items, .. } => for v in items { self.escape(v); },
                Allocation::Exception { fields, .. } => for v in fields { self.escape(v); },
                Allocation::ArrayCopy { source, .. } | Allocation::HashCopy { source, .. }
                | Allocation::SplitArray { source, .. } => self.escape(source),
            }
        }
    }

    fn solve(self) -> Storage {
        let mut storage = Storage::default();
        let mut visited = HashSet::new();
        for (&root, &kind) in &self.roots {
            let mut pending = vec![root];
            let mut component = vec![];
            let mut keys = BTreeSet::new();
            let mut valid = true;
            let mut reads = 0;
            let mut sources = Vec::new();
            while let Some(at) = pending.pop() {
                if !visited.insert(at) { continue; }
                component.push(at);
                pending.extend(self.edges.get(&at).into_iter().flatten().copied());
                if self.escaped.contains(&at) || (!self.roots.contains_key(&at) && !self.incoming.contains(&at)) {
                    valid = false;
                }
                if let Some(&other) = self.roots.get(&at) {
                    sources.push(at);
                    if (kind == Root::Cell) != (other == Root::Cell) { valid = false; }
                }
                if let Some(fields) = self.cells.get(&at) {
                    if kind != Root::Cell { valid = false; }
                    reads |= fields;
                }
                if let Some(reads) = self.keys.get(&at) {
                    if self.lists.contains(&at) { valid = false; }
                    keys.extend(reads.iter().cloned());
                }
            }
            if !valid || component.is_empty() { continue; }
            if kind == Root::Cell {
                if keys.is_empty() && component.iter().all(|v| !self.lists.contains(v)) {
                    let scalar = (sources.len() == 1 && self.single.contains(&root)).then_some(root.0);
                    if scalar.is_none() && reads == (VALUE | PRESENT | TAG) { continue; }
                    let layout = Cell { scalar, reads };
                    for source in sources { storage.declarations.insert(source.0, layout); }
                    for v in component { storage.cells.insert(v, layout); }
                }
            } else if !keys.is_empty() && (keys.len() <= 4 ||
                sources.iter().all(|v| self.roots.get(v) == Some(&Root::Hash))) {
                // The dynamic-key producer compares incoming keys with each
                // demanded key. Keep larger sets in the indexed representation.
                storage.projected_hashes += sources.iter().filter(|v| self.roots.get(v) == Some(&Root::Hash)).count();
                let keys = Rc::new(keys.into_iter().collect::<Vec<_>>());
                for at in component {
                    if self.roots.get(&at) == Some(&Root::List) {
                        storage.lists.insert(at, keys.clone());
                    } else if !self.lists.contains(&at) {
                        storage.rows.insert(at, keys.clone());
                    }
                }
            }
        }
        storage
    }
}

pub(super) fn literal_pair<'a>(arena: &'a Expressions, pair: &'a Value) -> Option<(&'a Value, &'a Value)> {
    let Value::Dynamic { id, types: Types::ARRAY } = pair else { return None };
    if arena.heap_regions(pair).is_some() { return None; }
    let Expr::ArrayLiteral { items } = arena.nodes.get(id.0 as usize)? else { return None };
    let [key, value] = items.as_slice() else { return None };
    (expr::types(key) == Some(Types::BYTES) && arena.literal_bytes(key)?.is_ascii()).then_some((key, value))
}

#[chiburu_wasm_templates::lower]
impl Cell {
    pub fn allocate(self, event: u32, fields: [Code; 3]) -> Code {
        if self.scalar.is_some() { return self.write(&Code::new(), fields); }
        let width = self.reads.count_ones() * 4;
        let mut code = if width == 0 {
            format!("(global.set $hr{event} (i32.const 0))")
        } else {
            format!("(global.set $hr{event} (call $alloc (i32.const {width})))")
        };
        code.push_str(&self.write(&format!("(global.get $hr{event})"), fields));
        code
    }

    pub fn address(self, emitter: &mut Emitter<'_>, binding: &Value) -> R<Code> {
        // A projected address is always a parameter or the allocation slot,
        // never an expression that could duplicate a Ruby operation.
        if self.scalar.is_some() { Ok(Code::new()) } else { emitter.value(binding) }
    }

    pub fn read(self, address: &Code, field: usize) -> Code {
        let offset = self.offset(field);
        if let Some(event) = self.scalar {
            format!("(global.get $cell{event}_{field})")
        } else {
            format!("(i32.load offset={offset} {address})")
        }
    }

    pub fn write(self, address: &Code, fields: [Code; 3]) -> Code {
        let mut code = Code::new();
        for i in self.fields() {
            let value = &fields[i];
            if let Some(event) = self.scalar {
                code.push_str(&format!("(global.set $cell{event}_{i} {value})"));
            } else {
                let offset = self.offset(i);
                code.push_str(&format!("(i32.store offset={offset} {address} {value})"));
            }
        }
        code
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hash(n: u32) -> Value {
        Value::Dynamic { id: ExprId(n), types: Types::HASH }
    }

    #[test]
    fn one_cell_crosses_a_recursive_call_without_an_address() {
        let mut uses = Uses::default();
        uses.roots.insert(ExprId(1), Root::Cell);
        uses.single.insert(ExprId(1));
        uses.connect(&hash(1), ExprId(2));
        uses.connect(&hash(2), ExprId(3));
        uses.connect(&hash(3), ExprId(2));
        uses.binding(&hash(2), 0);
        uses.binding(&hash(3), PRESENT);
        let storage = uses.solve();
        for i in 1..=3 {
            assert_eq!(storage.cell(&hash(i)), Some(Cell { scalar: Some(1), reads: PRESENT }));
        }
    }

    #[test]
    fn common_layout_preserves_distinct_addresses_and_exception_tags() {
        let mut uses = Uses::default();
        for i in 1..=2 {
            uses.roots.insert(ExprId(i), Root::Cell);
            uses.single.insert(ExprId(i));
            uses.connect(&hash(i), ExprId(3));
        }
        uses.binding(&hash(1), VALUE);
        uses.binding(&hash(3), VALUE | TAG);
        let storage = uses.solve();
        for i in 1..=3 {
            let cell = storage.cell(&hash(i)).unwrap();
            assert_eq!(cell.scalar, None);
            assert_eq!(cell.fields().collect::<Vec<_>>(), vec![0, 2]);
            assert_eq!(cell.offset(2), 4);
        }
    }

    #[test]
    fn repeated_allocation_keeps_an_address_even_with_one_source_site() {
        let mut uses = Uses::default();
        uses.roots.insert(ExprId(1), Root::Cell);
        uses.binding(&hash(1), VALUE);
        let storage = uses.solve();
        assert_eq!(storage.cell(&hash(1)), Some(Cell { scalar: None, reads: VALUE }));
    }

    #[test]
    fn one_unknown_caller_prevents_scalar_replacement_for_every_alias() {
        let mut uses = Uses::default();
        uses.roots.insert(ExprId(1), Root::Cell);
        uses.single.insert(ExprId(1));
        uses.connect(&hash(1), ExprId(3));
        uses.connect(&hash(2), ExprId(3));
        uses.binding(&hash(3), VALUE);
        assert!(uses.solve().cells.is_empty());
    }

    #[test]
    fn row_and_literal_hash_share_fields_but_not_presence_or_identity() {
        let arena = Expressions::default();
        let list = Value::Dynamic { id: ExprId(1), types: Types::ARRAY };
        for fallback in 0..=4 {
            let mut uses = Uses::default();
            uses.roots.insert(ExprId(1), Root::List);
            uses.element(&list, ExprId(2));
            uses.roots.insert(ExprId(3), Root::Hash);
            uses.connect(&hash(2), ExprId(4));
            uses.connect(&hash(3), ExprId(4));
            uses.read(&arena, &hash(4), &Value::text("z"), false);
            uses.read(&arena, &hash(2), &Value::text("a"), false);
            match fallback {
                1 => uses.read(&arena, &hash(3), &Value::text("z"), true),
                2 => uses.escape(&list),
                3 => uses.escape(&Value::Sequence(Rc::new(vec![hash(4)]))),
                4 => uses.read(&arena, &hash(4), &Value::Nil, false),
                _ => {}
            }
            let storage = uses.solve();
            if fallback == 0 {
                assert_eq!(storage.fields(&list).unwrap(), &[b"a".to_vec(), b"z".to_vec()]);
                assert_eq!(storage.width(3), Some(8));
                assert_eq!(storage.offset(&arena, &hash(4), &Value::text("z")), Some(4));
            } else {
                assert!(storage.fields(&list).is_none());
                assert_eq!(storage.width(3), None);
                assert!(storage.rows.is_empty());
            }
        }
    }
}
