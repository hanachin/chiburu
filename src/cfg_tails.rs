//! Share typed terminal suffixes of acyclic continuation code.
//!
//! The generated Wasm has lexical forward branches. A shared suffix is
//! entered by leaving a result-free block, with the same locals and stack.
//! Separate continuation functions can share a helper with an explicit
//! parameter for each local referenced by the closed suffix.
use crate::emission_ir::{self as ir, Function, Node, Signatures};
use serde::Serialize;
use std::{borrow::Cow, collections::{BTreeMap, HashMap, HashSet}, fmt::Write};

#[derive(Default, Serialize)]
pub(crate) struct Report {
    instruction_visits: usize,
    suffix_visits: usize,
    instructions_saved: usize,
    shared_tails: usize,
    continuation_helpers: usize,
    continuation_sites: usize,
}

#[derive(Clone, Copy)]
struct Stack {
    needed: usize,
    delta: isize,
    terminal: bool,
}

impl Stack {
    const EMPTY: Self = Self { needed: 0, delta: 0, terminal: false };

    fn then(self, next: Self) -> Self {
        if self.terminal {
            return self;
        }
        Self {
            needed: self.needed.max(next.needed.saturating_add_signed(-self.delta)),
            delta: self.delta + next.delta,
            terminal: next.terminal,
        }
    }

    fn effect(inputs: usize, outputs: usize, terminal: bool) -> Self {
        Self { needed: inputs, delta: outputs as isize - inputs as isize, terminal }
    }
}

struct Atom {
    weight: usize,
    minimum_bytes: usize,
    stack: Option<Stack>,
}

#[derive(Hash, PartialEq, Eq)]
struct Key<'a> {
    op: &'a str,
    args: &'a [Cow<'a, str>],
    children: Vec<usize>,
    local_type: Option<&'a str>,
    return_arity: Option<usize>,
}

fn intern<'a, 'node>(
    node: &'node Node<'a>, locals: &HashMap<&'a str, &'a str>, calls: &Signatures<'a>,
    results: usize, atoms: &mut Vec<Atom>, ids: &mut HashMap<Key<'node>, usize>,
    visits: &mut usize,
) -> usize where 'a: 'node {
    *visits += 1;
    let children = node.children.iter()
        .map(|child| intern(child, locals, calls, results, atoms, ids, visits)).collect::<Vec<_>>();
    let key = Key {
        op: node.op, args: &node.args, children,
        local_type: node.local().and_then(|name| locals.get(name)).copied(),
        return_arity: (node.op == "return").then_some(results),
    };
    if let Some(&id) = ids.get(&key) {
        return id;
    }
    let id = atoms.len();
    let mut weight = 1;
    let mut minimum_bytes = match node.op {
        "result" | "then" => 0,
        op if node.local().is_some() || matches!(op, "call" | "global.get" | "global.set")
            || op.ends_with(".const") => 2,
        _ => 1,
    };
    for &child in &key.children {
        weight += atoms[child].weight;
        minimum_bytes += atoms[child].minimum_bytes;
    }
    let effects = |range: &[usize]| {
        range.iter().try_fold(Stack::EMPTY, |stack, &id| Some(stack.then(atoms[id].stack?)))
    };
    let stack = match node.op {
        "if" | "block" if node.args.is_empty() => {
            let (results, start) = match node.children.first() {
                Some(decl) if decl.op == "result" && decl.children.is_empty()
                    && decl.args.iter().all(|ty| ir::integer(ty)) => (decl.args.len(), 1),
                _ => (0, 0),
            };
            let body = &key.children[start..];
            let closed = |effect: Stack| {
                effect.needed == 0 && (effect.terminal || effect.delta == results as isize)
            };
            // At the enclosing validation frame, the declared results are
            // available even if every arm exits the function at runtime.
            if node.op == "block" {
                effects(body).filter(|&effect| closed(effect))
                    .map(|_| Stack::effect(0, results, false))
            } else {
                match &node.children[start..] {
                    [_, yes, no] if yes.op == "then" && no.op == "else" => {
                        effects(&body[..1]).zip(atoms[body[1]].stack).zip(atoms[body[2]].stack)
                            .filter(|&((condition, yes), no)| !condition.terminal && closed(yes) && closed(no))
                            .map(|((condition, _), _)| condition.then(Stack::effect(1, results, false)))
                    }
                    [_, yes] if yes.op == "then" && results == 0 => {
                        effects(&body[..1]).zip(atoms[body[1]].stack)
                            .filter(|&(condition, yes)| !condition.terminal && closed(yes))
                            .map(|(condition, _)| condition.then(Stack::effect(1, 0, false)))
                    }
                    _ => None,
                }
            }
        }
        "then" | "else" if node.args.is_empty() => effects(&key.children),
        _ => {
            let effect = match node.op {
                "return" if node.args.is_empty() => Some(Stack::effect(results, 0, true)),
                "unreachable" if node.args.is_empty() && node.children.is_empty() =>
                    Some(Stack::effect(0, 0, true)),
                "drop" if node.args.is_empty() => Some(Stack::effect(1, 0, false)),
                "global.get" if node.args.len() == 1 => Some(Stack::effect(0, 1, false)),
                "global.set" if node.args.len() == 1 => Some(Stack::effect(1, 0, false)),
                "nop" if node.args.is_empty() && node.children.is_empty() => Some(Stack::EMPTY),
                _ => ir::instruction(node, locals, calls).map(|sig| {
                    Stack::effect(sig.params.len(), sig.results.len(), false)
                }),
            };
            effects(&key.children).zip(effect).map(|(children, operation)| children.then(operation))
        }
    };
    atoms.push(Atom { weight, minimum_bytes, stack });
    ids.insert(key, id);
    id
}

fn share<'a>(
    node: &mut Node<'a>, locals: &HashMap<&'a str, &'a str>, calls: &Signatures<'a>,
    function_results: usize, report: &mut Report,
) -> bool {
    if node.op == "loop" {
        return false;
    }
    let mut changed = false;
    for child in &mut node.children {
        changed |= share(child, locals, calls, function_results, report);
    }
    if node.op != "if" || !node.args.is_empty() {
        return changed;
    }
    let (count, test, yes, no) = match node.children.as_slice() {
        [test, yes, no] => (0, test, yes, no),
        [result, test, yes, no] if result.op == "result" && !result.args.is_empty()
            && result.args.iter().all(|ty| ir::integer(ty)) =>
            (result.args.len() as isize, test, yes, no),
        _ => return changed,
    };
    if yes.op != "then" || no.op != "else" || !yes.args.is_empty() || !no.args.is_empty() {
        return changed;
    }
    let mut ids = HashMap::new();
    let mut atoms = Vec::new();
    let mut stack = Stack::EMPTY;
    let mut cost = 0;
    let mut bytes = 0;
    let condition = intern(test, locals, calls, function_results,
                           &mut atoms, &mut ids, &mut report.instruction_visits);
    if !atoms[condition].stack.is_some_and(|effect| {
        effect.needed == 0 && effect.delta == 1 && !effect.terminal
    }) {
        return changed;
    }
    let mut cut = None;
    for (index, (a, b)) in yes.children.iter().rev().zip(no.children.iter().rev()).enumerate() {
        let a = intern(a, locals, calls, function_results, &mut atoms, &mut ids, &mut report.instruction_visits);
        let b = intern(b, locals, calls, function_results, &mut atoms, &mut ids, &mut report.instruction_visits);
        report.suffix_visits += 1;
        if a != b {
            break;
        }
        let atom = &atoms[a];
        let Some(effect) = &atom.stack else { break };
        stack = effect.then(stack);
        cost += atom.weight;
        bytes += atom.minimum_bytes;
        // The outer block takes over the original result type. The new
        // empty-result control frame adds three bytes to the shared form.
        if bytes > 3 && stack.needed == 0 && (stack.terminal || stack.delta == count) {
            cut = Some((index + 1, cost, stack.terminal));
        }
    }
    let Some((length, cost, terminal)) = cut else { return changed };
    if terminal {
        for arm in [yes, no] {
            let mut prefix = Stack::EMPTY;
            for instruction in &arm.children[..arm.children.len() - length] {
                let id = intern(instruction, locals, calls, function_results,
                                &mut atoms, &mut ids, &mut report.instruction_visits);
                let Some(effect) = atoms[id].stack else { return changed };
                prefix = prefix.then(effect);
            }
            if prefix.needed != 0 || (!prefix.terminal && prefix.delta != 0) {
                return changed;
            }
        }
    }
    // An unnamed if still introduces a relative label. A transfer in
    // its predicate or arms could change target when a block is inserted.
    let mut labelled = false;
    for arm in [test, yes, no] {
        arm.walk(&mut |part| labelled |= part.op.starts_with("br") || matches!(part.op, "try" | "try_table" | "delegate" | "rethrow"));
    }
    if labelled {
        return changed;
    }
    let mut parts = std::mem::take(&mut node.children).into_iter();
    let result = (count != 0).then(|| parts.next().unwrap());
    let test = parts.next().unwrap();
    let mut yes = parts.next().unwrap();
    let mut no = parts.next().unwrap();
    let suffix = yes.children.split_off(yes.children.len() - length);
    no.children.truncate(no.children.len() - length);
    let mut body = result.into_iter().collect::<Vec<_>>();
    body.push(Node::new("if", vec![], vec![test, yes, no]));
    body.extend(suffix);
    *node = Node::new("block", vec![], body);
    report.shared_tails += 1;
    report.instructions_saved += cost - 1;
    true
}

pub(crate) fn factor<'a>(functions: &mut [Function<'a>], calls: &Signatures<'a>) -> Report {
    let mut report = Report::default();
    factor_into(functions, calls, &mut report);
    report
}

pub(crate) fn factor_into<'a>(functions: &mut [Function<'a>], calls: &Signatures<'a>, report: &mut Report) {
    for function in functions {
        if function.opaque_body() {
            continue;
        }
        let Some(signature) = function.signature() else { continue };
        let locals = function.locals();
        for node in &mut function.body {
            function.changed |= share(node, &locals, calls, signature.results.len(), report);
        }
    }
}

#[derive(Clone, Copy)]
struct Suffix {
    next: usize,
    length: usize,
    weight: usize,
    minimum_bytes: usize,
    stack: Stack,
}

struct Suffixes {
    links: Vec<Suffix>,
    roots: Vec<usize>,
}

impl Suffixes {
    fn new<'a>(functions: &[Function<'a>], calls: &Signatures<'a>, report: &mut Report) -> Self {
        let mut atoms = Vec::new();
        let mut ids = HashMap::new();
        let mut suffix_ids = HashMap::new();
        let mut links = vec![Suffix { next: 0, length: 0, weight: 0, minimum_bytes: 0, stack: Stack::EMPTY }];
        let mut roots = Vec::with_capacity(functions.len());
        for function in functions {
            let signature = function.signature();
            let eligible = signature.as_ref().is_some_and(|sig|
                sig.results.iter().all(|ty| ir::integer(ty)));
            let mut root = 0;
            if eligible && !function.opaque_body() {
                let signature = signature.unwrap();
                let locals = function.locals();
                // Only a terminal suffix without branch targets crosses
                // the call boundary. A loop or unknown instruction ends
                // the scan, even when it looks identical in another function.
                for node in function.body.iter().rev() {
                    let atom = intern(node, &locals, calls, signature.results.len(),
                                      &mut atoms, &mut ids, &mut report.instruction_visits);
                    let atom_info = &atoms[atom];
                    let Some(stack) = atom_info.stack else { break };
                    report.suffix_visits += 1;
                    let next = links.len();
                    let id = *suffix_ids.entry((atom, root)).or_insert(next);
                    if id == next {
                        let tail = links[root];
                        links.push(Suffix {
                            next: root, length: tail.length + 1, weight: atom_info.weight + tail.weight,
                            minimum_bytes: atom_info.minimum_bytes + tail.minimum_bytes,
                            stack: stack.then(tail.stack),
                        });
                    }
                    root = id;
                }
            }
            roots.push(root);
        }
        Self { links, roots }
    }

    fn groups(&self, result_types: &[Option<Vec<&str>>]) -> BTreeMap<(usize, usize), Vec<usize>> {
        let mut counts = vec![BTreeMap::<usize, usize>::new(); self.links.len()];
        let mut signatures = HashMap::new();
        let mut arities = Vec::new();
        let result_ids = result_types.iter().map(|types| {
            types.as_ref().map(|types| *signatures.entry(types).or_insert_with(|| {
                arities.push(types.len());
                arities.len() - 1
            }))
        }).collect::<Vec<_>>();
        for (&root, &result) in self.roots.iter().zip(&result_ids) {
            if let Some(result) = result.filter(|_| root != 0) {
                *counts[root].entry(result).or_default() += 1;
            }
        }
        let mut cuts = HashSet::new();
        for id in (1..self.links.len()).rev() {
            let link = self.links[id];
            let paths = std::mem::take(&mut counts[id]);
            for (results, count) in paths {
                if count >= 2 && link.weight >= 16 && link.stack.needed == 0
                    && (link.stack.terminal || link.stack.delta == arities[results] as isize)
                {
                    cuts.insert((id, results));
                } else if link.next != 0 {
                    *counts[link.next].entry(results).or_default() += count;
                }
            }
        }
        let mut groups = BTreeMap::new();
        for (index, (&root, &result)) in self.roots.iter().zip(&result_ids).enumerate() {
            let Some(results) = result else { continue };
            let mut suffix = root;
            while suffix != 0 && !cuts.contains(&(suffix, results)) {
                suffix = self.links[suffix].next;
            }
            if suffix != 0 {
                groups.entry((suffix, results)).or_insert_with(Vec::new).push(index);
            }
        }
        groups
    }
}

pub(crate) fn outline<'a>(
    functions: &mut [Function<'a>], calls: &Signatures<'a>, names: &mut HashSet<String>,
    report: &mut Report,
) -> Vec<String> {
    let suffixes = Suffixes::new(functions, calls, report);
    let result_types = functions.iter().map(|function|
        function.signature().map(|signature| signature.results)).collect::<Vec<_>>();
    let groups = suffixes.groups(&result_types);
    let mut helpers = Vec::new();
    for ((id, _), indices) in groups {
        let suffix = suffixes.links[id];
        let first = &functions[indices[0]];
        let results = result_types[indices[0]].as_ref().expect("eligible suffix");
        let body = &first.body[first.body.len() - suffix.length..];
        let locals = first.locals();
        let mut parameters = BTreeMap::new();
        for instruction in body {
            instruction.walk(&mut |node| {
                if let Some(name) = node.local() {
                    if let Some(&ty) = locals.get(name) {
                        parameters.insert(name.to_owned(), ty);
                    }
                }
            });
        }
        if parameters.len() > 32 {
            continue;
        }
        // Lower bound on duplicate instruction bytes. Use five-byte indices
        // in the call sites and allow room for the helper signature and body.
        let explicit_return = usize::from(suffix.stack.terminal);
        let overhead = indices.len() * (6 + 6 * parameters.len() + explicit_return)
            + 32 + parameters.len() + results.len();
        if (indices.len() - 1) * suffix.minimum_bytes <= overhead {
            continue;
        }
        let name = ir::helper_name(names, "tail", report.continuation_helpers);
        let mut helper = format!("(func {name}");
        for (local, ty) in &parameters {
            write!(helper, " (param {local} {ty})").unwrap();
        }
        for ty in results {
            write!(helper, " (result {ty})").unwrap();
        }
        for instruction in body {
            helper.push(' ');
            instruction.render(&mut helper);
        }
        helper.push(')');
        helpers.push(helper);
        for &index in &indices {
            let function = &mut functions[index];
            function.body.truncate(function.body.len() - suffix.length);
            let arguments = parameters.keys().map(|local| {
                let mut arg = Node::new("local.get", vec![], vec![]);
                arg.args.push(Cow::Owned(local.clone()));
                arg
            }).collect();
            let mut call = Node::new("call", vec![], arguments);
            call.args.push(Cow::Owned(name.clone()));
            // An explicit return also discards any unused prefix operands.
            if suffix.stack.terminal {
                call = Node::new("return", vec![], vec![call]);
            }
            function.body.push(call);
            function.changed = true;
        }
        report.shared_tails += 1;
        report.continuation_helpers += 1;
        report.continuation_sites += indices.len();
        report.instructions_saved += ((indices.len() - 1) * suffix.weight)
            .saturating_sub(indices.len() * (1 + parameters.len() + explicit_return));
    }
    helpers
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn factors_stack_closed_tails_and_keeps_partial_operands() {
        let shared = "(local.set $a (call $tick (local.get $a)))".repeat(7);
        let source = format!("(module
            (import \"test\" \"tick\" (func $tick (param i32) (result i32)))
            (func (export \"run\") (param $test i32) (param $a i32) (result i32)
              (if (result i32) (local.get $test)
                (then (local.set $a (i32.add (local.get $a) (i32.const 5))) {shared} (local.get $a))
                (else (local.set $a (i32.sub (local.get $a) (i32.const 8))) {shared} (local.get $a))))
            (func (export \"stack\") (param $test i32) (param $a i32) (result i32)
              (if (result i32) (local.get $test)
                (then (i32.const 7) (local.set $a) {shared} (local.get $a))
                (else (i32.const 8) (local.set $a) {shared} (local.get $a)))))
        ");
        let (mut functions, _, end) = ir::functions(&source).unwrap();
        let mut calls = Signatures::new();
        ir::import_signature("(import \"test\" \"tick\" (func $tick (param i32) (result i32)))", &mut calls).unwrap();
        let report = factor(&mut functions, &calls);
        assert_eq!(report.shared_tails, 2);
        assert!(report.instructions_saved >= 42);
        let mut optimized = source[..functions[0].span.start].to_owned();
        for function in functions {
            function.render(&mut optimized);
        }
        optimized.push_str(&source[end..]);
        let stack_test = format!("(module
            (import \"test\" \"tick\" (func $tick (param i32) (result i32)))
            (func (param $a i32) (result i32)
              (i32.const 1) (if (result i32) (i32.eqz)
                (then {shared} (local.get $a))
                (else {shared} (local.get $a)))))");
        let (mut stack_functions, _, _) = ir::functions(&stack_test).unwrap();
        assert_eq!(factor(&mut stack_functions, &calls).shared_tails, 0);
        assert!(!stack_functions[0].changed);
        let original = wat::parse_str(source).unwrap();
        let rewritten = wat::parse_str(optimized).unwrap();
        assert!(rewritten.len() < original.len());
        if let Some(directory) = std::env::var_os("CHIBURU_CFG_TAIL_TEST_OBSERVATIONS") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("original.wasm"), original).unwrap();
            std::fs::write(directory.join("optimized.wasm"), rewritten).unwrap();
            std::fs::write(directory.join("passes.json"), serde_json::to_vec(&report).unwrap()).unwrap();
        }
    }

    #[test]
    fn factors_short_closed_suffix_when_its_bytes_pay_for_the_block() {
        let source = r#"(module
          (global $branch (mut i32) (i32.const 0))
          (func (export "run") (param $test i32) (param $value i32) (result i32)
            (if (result i32) (local.get $test)
              (then (global.set $branch (i32.const 1)) (i32.add (local.get $value) (i32.const 2)))
              (else (global.set $branch (i32.const 0)) (i32.add (local.get $value) (i32.const 2))))))"#;
        let (mut functions, _, end) = ir::functions(source).unwrap();
        assert_eq!(factor(&mut functions, &Signatures::new()).shared_tails, 1);
        let mut optimized = source[..functions[0].span.start].to_owned();
        functions[0].render(&mut optimized);
        optimized.push_str(&source[end..]);
        let old = wat::parse_str(source).unwrap();
        let new = wat::parse_str(optimized).unwrap();
        wasmparser::Validator::new().validate_all(&new).unwrap();
        assert!(new.len() < old.len());
    }

    #[test]
    fn shares_typed_continuation_tails_through_the_emitter() {
        let steps = (1..=20).map(|key| format!(
            "(global.set $last (call $tick (i32.xor (local.get $a) (i32.const {key}))))
             (local.set $a (global.get $last))"
        )).collect::<Vec<_>>().join(" ");
        let explicit = format!(
            "(if (local.get $a) (then {steps}) (else (global.set $last (i32.const 7))))
             (return (local.get $a) (i64.extend_i32_s (global.get $last)))"
        );
        let implicit = format!("{steps} (i64.add (local.get $wide) (i64.extend_i32_s (local.get $a)))");
        let needs_operand = "(i32.add (i32.const 1))".repeat(40);
        let source = format!(r#"(module
            (import "test" "tick" (func $tick (param i32) (result i32)))
            (global $last (mut i32) (i32.const 0))
            (func (export "explicit-left") (param $a i32) (result i32 i64)
              (i32.const 100) (local.set $a (i32.add (local.get $a) (i32.const 5))) {explicit})
            (func (export "explicit-right") (param $a i32) (result i32 i64)
              (i64.const 200) (local.set $a (i32.sub (local.get $a) (i32.const 8))) {explicit})
            (func (export "implicit-left") (param $a i32) (result i64) (local $wide i64)
              (local.set $wide (i64.const 11)) {implicit})
            (func (export "implicit-right") (param $a i32) (result i64) (local $wide i64)
              (local.set $wide (i64.const -21)) {implicit})
            (func (export "stack-left") (result i32) (i32.const 17) {needs_operand})
            (func (export "stack-right") (result i32) (i32.const 41) {needs_operand}))
        "#);
        let (optimized, report) = crate::emission_opt::optimize(&source, true).unwrap();
        let optimized = optimized.unwrap();
        let cfg = serde_json::to_value(report).unwrap();
        assert_eq!(cfg["cfg_tails"]["continuation_helpers"], 2, "{cfg}");
        assert_eq!(cfg["cfg_tails"]["continuation_sites"], 4);
        assert_eq!(optimized.matches("(return (call $shared_tail_").count(), 2);
        assert!(optimized.contains("(param $wide i64) (result i64)"));
        let original = wat::parse_str(source).unwrap();
        let rewritten = wat::parse_str(optimized).unwrap();
        assert!(rewritten.len() < original.len());
        if let Some(directory) = std::env::var_os("CHIBURU_CFG_CONTINUATION_TEST_OBSERVATIONS") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("original.wasm"), original).unwrap();
            std::fs::write(directory.join("optimized.wasm"), rewritten).unwrap();
            std::fs::write(directory.join("passes.json"), serde_json::to_vec(&cfg["cfg_tails"]).unwrap()).unwrap();
        }
    }
}
