//! Scalar replacement for certified, non-escaping native String headers.
use crate::{
    emission_ir::{self as ir, Function, Node},
    expr::{Expr, Expressions},
    value::Value,
};
use serde::Serialize;
use std::{borrow::Cow, collections::{BTreeMap, BTreeSet, HashMap, HashSet}};

const RUNTIME: &str = include_str!("scalar_runtime.wat");
const CONSTRUCTORS: &[&str] = &["$copy", "$copy_present", "$reencode", "$reencode_present"];

#[derive(Default, Serialize)]
pub(crate) struct Report {
    pub(crate) candidates: usize,
    pub(crate) removed_allocations: usize,
    pub(crate) removed_producer_allocations: usize,
    pub(crate) rewritten_loads: usize,
    pub(crate) projected_header_loads: usize,
    pub(crate) specialized_callees: usize,
    pub(crate) shared_callee_bodies: usize,
}

pub(crate) fn length_source(arena: &Expressions, value: &Value) -> (Value, usize) {
    if arena.shared_string_writes {
        return (value.clone(), 0);
    }
    let mut source = value;
    let mut count = 0;
    while let Value::Dynamic { id, .. } = source {
        let inner = match &arena.nodes[id.0 as usize] {
            Expr::Copy { value } | Expr::Encoded { value, .. } => value,
            _ => break,
        };
        // Slot reads can be evaluated later than the source allocation. Do
        // not expose a mutable slot by erasing the first capture of it.
        if !matches!(inner, Value::Bytes(_) | Value::Nil)
            && !matches!(inner, Value::Dynamic { id, .. } if matches!(arena.nodes[id.0 as usize],
                Expr::Field(_) | Expr::Body | Expr::Parameter { .. } | Expr::Copy { .. }
                | Expr::Encoded { .. }))
        {
            break;
        }
        source = inner;
        count += 1;
    }
    (source.clone(), count)
}

#[derive(Clone, Copy)]
struct Use<'a> {
    node: &'a Node<'a>,
    parent: Option<(&'a Node<'a>, usize)>,
}

#[derive(Default)]
struct Flow<'a> {
    uses: Vec<Option<Use<'a>>>,
    edges: Vec<Vec<usize>>,
}

impl<'a> Flow<'a> {
    fn add(&mut self, use_: Option<Use<'a>>, next: Vec<usize>) -> usize {
        let id = self.uses.len();
        self.uses.push(use_);
        self.edges.push(next);
        id
    }

    fn sequence(&mut self, body: &'a [Node<'a>], mut next: usize, labels: &[(&str, usize)]) -> Option<usize> {
        for node in body.iter().rev() {
            next = self.emit(node, next, labels, None)?;
        }
        Some(next)
    }

    fn emit(&mut self, node: &'a Node<'a>, next: usize, labels: &[(&str, usize)], parent: Option<(&'a Node<'a>, usize)>) -> Option<usize> {
        let branch = |target: &str| {
            if let Ok(depth) = target.parse::<usize>() {
                labels.iter().rev().nth(depth).map(|entry| entry.1)
            } else {
                labels.iter().rev().find(|entry| entry.0 == target).map(|entry| entry.1)
            }
        };
        let mut children = node.children.as_slice();
        let out = match node.op {
            "block" | "loop" | "if" => {
                let label = node.args.first().filter(|s| s.starts_with('$')).map_or("", Cow::as_ref);
                let head = (node.op == "loop").then(|| self.add(None, vec![]));
                let mut nested = labels.to_vec();
                nested.push((label, head.unwrap_or(next)));
                let start = children.iter().take_while(|child| child.declaration()).count();
                children = &children[start..];
                if node.op == "if" {
                    let [condition, arms @ ..] = children else { return None };
                    if !matches!(arms, [yes] if yes.op == "then")
                        && !matches!(arms, [yes, no] if yes.op == "then" && no.op == "else")
                    { return None; }
                    let mut targets = arms.iter().map(|arm| self.sequence(&arm.children, next, &nested)).collect::<Option<Vec<_>>>()?;
                    if targets.len() == 1 { targets.push(next); }
                    let at = self.add(None, targets);
                    return self.emit(condition, at, labels, Some((node, start)));
                }
                let start = self.sequence(children, next, &nested)?;
                if let Some(head) = head {
                    self.edges[head].push(start);
                    return Some(head);
                }
                return Some(start);
            }
            "br" | "br_if" | "br_table" => {
                let mut targets = node.args.iter().map(|target| branch(target)).collect::<Option<Vec<_>>>()?;
                if node.op == "br_if" { targets.push(next); }
                targets
            }
            "return" | "return_call" | "unreachable" => vec![],
            "try" | "try_table" | "delegate" | "rethrow" | "then" | "else" => return None,
            _ => vec![next],
        };
        let mut at = self.add(Some(Use { node, parent }), out);
        for (index, child) in children.iter().enumerate().rev() {
            at = self.emit(child, at, labels, Some((node, index)))?;
        }
        Some(at)
    }

    fn predecessors(&self, entry: usize) -> (Vec<Vec<usize>>, HashSet<usize>) {
        let mut pred = vec![Vec::new(); self.uses.len()];
        let mut live = HashSet::new();
        let mut pending = vec![entry];
        while let Some(id) = pending.pop() {
            if live.insert(id) {
                for &next in &self.edges[id] {
                    pred[next].push(id);
                    pending.push(next);
                }
            }
        }
        (pred, live)
    }
}

fn call<'a>(node: &'a Node<'_>) -> Option<&'a str> {
    (node.op == "call" && node.args.len() == 1).then(|| node.args[0].as_ref())
}

fn constructor<'a>(node: &'a Node<'a>) -> Option<&'a str> {
    let callee = call(node)?;
    (CONSTRUCTORS.contains(&callee) && node.children.len() == if callee.starts_with("$reencode") { 2 } else { 1 }).then_some(callee)
}

fn offset(node: &Node<'_>) -> Option<usize> {
    if node.op != "i32.load" || node.children.len() != 1 {
        return None;
    }
    match node.args.as_slice() {
        [] => Some(0),
        [offset] if offset == "offset=4" => Some(4),
        [offset] if offset == "offset=0" => Some(0),
        _ => None,
    }
}

fn reads_header(use_: Use<'_>) -> bool {
    let Some((parent, index)) = use_.parent else { return false };
    (index == 0 && (offset(parent).is_some()
        || (matches!(parent.op, "i32.eqz" | "br_if") && parent.children.len() == 1)
        || (parent.op == "if" && parent.children.get(1).is_some_and(|arm| arm.op == "then"))))
        || (matches!(parent.op, "i32.eq" | "i32.ne") && parent.children.len() == 2
            && parent.children[1 - index].op == "i32.const" && parent.children[1 - index].args == ["0"])
}

type Projection = BTreeMap<usize, BTreeSet<usize>>;

struct Producer<'a> {
    parameters: Vec<&'a str>,
    body: Node<'a>,
}

impl<'a> Producer<'a> {
    fn read(function: &Function<'a>) -> Option<Self> {
        let [body] = function.body.as_slice() else { return None; };
        constructor(body)?;
        let mut parameters = Vec::new();
        for node in &function.header {
            match (node.op, node.args.as_slice()) {
                ("param", [Cow::Borrowed(name), ty]) if ty == "i32" || ty == "i64" => parameters.push(*name),
                ("result", [ty]) if ty == "i32" => (),
                _ => return None,
            }
        }
        let mut supported = true;
        body.walk(&mut |node| {
            supported &= match node.op {
                "local.get" => node.local().is_some_and(|name| parameters.contains(&name)),
                "call" => call(node).is_some_and(|name| name.starts_with('$')),
                "i32.const" | "i64.const" => true,
                _ => false,
            }
        });
        supported.then(|| Self { parameters, body: body.clone() })
    }

    fn accepts(&self, node: &Node<'_>) -> bool {
        // Replacing the wrapper must not duplicate or reorder an actual
        // argument's effects. These leaves read only caller-local values.
        self.parameters.len() == node.children.len() && node.children.iter().all(|child|
            matches!(child.op, "local.get" | "i32.const" | "i64.const") && child.children.is_empty())
    }

    fn expand(&self, node: &Node<'a>) -> Node<'a> {
        fn substitute<'a>(body: &Node<'a>, params: &[&str], actual: &[Node<'a>]) -> Node<'a> {
            if body.op == "local.get" {
                let index = params.iter().position(|name| Some(*name) == body.local()).unwrap();
                return actual[index].clone();
            }
            let mut body = body.clone();
            body.children = body.children.iter().map(|child| substitute(child, params, actual)).collect();
            body
        }
        substitute(&self.body, &self.parameters, &node.children)
    }
}

type Producers<'a> = HashMap<&'a str, Producer<'a>>;

fn producer<'p, 'a>(node: &Node<'_>, producers: &'p Producers<'a>) -> Option<&'p Producer<'a>> {
    producers.get(call(node)?).filter(|producer| producer.accepts(node))
}

fn projections(function: &Function<'_>) -> Projection {
    if function.opaque_body() || function.header.iter().any(|node| matches!(node.op, "type" | "export" | "import")) {
        return Projection::new();
    }
    let mut params = BTreeMap::new();
    let mut index = 0;
    for node in function.header.iter().filter(|node| node.op == "param") {
        let [name, ty] = node.args.as_slice() else { return Projection::new() };
        if !name.starts_with('$') { return Projection::new(); }
        if ty == "i32" { params.insert(name.as_ref(), index); }
        index += 1;
    }
    let mut found = Projection::new();
    let mut rejected = HashSet::new();
    fn visit<'a>(node: &'a Node<'a>, parent: Option<(&'a Node<'a>, usize)>, params: &BTreeMap<&str, usize>,
        found: &mut Projection, rejected: &mut HashSet<usize>) {
        if let Some(name) = node.local() {
            if !name.starts_with('$') {
                rejected.extend(params.values());
            }
            if let Some(index) = params.get(name) {
                let accepted = node.op == "local.get" && reads_header(Use { node, parent });
                if !accepted { rejected.insert(*index); }
                if let Some((load, 0)) = parent {
                    if let Some(offset) = offset(load) { found.entry(*index).or_default().insert(offset); }
                }
            }
        }
        for (i, child) in node.children.iter().enumerate() {
            visit(child, Some((node, i)), params, found, rejected);
        }
    }
    for node in &function.body { visit(node, None, &params, &mut found, &mut rejected); }
    found.retain(|key, _| !rejected.contains(key));
    found
}

fn node_id(node: &Node<'_>) -> usize { node as *const Node<'_> as usize }

#[derive(Clone)]
struct Fields {
    tag: String,
    length: String,
    encoding: String,
}

fn named<'a>(op: &'a str, name: &str, children: Vec<Node<'a>>) -> Node<'a> {
    let mut node = Node::new(op, vec![], children);
    node.args.push(Cow::Owned(name.to_owned()));
    node
}

fn get<'a>(name: &str) -> Node<'a> { named("local.get", name, vec![]) }

fn set<'a>(name: &str, value: Node<'a>) -> Node<'a> { named("local.set", name, vec![value]) }

fn header<'a>(offset: usize, value: Node<'a>) -> Node<'a> {
    let args = if offset == 4 { vec!["offset=4"] } else { vec![] };
    Node::new("i32.load", args, vec![value])
}

pub(crate) fn layout_is_certified(functions: &[Function<'_>]) -> bool {
    runtime_functions_are_certified(functions, ["$alloc", "$string"].into_iter().chain(CONSTRUCTORS.iter().copied()))
}

pub(crate) fn runtime_functions_are_certified<'a>(functions: &[Function<'_>], names: impl IntoIterator<Item = &'a str>) -> bool {
    let source = format!("(module {RUNTIME})");
    let Ok((reference, _, _)) = ir::functions(&source) else { return false };
    names.into_iter().all(|name| {
        functions.iter().find(|f| f.name == Some(name)).zip(reference.iter().find(|f| f.name == Some(name)))
            .is_some_and(|(f, expected)| f.header == expected.header && f.body == expected.body)
    })
}

pub(crate) fn optimize<'a>(
    functions: &mut [Function<'a>], names: &mut HashSet<String>, helpers: &mut Vec<String>,
) -> Report {
    optimize_projections(functions, names, helpers, true)
}

pub(crate) fn layout_function(name: &str) -> bool {
    matches!(name, "$alloc" | "$string") || CONSTRUCTORS.contains(&name)
}

pub(crate) fn has_constructor(text: &str) -> bool {
    text.contains("$copy") || text.contains("$reencode")
}

/// Apply the local proof after certifying the module's runtime layout.
pub(crate) fn optimize_local(function: &mut Function<'_>, report: &mut Report) {
    optimize_function(function, report, &HashMap::new(), &HashMap::new(), &mut BTreeMap::new(), &mut HashSet::new());
}

fn optimize_function<'a>(
    function: &mut Function<'a>, report: &mut Report, projections: &HashMap<&'a str, Projection>,
    producers: &Producers<'a>, clones: &mut Clones<'a>, names: &mut HashSet<String>,
) {
    if function.opaque_body() || function.name.is_some_and(layout_function) {
        return;
    }
    let direct = direct_reads(&mut function.body);
    report.candidates += direct;
    report.removed_allocations += direct;
    report.rewritten_loads += direct;
    function.changed |= direct != 0;
    replace(function, report, projections, producers, clones, names);
}

#[derive(Default)]
pub(crate) struct ModuleProjections<'a> {
    originals: BTreeMap<&'a str, Function<'a>>,
    projections: HashMap<&'a str, Projection>,
    producers: Producers<'a>,
    callers: HashSet<usize>,
    clones: Clones<'a>,
}

impl<'a> ModuleProjections<'a> {
    /// Retain only candidate callees, regardless of the caller's WAT batch.
    pub(crate) fn prepare(text: &'a str, spans: &ir::ModuleSpans<'a>, max_function: usize) -> Self {
        let mut plan = Self::default();
        let mut remaining = 8 * 1024 * 1024;
        for (name, span) in &spans.functions {
            let Some(name) = *name else { continue; };
            if span.len() > max_function || span.len() > remaining || !has_constructor(&text[span.clone()]) { continue; }
            let Ok(function) = ir::read_function(text, span.start) else { continue; };
            if let Some(body) = Producer::read(&function) {
                remaining -= span.len();
                plan.producers.insert(name, body);
            }
        }
        let mut targets = HashSet::new();
        for (_, span) in &spans.functions {
            let source = &text[span.clone()];
            if span.len() > max_function || !source.contains("(local.set") {
                continue;
            }
            let Ok(function) = ir::read_function(text, span.start) else { continue; };
            let mut values = HashSet::new();
            for root in &function.body {
                root.walk(&mut |node| {
                    if node.op == "local.set" && node.children.len() == 1
                        && (constructor(&node.children[0]).is_some() || producer(&node.children[0], &plan.producers).is_some())
                    {
                        values.extend(node.local().map(str::to_owned));
                    }
                });
            }
            if values.is_empty() { continue; }
            plan.callers.insert(span.start);
            for root in &function.body {
                root.walk(&mut |node| {
                    if node.children.iter().any(|child| child.op == "local.get"
                        && child.local().is_some_and(|name| values.contains(name)))
                    {
                        // Keep only borrowed names from the original module.
                        if let Some(Cow::Borrowed(target)) = node.args.first().filter(|_| call(node).is_some()) {
                            targets.insert(*target);
                        }
                    }
                });
            }
        }
        let mut remaining = 4 * 1024 * 1024;
        for (name, span) in &spans.functions {
            let Some(name) = *name else { continue; };
            if !targets.contains(name) || span.len() > max_function || span.len() > remaining { continue; }
            let Ok(function) = ir::read_function(text, span.start) else { continue; };
            let projection = projections(&function);
            if !projection.is_empty() {
                remaining -= span.len();
                plan.originals.insert(name, function);
                plan.projections.insert(name, projection);
            }
        }
        plan
    }

    pub(crate) fn includes(&self, start: usize) -> bool {
        self.callers.contains(&start)
    }

    pub(crate) fn apply(&mut self, function: &mut Function<'a>, report: &mut Report, names: &mut HashSet<String>) {
        optimize_function(function, report, &self.projections, &self.producers, &mut self.clones, names);
    }

    pub(crate) fn finish(self, report: &mut Report, helpers: &mut Vec<String>) {
        report.specialized_callees += self.clones.len();
        for ((callee, indices), name) in self.clones {
            helpers.push(format_projection(&self.originals[callee], &indices, &name, &self.projections[callee]));
        }
    }
}

fn optimize_projections<'a>(
    functions: &mut [Function<'a>], names: &mut HashSet<String>, helpers: &mut Vec<String>,
    share_bodies: bool,
) -> Report {
    let mut report = Report::default();
    if !layout_is_certified(functions) {
        return report;
    }
    let projections: HashMap<_, _> = functions.iter().filter_map(|f| {
        let name = f.name?;
        let projections = projections(f);
        (!projections.is_empty()).then(|| (name, projections))
    }).collect();
    let mut clones = BTreeMap::new();
    let originals: Vec<_> = functions.iter().filter(|f| f.name.is_some_and(|name| projections.contains_key(name)))
        .map(|f| Function { span: f.span.clone(), name: f.name, header: f.header.clone(), body: f.body.clone(), changed: false }).collect();
    for f in functions.iter_mut() {
        if f.opaque_body() || f.name.is_some_and(|name| CONSTRUCTORS.contains(&name) || matches!(name, "$alloc" | "$string")) {
            continue;
        }
        let direct = direct_reads(&mut f.body);
        report.candidates += direct;
        report.removed_allocations += direct;
        report.rewritten_loads += direct;
        f.changed |= direct != 0;
        replace(f, &mut report, &projections, &HashMap::new(), &mut clones, names);
    }
    report.specialized_callees = clones.len();
    if clones.is_empty() { return report; }
    let mut called = HashSet::new();
    if share_bodies {
        for function in functions.iter().chain(&originals) {
            for root in &function.body {
                root.walk(&mut |node| {
                    if matches!(node.op, "call" | "return_call") {
                        called.extend(node.args.first().map(ToString::to_string));
                    }
                });
            }
        }
    }
    for original in &originals {
        let callee = original.name.unwrap();
        let variants = clones.iter().filter(|((target, _), _)| *target == callee).collect::<Vec<_>>();
        if variants.is_empty() { continue; }
        let generic = functions.iter_mut().find(|function| function.name == Some(callee)).unwrap();
        if share_bodies
            && (called.contains(callee) || generic.header.iter().any(|node| node.op == "export"))
            && generic.body == original.body
            && share_projection(generic, original, &projections[callee], &variants, names, helpers)
        {
            report.shared_callee_bodies += 1;
        } else {
            for ((_, indices), name) in variants {
                helpers.push(format_projection(original, indices, name, &projections[callee]));
            }
        }
    }
    report
}

fn direct_reads(body: &mut [Node<'_>]) -> usize {
    let mut removed = 0;
    for node in body {
        removed += direct_reads(&mut node.children);
        let Some(slot) = offset(node) else { continue };
        let child = &mut node.children[0];
        let Some(callee) = constructor(child) else { continue };
        if !matches!((slot, callee), (_, "$copy" | "$copy_present") | (4, "$reencode" | "$reencode_present")) {
            continue;
        }
        // Length ignores encoding. Only discard a literal, effect-free argument.
        if child.children.get(1).is_some_and(|arg| arg.op != "i32.const" || !arg.children.is_empty()) {
            continue;
        }
        *child = child.children.remove(0);
        removed += 1;
    }
    removed
}

type Clones<'a> = BTreeMap<(&'a str, Vec<usize>), String>;

fn replace<'a>(
    f: &mut Function<'a>, report: &mut Report, projections: &HashMap<&'a str, Projection>,
    producers: &Producers<'a>, clones: &mut Clones<'a>, names: &mut HashSet<String>,
) {
    if !f.body.iter().any(|root| {
        let mut found = false;
        root.walk(&mut |node| found |= constructor(node).is_some() || producer(node, producers).is_some());
        found
    }) {
        return;
    }
    let mut flow = Flow::default();
    let exit = flow.add(None, vec![]);
    let Some(entry) = flow.sequence(&f.body, exit, &[("", exit)]) else { return };
    let (pred, live) = flow.predecessors(entry);
    let mut defs: BTreeMap<&str, BTreeSet<usize>> = BTreeMap::new();
    let mut uses: HashMap<&str, Vec<usize>> = HashMap::new();
    let locals = f.locals();
    let mut local_names: HashSet<String> = locals.keys().map(|name| (*name).to_owned()).collect();
    for (id, use_) in flow.uses.iter().enumerate() {
        let Some(Use { node, .. }) = use_ else { continue };
        let Some(name) = node.local() else { continue };
        if !name.starts_with('$') { return; }
        if !live.contains(&id) { continue; }
        if node.op == "local.get" {
            uses.entry(name).or_default().push(id);
        } else {
            defs.entry(name).or_default().insert(id);
        }
    }
    let mut allocations = HashMap::new();
    let mut reads = HashMap::new();
    let mut call_reads = HashMap::new();
    let mut declarations = Vec::new();
    for (name, definitions) in defs {
        if locals.get(name) != Some(&"i32") { continue; }
        let mut eligible: BTreeSet<_> = definitions.iter().copied().filter(|id| {
            let node = flow.uses[*id].unwrap().node;
            node.op == "local.set" && node.children.len() == 1
                && (constructor(&node.children[0]).is_some() || producer(&node.children[0], producers).is_some())
        }).collect();
        report.candidates += eligible.len();
        if eligible.is_empty() { continue; }
        let mut reaching = Vec::new();
        for &read in uses.get(name).into_iter().flatten() {
            let mut known = BTreeSet::new();
            let mut visited = HashSet::new();
            let mut unknown = read == entry;
            let mut pending = pred[read].clone();
            while let Some(id) = pending.pop() {
                if !visited.insert(id) { continue; }
                if definitions.contains(&id) {
                    known.insert(id);
                } else {
                    unknown |= id == entry;
                    pending.extend(&pred[id]);
                }
            }
            reaching.push((flow.uses[read].unwrap(), known, unknown));
        }
        loop {
            let before = eligible.len();
            for (use_, known, unknown) in &reaching {
                let projected = use_.parent.is_some_and(|(parent, index)| {
                    call(parent).and_then(|name| projections.get(name)).is_some_and(|p| p.contains_key(&index))
                        && parent.children.iter().all(|child| matches!(child.op, "local.get" | "i32.const" | "i64.const"))
                });
                if *unknown || !(reads_header(*use_) || projected) || !known.is_subset(&eligible) {
                    eligible.retain(|id| !known.contains(id));
                }
            }
            if before == eligible.len() { break; }
        }
        if eligible.is_empty() { continue; }
        let serial = declarations.len();
        let mut local = |kind| {
            let mut name = format!("$scalar_{serial}_{kind}");
            while !local_names.insert(name.clone()) { name.push('_'); }
            let mut decl = named("local", &name, vec![]);
            decl.args.push(Cow::Borrowed("i32"));
            declarations.push(decl);
            name
        };
        let fields = Fields { tag: local("tag"), length: local("length"), encoding: local("encoding") };
        report.removed_allocations += eligible.len();
        for id in eligible.iter() {
            let allocation = flow.uses[*id].unwrap().node;
            report.removed_producer_allocations += usize::from(producer(&allocation.children[0], producers).is_some());
            allocations.insert(node_id(allocation), fields.clone());
        }
        for (use_, known, unknown) in reaching {
            if !unknown && !known.is_empty() && known.is_subset(&eligible) {
                if let Some((parent, index)) = use_.parent {
                    if call(parent).and_then(|name| projections.get(name)).is_some_and(|p| p.contains_key(&index)) {
                        call_reads.insert(node_id(use_.node), fields.clone());
                    }
                }
                if let Some((parent, 0)) = use_.parent {
                    if let Some(offset) = offset(parent) {
                        reads.insert(node_id(parent), if offset == 4 { fields.length.clone() } else { fields.tag.clone() });
                    }
                }
            }
        }
    }
    if allocations.is_empty() { return; }
    report.rewritten_loads += reads.len();
    fn rewrite<'a>(node: &Node<'a>, allocs: &HashMap<usize, Fields>, reads: &HashMap<usize, String>,
        call_reads: &HashMap<usize, Fields>, projections: &HashMap<&'a str, Projection>,
        producers: &Producers<'a>, clones: &mut Clones<'a>, names: &mut HashSet<String>) -> Node<'a> {
        if let Some(name) = reads.get(&node_id(node)) { return get(name); }
        if let Some(fields) = allocs.get(&node_id(node)) {
            let target = node.local().unwrap();
            let original = &node.children[0];
            let expanded = producer(original, producers).map(|producer| producer.expand(original));
            let call = expanded.as_ref().unwrap_or(original);
            let callee = constructor(call).unwrap();
            // Evaluate the constructor's operands before replacing the old local.
            let mut body = Vec::new();
            let source = rewrite(&call.children[0], allocs, reads, call_reads, projections, producers, clones, names);
            let scratch = &fields.length;
            body.push(set(scratch, source));
            if let Some(encoding) = call.children.get(1) {
                body.push(set(&fields.encoding, rewrite(encoding, allocs, reads, call_reads, projections, producers, clones, names)));
            }
            body.push(set(target, get(scratch)));
            let tag = if callee.starts_with("$reencode") {
                let tag = Node::new("i32.or", vec![], vec![Node::new("i32.const", vec!["3"], vec![]),
                    Node::new("i32.shl", vec![], vec![get(&fields.encoding), Node::new("i32.const", vec!["8"], vec![])])]);
                if callee.ends_with("_present") { tag } else {
                    Node::new("if", vec![], vec![Node::new("result", vec!["i32"], vec![]), get(target),
                        Node::new("then", vec![], vec![tag]), Node::new("else", vec![], vec![header(0, get(target))])])
                }
            } else { header(0, get(target)) };
            body.push(set(&fields.tag, tag));
            body.push(set(&fields.length, header(4, get(target))));
            return Node::new("block", vec![], body);
        }
        let mut output = node.clone();
        output.children.clear();
        let projection = call(node).and_then(|name| projections.get_key_value(name));
        if let Some((&callee, projection)) = projection {
            let indices: Vec<_> = node.children.iter().enumerate().filter_map(|(index, child)| {
                (projection.contains_key(&index) && call_reads.contains_key(&node_id(child))).then_some(index)
            }).collect();
            if !indices.is_empty() {
                let serial = clones.len();
                let name = clones.entry((callee, indices.clone())).or_insert_with(|| ir::helper_name(names, "scalar", serial));
                output.args[0] = Cow::Owned(name.clone());
                for (index, child) in node.children.iter().enumerate() {
                    output.children.push(rewrite(child, allocs, reads, call_reads, projections, producers, clones, names));
                    if indices.contains(&index) {
                        let fields = &call_reads[&node_id(child)];
                        output.children.extend(projection[&index].iter().map(|offset| get(if *offset == 0 { &fields.tag } else { &fields.length })));
                    }
                }
                return output;
            }
        }
        output.children = node.children.iter().map(|child| rewrite(child, allocs, reads, call_reads, projections, producers, clones, names)).collect();
        output
    }
    f.body = f.body.iter().map(|node| rewrite(node, &allocations, &reads, &call_reads, projections, producers, clones, names)).collect();
    f.header.extend(declarations);
    f.changed = true;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn optimize_body(body: &str) -> (String, Report, Vec<String>) {
        make_module(body, true)
    }

    fn make_module(body: &str, share_bodies: bool) -> (String, Report, Vec<String>) {
        let inline = crate::string_replace::INLINE_DATA_WAT;
        let text = format!("(module {RUNTIME} {inline} (memory 1) (global $heap (mut i32) (i32.const 4096)) {body})");
        let (mut functions, _, _) = ir::functions(&text).unwrap();
        let mut names = functions.iter().filter_map(|function| function.name.map(str::to_owned)).collect();
        let mut helpers = Vec::new();
        let report = optimize_projections(&mut functions, &mut names, &mut helpers, share_bodies);
        let mut output = String::from("(module (memory (export \"memory\") 1) (global $heap (mut i32) (i32.const 4096))");
        for name in ["end", "cursor", "bad", "table", "body"] {
            output.push_str(&format!("(global ${name} (mut i32) (i32.const 0))"));
        }
        for f in &functions { f.render(&mut output); }
        for helper in &helpers { output.push_str(helper); }
        output.push(')');
        wat::parse_str(&output).unwrap();
        (output, report, helpers)
    }

    #[test]
    fn large_module_replaces_local_allocations_without_reindexing_functions() {
        let inline = crate::string_replace::INLINE_DATA_WAT;
        let globals: String = ["end", "cursor", "bad", "table", "body"].into_iter()
            .map(|name| format!("(global ${name} (mut i32) (i32.const 0))")).collect();
        let source = format!(r#"(module (memory 1) (global $heap (mut i32) (i32.const 4096))
            {globals} {RUNTIME} {inline}
            (func $size (param $input i32) (result i32)
                (i32.load offset=4 (call $copy (local.get $input))))
            (export "size" (func $size)))"#);
        use crate::emission_opt::{optimize_large_module, LargeMode};
        let (optimized, report) = optimize_large_module(&source, LargeMode::Local).unwrap();
        assert_eq!(report.scalar_objects.removed_allocations, 1);
        let optimized = optimized.unwrap();
        assert!(optimized.contains("(export \"size\" (func $size))"));
        assert_eq!(ir::module_spans(&optimized).unwrap().functions.len(), ir::module_spans(&source).unwrap().functions.len());
        wasmparser::Validator::new().validate_all(&wat::parse_str(&optimized).unwrap()).unwrap();
    }

    #[test]
    fn large_module_projects_across_batches_and_keeps_the_pointer_entry() {
        use crate::emission_opt::{optimize_large_module, LargeMode};
        let inline = crate::string_replace::INLINE_DATA_WAT;
        let globals: String = ["end", "cursor", "bad", "table", "body"].into_iter()
            .map(|name| format!("(global ${name} (mut i32) (i32.const 0))")).collect();
        let padding = " ".repeat(1024 * 1024);
        let source = format!(r#"(module (memory (export "memory") 1) (global $heap (mut i32) (i32.const 4096))
            {globals} {RUNTIME} {inline}
            (func $size (param $text i32) (result i32) (i32.load offset=4 (local.get $text)))
            (func $make_copy (param $text i32) (result i32) (call $copy (local.get $text)))
            (func $padding (;{padding};))
            (func (export "run") (param $input i32) (result i32)
              (local $temporary i32)
              (local.set $temporary (call $make_copy (local.get $input)))
              (call $size (local.get $temporary)))
            (export "size" (func $size)))"#);
        let (_, local) = optimize_large_module(&source, LargeMode::Local).unwrap();
        assert_eq!(local.scalar_objects.removed_allocations, 0);
        let (optimized, report) = optimize_large_module(&source, LargeMode::ModuleSharing).unwrap();
        assert_eq!(report.scalar_objects.removed_allocations, 1);
        assert_eq!(report.scalar_objects.removed_producer_allocations, 1);
        assert_eq!(report.scalar_objects.specialized_callees, 1);
        let optimized = optimized.unwrap();
        assert!(optimized.contains("(export \"size\" (func $size))"));
        assert!(optimized.contains("(call $shared_scalar_0"));
        let optimized = wat::parse_str(&optimized).unwrap();
        wasmparser::Validator::new().validate_all(&optimized).unwrap();
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("pointer-original.wasm"), wat::parse_str(&source).unwrap()).unwrap();
            std::fs::write(directory.join("pointer-projected.wasm"), optimized).unwrap();
        }
    }

    #[test]
    fn replaces_both_definitions_and_projects_a_direct_callee() {
        let (output, report, helpers) = optimize_body(r#"
            (func $size (param $value i32) (result i32) (i32.load offset=4 (local.get $value)))
            (func $caller (export "caller") (param $input i32) (param $flag i32) (result i32)
              (local $value i32)
              (if (local.get $flag)
                (then (local.set $value (call $copy (local.get $input))))
                (else (local.set $value (call $reencode (local.get $input) (i32.const 4)))))
              (call $size (local.get $value)))
        "#);
        assert_eq!(report.removed_allocations, 2);
        assert_eq!(report.specialized_callees, 1);
        assert!(output.contains("(call $shared_scalar_0"));
        assert!(helpers[0].contains("(local.get $scalar_parameter_0_4)"));
    }

    #[test]
    fn shares_large_body_between_pointer_and_scalar_arguments() {
        let mut body = String::from(r#"
            (func $size (param $value i32) (result i32) (local $result i32)
              (local.set $result (i32.load offset=4 (local.get $value)))
        "#);
        for i in 0..180 {
            body.push_str(&format!("(local.set $result (i32.xor (local.get $result) (i32.const {i})))"));
        }
        body.push_str(r#"
              (local.get $result))
            (func (export "generic") (param $value i32) (result i32)
              (call $size (local.get $value)))
            (func (export "projected") (param $value i32) (result i32)
              (local $copy i32)
              (local.set $copy (call $copy (local.get $value)))
              (call $size (local.get $copy)))
        "#);
        let (output, report, _) = optimize_body(&body);
        assert_eq!(report.shared_callee_bodies, 1);
        assert_eq!(output.matches("(i32.xor (local.get $result)").count(), 180);
        assert_eq!(output.matches("(call $shared_scalar_body_0").count(), 2);
        let (unshared, report, _) = make_module(&body, false);
        assert_eq!(report.shared_callee_bodies, 0);
        assert_eq!(unshared.matches("(i32.xor (local.get $result)").count(), 360);
        let binaries = [unshared, output].map(|wat| {
            let wasm = wat::parse_str(wat).unwrap();
            wasmparser::Validator::new().validate_all(&wasm).unwrap();
            crate::wasm_prune::strip_debug_names(wasm).unwrap().0
        });
        assert!(binaries[1].len() < binaries[0].len());
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            for (file, wasm) in ["scalar-unshared.wasm", "scalar-shared.wasm"].into_iter().zip(binaries) {
                std::fs::write(directory.join(file), wasm).unwrap();
            }
        }
    }

    #[test]
    fn retains_an_allocation_reaching_a_pointer_use_or_an_unknown_definition() {
        let (_, report, _) = optimize_body(r#"
            (func $mixed (param $input i32) (param $flag i32) (result i32)
              (local $value i32)
              (if (local.get $flag) (then (local.set $value (call $copy (local.get $input)))))
              (i32.load offset=4 (local.get $value)))
            (func $identity (param $input i32) (result i32)
              (local $value i32)
              (local.set $value (call $copy (local.get $input)))
              (i32.eq (local.get $value) (local.get $input)))
        "#);
        assert_eq!(report.candidates, 2);
        assert_eq!(report.removed_allocations, 0);
    }
}

fn format_projection<'a>(original: &Function<'a>, indices: &[usize], name: &str, projection: &Projection) -> String {
    let mut occupied: HashSet<String> = original.locals().keys().map(|name| (*name).to_owned()).collect();
    let mut fields = HashMap::new();
    let mut header = Vec::new();
    let mut index = 0;
    for node in &original.header {
        if node.op == "export" { continue; }
        header.push(node.clone());
        if node.op != "param" { continue; }
        if indices.contains(&index) {
            let parameter = node.args[0].as_ref();
            for offset in &projection[&index] {
                let mut name = format!("$scalar_parameter_{index}_{offset}");
                while !occupied.insert(name.clone()) { name.push('_'); }
                let mut param = named("param", &name, vec![]);
                param.args.push(Cow::Borrowed("i32"));
                header.push(param);
                fields.insert((parameter, *offset), name);
            }
        }
        index += 1;
    }
    fn project<'a>(node: &Node<'a>, fields: &HashMap<(&str, usize), String>) -> Node<'a> {
        if let Some(offset) = offset(node) {
            if let Some(name) = node.children[0].local().and_then(|local| fields.get(&(local, offset))) {
                return get(name);
            }
        }
        let mut output = node.clone();
        output.children = node.children.iter().map(|child| project(child, fields)).collect();
        output
    }
    let mut out = format!("(func {name}");
    for node in header.iter() {
        out.push(' ');
        node.render(&mut out);
    }
    for node in &original.body {
        out.push(' ');
        project(node, &fields).render(&mut out);
    }
    out.push(')');
    out
}

/// Both ABIs come from the same proven scalar projection. Keep the header load
/// lazy so that a projected call never reads the original pointer's memory.
fn share_projection<'a>(
    generic: &mut Function<'a>, original: &Function<'a>, projection: &Projection,
    variants: &[(&(&str, Vec<usize>), &String)], names: &mut HashSet<String>, helpers: &mut Vec<String>,
) -> bool {
    let indices: BTreeSet<_> = variants.iter().flat_map(|((_, indices), _)| indices.iter().copied()).collect();
    let params: Vec<_> = original.header.iter().filter(|node| node.op == "param")
        .map(|node| node.args[0].as_ref()).collect();
    let mut fields = BTreeMap::new();
    let mut modes = BTreeMap::new();
    let mut occupied: HashSet<_> = original.locals().keys().map(ToString::to_string).collect();
    let mut local = |mut name: String| {
        while !occupied.insert(name.clone()) { name.push('_'); }
        name
    };
    for &index in &indices {
        modes.insert(index, local(format!("$scalar_mode_{index}")));
        for &slot in &projection[&index] {
            fields.insert((index, slot), local(format!("$scalar_parameter_{index}_{slot}")));
        }
    }
    let field = |node: &Node<'_>| {
        let slot = offset(node)?;
        (node.children[0].op == "local.get").then_some(())?;
        let name = node.children[0].local()?;
        let index = params.iter().position(|&param| param == name)?;
        fields.get(&(index, slot)).map(|value| (index, value))
    };
    let (mut instructions, mut loads) = (0, 0);
    for root in &original.body {
        root.walk(&mut |node| { instructions += 1; loads += usize::from(field(node).is_some()); });
    }
    if instructions < 512 || instructions < 10 * loads + 12 * (fields.len() + modes.len()) {
        return false;
    }
    let name = ir::helper_name(names, "scalar_body", helpers.len());
    let mut out = format!("(func {name}");
    let param = |name: &str| {
        let mut node = named("param", name, vec![]);
        node.args.push(Cow::Borrowed("i32"));
        node
    };
    for node in original.header.iter().filter(|node| node.op == "param") {
        node.render(&mut out);
    }
    for value in fields.values() { param(value).render(&mut out); }
    for mode in modes.values() { param(mode).render(&mut out); }
    for node in original.header.iter().filter(|node| !matches!(node.op, "param" | "export")) {
        node.render(&mut out);
    }
    fn rewrite<'a>(node: &Node<'a>, field: &impl Fn(&Node<'a>) -> Option<(String, String)>) -> Node<'a> {
        if let Some((mode, value)) = field(node) {
            return Node::new("if", vec![], vec![Node::new("result", vec!["i32"], vec![]), get(&mode),
                Node::new("then", vec![], vec![get(&value)]), Node::new("else", vec![], vec![node.clone()])]);
        }
        let mut result = node.clone();
        result.children = node.children.iter().map(|child| rewrite(child, field)).collect();
        result
    }
    for node in &original.body {
        rewrite(node, &|node| field(node).map(|(index, value)| (modes[&index].clone(), value.clone()))).render(&mut out);
    }
    out.push(')');
    helpers.push(out);
    let constant = |digit| Node::new("i32.const", vec![digit], vec![]);
    let wrapper = |selected: &[usize]| named("call", &name, params.iter().map(|p| get(p))
        .chain(fields.iter().map(|((index, _), value)| if selected.contains(index) { get(value) } else { constant("0") }))
        .chain(modes.keys().map(|index| constant(if selected.contains(index) { "1" } else { "0" })))
        .collect());
    generic.body = vec![wrapper(&[])];
    generic.header.retain(|node| node.op != "local");
    generic.changed = true;
    for ((_, selected), variant) in variants {
        let mut out = format!("(func {variant}");
        for (index, node) in original.header.iter().filter(|node| node.op == "param").enumerate() {
            node.render(&mut out);
            if selected.contains(&index) {
                for slot in &projection[&index] { param(&fields[&(index, *slot)]).render(&mut out); }
            }
        }
        for node in original.header.iter().filter(|node| node.op == "result") { node.render(&mut out); }
        wrapper(selected).render(&mut out);
        out.push(')');
        helpers.push(out);
    }
    true
}
