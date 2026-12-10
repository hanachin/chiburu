//! Outline typed, stack-balanced straight-line sequences. The call takes
//! read-before-write locals and returns every changed local in write order.
use crate::emission_ir::{self as ir, Function, Node, Signatures};
use indexmap::{IndexMap, IndexSet};
use serde::Serialize;
use std::{borrow::Cow, collections::{HashMap, HashSet}, fmt::Write};

#[derive(Default, Serialize)]
pub(crate) struct Report {
    pub(crate) helpers: usize,
    sites: usize,
    minimum_bytes_saved: usize,
    functions: Vec<Outlined>,
    scan_limited: bool,
}

impl Report {
    pub(crate) fn extend(&mut self, next: Self) {
        self.helpers += next.helpers;
        self.sites += next.sites;
        self.minimum_bytes_saved += next.minimum_bytes_saved;
        self.functions.extend(next.functions);
        self.scan_limited |= next.scan_limited;
    }
}

#[derive(Serialize)]
struct Outlined {
    function: String,
    sites: usize,
    inputs: usize,
    outputs: usize,
    minimum_bytes_saved: usize,
}

#[derive(Default)]
struct Cost {
    nodes: usize,
    lower: usize,
    upper: usize,
}

fn inspect<'a>(
    node: &Node<'a>, locals: &HashMap<&'a str, &'a str>, calls: &Signatures<'a>,
    stack: &mut Vec<&'a str>, cost: &mut Cost, root: bool,
) -> Option<()> {
    let sig = ir::instruction(node, locals, calls)?;
    let mut operands = Vec::new();
    for child in &node.children {
        inspect(child, locals, calls, &mut operands, cost, false)?;
    }
    if operands != sig.params {
        if !root || !node.children.is_empty() || node.op != "local.set"
            || stack.last() != sig.params.first() {
            return None;
        }
        stack.pop();
    }
    stack.extend(sig.results);
    let (lower, upper) = if node.local().is_some() {
        (2, 2)
    } else if node.op == "call" {
        (2, 6)
    } else if node.op.ends_with(".const") {
        (2, 11)
    } else if node.op.contains(".load") || node.op.contains(".store") {
        (3, 11)
    } else if node.op.starts_with("memory.") {
        (2, 12)
    } else {
        (1, 1)
    };
    cost.nodes += 1;
    cost.lower += lower;
    cost.upper += upper;
    Some(())
}

#[derive(PartialEq, Eq, Hash)]
struct Key<'a> {
    types: Vec<&'a str>,
    inputs: Vec<usize>,
    outputs: Vec<usize>,
    code: String,
}

fn canonical<'a>(nodes: &[Node<'a>], locals: &HashMap<&'a str, &'a str>) -> (Key<'a>, Vec<String>) {
    let mut names = IndexMap::<String, String>::new();
    let mut inputs = IndexSet::new();
    let mut outputs = IndexSet::new();
    fn register(
        node: &Node<'_>, names: &mut IndexMap<String, String>,
        inputs: &mut IndexSet<usize>, outputs: &mut IndexSet<usize>,
    ) {
        for child in &node.children {
            register(child, names, inputs, outputs);
        }
        if let Some(name) = node.local() {
            let next = names.len();
            let entry = names.entry(name.to_owned());
            let index = entry.index();
            entry.or_insert_with(|| format!("$v{next}"));
            if node.op == "local.get" && !outputs.contains(&index) {
                inputs.insert(index);
            } else if node.op != "local.get" {
                outputs.insert(index);
            }
        }
    }
    let mut code = String::new();
    for node in nodes {
        register(node, &mut names, &mut inputs, &mut outputs);
        code.push(' ');
        node.render_locals(&mut code, &|name| names[name].as_str());
    }
    let names = names.into_keys().collect::<Vec<_>>();
    let types = names.iter().map(|name| locals[name.as_str()]).collect();
    (Key { types, inputs: inputs.into_iter().collect(), outputs: outputs.into_iter().collect(), code }, names)
}

struct Site {
    function: usize,
    body: usize,
    start: usize,
    end: usize,
    names: Vec<String>,
}

struct Candidate {
    sites: Vec<Site>,
    saving: usize,
    helper: usize,
    minimum_sites: usize,
}

const WINDOW: usize = 8;

fn body_sites<'a>(
    nodes: &[Node<'a>], function: usize, body: usize, locals: &HashMap<&'a str, &'a str>,
    calls: &Signatures<'a>, candidates: &mut IndexMap<Key<'a>, Candidate>,
    remaining: &mut usize,
) {
    for start in 0..nodes.len() {
        let mut stack = Vec::new();
        let mut cost = Cost::default();
        for end in start..(start + WINDOW).min(nodes.len()) {
            if inspect(&nodes[end], locals, calls, &mut stack, &mut cost, true).is_none() || cost.nodes > 240 {
                break;
            }
            if !stack.is_empty() || cost.nodes < 18 {
                continue;
            }
            let (key, names) = canonical(&nodes[start..=end], locals);
            if names.len() > 16 || key.inputs.len() > 8 || key.outputs.len() > 8 {
                continue;
            }
            let replacement = 6 * (1 + key.inputs.len() + key.outputs.len());
            if cost.lower <= replacement {
                continue;
            }
            let helper = cost.upper + 64 + 4 * names.len() + 2 * key.outputs.len();
            let charge = 80 + names.iter().map(|name| name.len() + 24).sum::<usize>()
                + if candidates.contains_key(&key) { 0 } else {
                    key.code.len() + 256 + 16 * key.types.len()
                };
            if charge > *remaining {
                *remaining = 0;
                return;
            }
            *remaining -= charge;
            candidates.entry(key).or_insert_with(|| Candidate {
                sites: Vec::new(), saving: cost.lower - replacement, helper, minimum_sites: 3,
            }).sites.push(Site { function, body, start, end: end + 1, names });
        }
    }
}

struct Edit {
    start: usize,
    end: usize,
    replacement: Vec<Node<'static>>,
}

fn replacement(site: &Site, key: &Key<'_>, name: &str) -> Vec<Node<'static>> {
    let local = |op, index: usize| {
        let mut node = Node::new(op, vec![], vec![]);
        node.args.push(Cow::Owned(site.names[index].clone()));
        node
    };
    let mut call = Node::new("call", vec![], key.inputs.iter().map(|&index| local("local.get", index)).collect());
    call.args.push(Cow::Owned(name.into()));
    let mut nodes = vec![call];
    nodes.extend(key.outputs.iter().rev().map(|&index| local("local.set", index)));
    nodes
}

pub(crate) struct Scan<'a> {
    candidates: IndexMap<Key<'a>, Candidate>,
    remaining: usize,
}

impl<'a> Scan<'a> {
    pub(crate) fn new(budget: usize) -> Self {
        Self { candidates: IndexMap::new(), remaining: budget }
    }

    fn blocked(function: &Function<'_>) -> bool {
        let mut blocked = function.opaque_body();
        for node in &function.body {
            node.walk(&mut |node| {
                blocked |= matches!(node.op, "try" | "try_table" | "catch" | "catch_all" | "delegate" | "rethrow");
            });
        }
        blocked
    }

    // Compare long function prefixes directly. Extending the sliding window
    // at every statement would generate quadratic numbers of candidates.
    fn shared_prefixes(&mut self, functions: &[Function<'a>], calls: &Signatures<'a>) {
        let mut groups = IndexMap::<&[Node<'a>], Vec<usize>>::new();
        for (index, function) in functions.iter().enumerate() {
            if function.body.len() > WINDOW && !Self::blocked(function) {
                groups.entry(&function.body[..WINDOW]).or_default().push(index);
            }
        }
        for group in groups.values().filter(|indices| indices.len() >= 2) {
            let first = &functions[group[0]].body;
            let mut count = first.len();
            for &index in &group[1..] {
                count = first[..count].iter().zip(&functions[index].body)
                    .take_while(|(left, right)| left == right).count();
            }
            if count <= WINDOW { continue; }
            for &index in group {
                let locals = functions[index].locals();
                let mut stack = Vec::new();
                let mut cost = Cost::default();
                let mut end = 0;
                let mut lower = 0;
                for (position, node) in first[..count].iter().enumerate() {
                    if inspect(node, &locals, calls, &mut stack, &mut cost, true).is_none() { break; }
                    if stack.is_empty() {
                        end = position + 1;
                        lower = cost.lower;
                    }
                }
                if end <= WINDOW { continue; }
                let (key, names) = canonical(&first[..end], &locals);
                if names.len() > 16 || key.inputs.len() > 8 || key.outputs.len() > 8 { continue; }
                let replacement = 6 * (1 + key.inputs.len() + key.outputs.len());
                if lower <= replacement { continue; }
                // One copy moves intact to the helper. Its immediates keep
                // their widths and its renamed local indices all fit one byte.
                let helper = lower + 64 + 4 * names.len() + 2 * key.outputs.len();
                self.candidates.entry(key).or_insert_with(|| Candidate {
                    sites: Vec::new(), saving: lower - replacement, helper, minimum_sites: 2,
                }).sites.push(Site { function: index, body: 0, start: 0, end, names });
            }
        }
    }

    pub(crate) fn visit(&mut self, index: usize, function: &Function<'a>, calls: &Signatures<'a>) {
        if self.remaining == 0 || Self::blocked(function) {
            return;
        }
        let locals = function.locals();
        let mut body = 0;
        ir::visit_bodies(&function.body, &mut |nodes| {
            if self.remaining != 0 {
                body_sites(nodes, index, body, &locals, calls, &mut self.candidates, &mut self.remaining);
            }
            body += 1;
        });
    }
}

#[derive(Default)]
pub(crate) struct Changes(HashMap<usize, HashMap<usize, Vec<Edit>>>);

impl Changes {
    pub(crate) fn apply<'a>(&mut self, index: usize, function: &mut Function<'a>) {
        let Some(mut changes) = self.0.remove(&index) else { return; };
        fn apply<'a>(
            nodes: &mut Vec<Node<'a>>, start: usize, body: &mut usize,
            changes: &mut HashMap<usize, Vec<Edit>>,
        ) {
            let id = *body;
            *body += 1;
            ir::edit_bodies(&mut nodes[start..], &mut |nested, start| {
                apply(nested, start, body, changes);
            });
            if let Some(mut edits) = changes.remove(&id) {
                edits.sort_by_key(|edit| std::cmp::Reverse(edit.start));
                for edit in edits {
                    nodes.splice(start + edit.start..start + edit.end, edit.replacement);
                }
            }
        }
        apply(&mut function.body, 0, &mut 0, &mut changes);
        debug_assert!(changes.is_empty());
        function.changed = true;
    }
}

impl Scan<'_> {
    pub(crate) fn select(
        self, names: &mut HashSet<String>, existing: usize, first_helper: usize,
    ) -> (Vec<String>, Report, Changes) {
        let mut ranked = self.candidates.into_iter()
            .filter(|(_, c)| c.sites.len() >= c.minimum_sites).collect::<Vec<_>>();
        ranked.sort_by_key(|(_, c)| std::cmp::Reverse(c.sites.len() as isize * c.saving as isize - c.helper as isize));
        let limit = if existing < 128 { 24.min(128 - existing) } else { 24 };
        let mut occupied = HashSet::new();
        let mut changes = Changes::default();
        let mut helpers = Vec::new();
        let mut report = Report { scan_limited: self.remaining == 0, ..Report::default() };
        for (key, candidate) in ranked {
            if helpers.len() >= limit {
                break;
            }
            let mut tentative = HashSet::new();
            let mut selected = Vec::new();
            for site in candidate.sites {
                let slots = (site.start..site.end).map(|index| (site.function, site.body, index));
                if slots.clone().all(|slot| !occupied.contains(&slot) && !tentative.contains(&slot)) {
                    tentative.extend(slots);
                    selected.push(site);
                }
            }
            let saved = (selected.len() * candidate.saving).saturating_sub(candidate.helper);
            if selected.len() < candidate.minimum_sites || saved == 0 {
                continue;
            }
            let name = ir::helper_name(names, "sequence", first_helper + helpers.len());
            let mut helper = format!("(func {name}");
            for &index in &key.inputs {
                write!(helper, " (param $v{index} {})", key.types[index]).unwrap();
            }
            for &index in &key.outputs {
                write!(helper, " (result {})", key.types[index]).unwrap();
            }
            for (index, ty) in key.types.iter().enumerate() {
                if !key.inputs.contains(&index) {
                    write!(helper, " (local $v{index} {ty})").unwrap();
                }
            }
            helper.push_str(&key.code);
            for &index in &key.outputs {
                write!(helper, " (local.get $v{index})").unwrap();
            }
            helper.push(')');
            helpers.push(helper);
            for site in &selected {
                changes.0.entry(site.function).or_default().entry(site.body).or_default().push(Edit {
                    start: site.start, end: site.end, replacement: replacement(site, &key, &name),
                });
            }
            occupied.extend(tentative);
            report.sites += selected.len();
            report.minimum_bytes_saved += saved;
            report.functions.push(Outlined {
                function: name, sites: selected.len(), inputs: key.inputs.len(), outputs: key.outputs.len(),
                minimum_bytes_saved: saved,
            });
        }
        report.helpers = helpers.len();
        (helpers, report, changes)
    }
}

pub(crate) fn outline<'a>(
    functions: &mut [Function<'a>], calls: &Signatures<'a>, names: &mut HashSet<String>,
    imports_and_helpers: usize, first_helper: usize,
) -> (Vec<String>, Report) {
    let mut scan = Scan::new(usize::MAX);
    scan.shared_prefixes(functions, calls);
    for (index, function) in functions.iter().enumerate() {
        scan.visit(index, function, calls);
    }
    let (helpers, report, mut changes) = scan.select(names, imports_and_helpers + functions.len(), first_helper);
    for (index, function) in functions.iter_mut().enumerate() {
        changes.apply(index, function);
    }
    debug_assert!(changes.0.is_empty());
    (helpers, report)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn two_long_prefixes_share_effects_and_leave_distinct_tails_in_place() {
        let mut source = String::from(r#"(module
            (import "env" "step" (func $step (param i32) (result i32)))"#);
        for tail in [7, 9] {
            write!(source, r#"(func (export "f{tail}") (param $x i32) (result i32)"#).unwrap();
            for offset in 0..40 {
                write!(source, "(local.set $x (call $step (i32.add (local.get $x) (i32.const {offset}))))").unwrap();
            }
            write!(source, "(i32.xor (local.get $x) (i32.const {tail})))").unwrap();
        }
        source.push(')');
        let (optimized, _) = crate::emission_opt::optimize(&source, true).unwrap();
        let optimized = optimized.unwrap();
        let (functions, _, _) = ir::functions(&optimized).unwrap();
        let [left, right, shared] = functions.as_slice() else { panic!("expected one shared prefix") };
        let signature = shared.signature().unwrap();
        assert_eq!(signature.params, ["i32"]);
        assert_eq!(signature.results, ["i32"]);
        assert_eq!(shared.body.len(), 41);
        assert_eq!(shared.body.last().unwrap().op, "local.get");
        for (caller, tail) in [(left, "7"), (right, "9")] {
            assert_eq!(caller.body[0].args[0], shared.name.unwrap());
            assert_eq!(caller.body[1].op, "local.set");
            assert_eq!(caller.body[2].children[1].args[0], tail);
        }
        let binary = wat::parse_str(&optimized).unwrap();
        wasmparser::Validator::new().validate_all(&binary).unwrap();
        assert!(binary.len() < wat::parse_str(&source).unwrap().len());
    }
}
