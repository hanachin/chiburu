//! Keep a generated producer's result scalar when every use projects that value.
use crate::emission_ir::{Function, Node, Signatures};
use std::{borrow::Cow, collections::{HashMap, HashSet}};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind { Integer, Boolean }

impl Kind {
    fn of(node: &Node<'_>) -> Option<Self> {
        if node.op != "call" || node.children.len() != 1 { return None; }
        match node.args.as_slice() {
            [name] if name == "$integer" => Some(Self::Integer),
            [name] if name == "$bool" => Some(Self::Boolean),
            _ => None,
        }
    }

    fn reader(self, node: &Node<'_>) -> bool {
        node.children.len() == 1 && match self {
            Self::Integer => node.op == "i64.load" && node.args == ["offset=8"],
            Self::Boolean => node.op == "call" && node.args == ["$truth"],
        }
    }

    fn scalar<'a>(self, boxed: &mut Node<'a>) -> Node<'a> {
        let argument = boxed.children.pop().expect("verified scalar constructor");
        match self {
            Self::Integer => argument,
            Self::Boolean => Node::new("i32.ne", vec![], vec![argument, Node::new("i32.const", vec!["0"], vec![])]),
        }
    }
}

struct Producer {
    kind: Kind,
    cached: bool,
    uses: usize,
    projected: bool,
}

fn inspect(
    node: &Node<'_>, parent: Option<&Node<'_>>, owner: Option<&str>,
    producers: &mut HashMap<&str, Producer>, caches: &HashMap<String, &str>,
) -> bool {
    if matches!(node.op, "call" | "return_call" | "ref.func")
        && !matches!(node.args.as_slice(), [target] if target.starts_with('$'))
    {
        return false;
    }
    for arg in &node.args {
        if let Some(candidate) = producers.get_mut(arg.as_ref()) {
            candidate.uses += 1;
            candidate.projected &= node.op == "call" && parent.is_some_and(|use_| candidate.kind.reader(use_));
        }
        if let Some(&producer) = caches.get(arg.as_ref()).filter(|&&producer| owner != Some(producer)) {
            producers.get_mut(producer).unwrap().projected = false;
        }
    }
    node.children.iter().all(|child| inspect(child, Some(node), owner, producers, caches))
}

fn rewrite<'a>(node: &mut Node<'a>, producers: &HashMap<&str, Producer>) -> usize {
    let mut changed = node.children.iter_mut().map(|child| rewrite(child, producers)).sum();
    if let [child] = node.children.as_slice() {
        let candidate = if child.op == "call" && child.args.len() == 1 {
            producers.get(child.args[0].as_ref()).map(|producer| producer.kind)
        } else {
            Kind::of(child)
        };
        if let Some(kind) = candidate.filter(|&kind| kind.reader(node)) {
            let mut child = node.children.pop().unwrap();
            *node = if Kind::of(&child).is_some() { kind.scalar(&mut child) } else { child };
            changed += 1;
        }
    }
    changed
}

pub(crate) fn optimize<'a>(
    functions: &mut [Function<'a>], protected: &HashSet<&str>, signatures: &mut Signatures<'a>,
) -> usize {
    if !crate::scalar_objects::runtime_functions_are_certified(functions, ["$alloc", "$integer", "$bool", "$truth"]) {
        return 0;
    }
    let mut producers = HashMap::new();
    let mut caches = HashMap::new();
    for function in functions.iter() {
        let Some(name) = function.name else { continue };
        let Some(id) = name.strip_prefix("$e").filter(|id| !id.is_empty() && id.bytes().all(|byte| byte.is_ascii_digit())) else { continue };
        if protected.contains(name) || function.header.iter().any(|node| matches!(node.op, "export" | "import"))
            || function.signature().is_none_or(|signature| signature.results != ["i32"])
        {
            continue;
        }
        let (kind, cached) = if let [body] = function.body.as_slice() {
            let Some(kind) = Kind::of(body) else { continue };
            (kind, false)
        } else if crate::wasm_expr_cache::payload(function, name).and_then(Kind::of) == Some(Kind::Boolean)
            && function.body[0].children[1].children.len() == 2
        {
            // Unboxed false is zero, so a Boolean cache needs a separate flag.
            let cache = format!("$v{id}");
            let done = format!("$d{id}");
            caches.insert(cache, name);
            caches.insert(done, name);
            (Kind::Boolean, true)
        } else {
            continue;
        };
        producers.insert(name, Producer { kind, cached, uses: 0, projected: true });
    }
    for function in functions.iter() {
        if !function.body.iter().all(|node| inspect(node, None, function.name, &mut producers, &caches)) {
            return 0;
        }
    }
    producers.retain(|_, producer| producer.uses != 0 && producer.projected);
    let mut total = 0;
    for function in functions {
        let rewritten = function.body.iter_mut().map(|node| rewrite(node, &producers)).sum::<usize>();
        total += rewritten;
        function.changed |= rewritten != 0;
        let Some(name) = function.name else { continue };
        let Some(producer) = producers.get(name) else { continue };
        if producer.cached {
            let boxed = &mut function.body[0].children[1].children[0].children[0];
            *boxed = producer.kind.scalar(boxed);
        } else {
            function.body[0] = producer.kind.scalar(&mut function.body[0]);
        }
        if producer.kind == Kind::Integer {
            let result = function.header.iter_mut().find(|node| node.op == "result").unwrap();
            result.args[0] = Cow::Borrowed("i64");
            signatures.insert(name.to_owned(), function.signature().unwrap());
        }
        function.changed = true;
    }
    total
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::emission_ir;

    #[test]
    fn projects_only_results_consumed_as_scalars() {
        let source = format!(r#"(module {}
            (func $e1 (result i32) (call $integer (i64.const 17)))
            (func $e2 (result i32) (call $integer (i64.const 23)))
            (func $e3 (result i32) (call $bool (i32.const -4)))
            (func $e4 (result i32)
                (if (i32.eqz (global.get $d4))
                    (then (global.set $v4 (call $bool (i32.const -8)))
                          (global.set $d4 (i32.const 1))))
                (global.get $v4))
            (func $entry (result i64 i64 i32 i32 i32)
                (i64.load offset=8 (call $e1))
                (i64.load offset=8 (call $e2))
                (call $e2)
                (call $truth (call $e3))
                (call $truth (call $e4))))"#, include_str!("scalar_runtime.wat"));
        let (mut functions, _, _) = emission_ir::functions(&source).unwrap();
        let mut signatures = Signatures::new();
        let projected = optimize(&mut functions, &HashSet::new(), &mut signatures);
        assert_eq!(projected, 3);
        assert_eq!(signatures["$e1"].results, ["i64"]);
        assert!(!signatures.contains_key("$e2"));
        let entry = functions.iter().find(|function| function.name == Some("$entry")).unwrap();
        assert_eq!(entry.body[0].args, ["$e1"]);
        assert_eq!(entry.body[1].op, "i64.load");
        assert_eq!(entry.body[3].args, ["$e3"]);
        assert_eq!(entry.body[4].args, ["$e4"]);
        let cached = functions.iter().find(|function| function.name == Some("$e4")).unwrap();
        assert_eq!(crate::wasm_expr_cache::payload(cached, "$e4").unwrap().op, "i32.ne");
    }
}
