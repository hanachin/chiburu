//! Drop memoization when the request body can reach a function at most once.
use crate::emission_ir::{Function, Node};
use std::collections::{HashMap, HashSet};

#[derive(Clone, Copy, Default)]
struct Uses {
    count: usize,
    in_loop: bool,
}

fn calls<'a>(node: &Node<'a>, loop_body: bool, out: &mut HashMap<&'a str, Uses>) -> Option<()> {
    if node.op == "ref.func" {
        return None;
    }
    if matches!(node.op, "call" | "return_call") {
        // An unstructured or numeric operand can hide the callee.
        let [std::borrow::Cow::Borrowed(name)] = node.args.as_slice() else { return None };
        if !name.starts_with('$') {
            return None;
        }
        let entry = out.entry(name).or_default();
        entry.count += 1;
        entry.in_loop |= loop_body;
    }
    for child in &node.children {
        calls(child, loop_body || node.op == "loop", out)?;
    }
    Some(())
}

fn argument(node: &Node<'_>, op: &str, operand: &str, children: usize) -> bool {
    node.op == op && node.args.len() == 1 && node.args[0] == operand && node.children.len() == children
}

pub(crate) fn payload<'a, 'b>(function: &'b Function<'a>, name: &str) -> Option<&'b Node<'a>> {
    let id = name.strip_prefix("$e")?;
    if id.is_empty() || !id.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let done = format!("$d{id}");
    let value = format!("$v{id}");
    let [guard, read] = function.body.as_slice() else { return None };
    let [condition, then] = guard.children.as_slice() else { return None };
    let [flag] = condition.children.as_slice() else { return None };
    let [compute, tail @ ..] = then.children.as_slice() else { return None };
    let initialized = match tail {
        [] => argument(flag, "global.get", &value, 0),
        [mark] => argument(flag, "global.get", &done, 0)
            && argument(mark, "global.set", &done, 1)
            && argument(&mark.children[0], "i32.const", "1", 0),
        _ => false,
    };
    if guard.op == "if" && guard.args.is_empty()
        && condition.op == "i32.eqz" && condition.args.is_empty() && then.op == "then" && then.args.is_empty()
        && initialized && argument(read, "global.get", &value, 0)
        && argument(compute, "global.set", &value, 1)
    {
        Some(&compute.children[0])
    } else {
        None
    }
}

pub(crate) fn optimize(functions: &mut [Function<'_>]) -> Option<usize> {
    let mut incoming = HashMap::<_, usize>::new();
    let mut outgoing = Vec::with_capacity(functions.len());
    let mut entry = None;
    let mut names = HashMap::new();
    let mut exported = HashSet::new();
    for (index, function) in functions.iter().enumerate() {
        for node in function.header.iter().filter(|node| node.op == "export") {
            if node.args.first().is_some_and(|name| name == "\"wit_call\"") && entry.replace(index).is_some() {
                return None;
            }
            exported.extend(function.name);
        }
        if let Some(name) = function.name {
            if names.insert(name, index).is_some() {
                return None;
            }
        }
        let mut uses = HashMap::new();
        for node in &function.body {
            calls(node, false, &mut uses)?;
        }
        for (&name, use_) in &uses {
            *incoming.entry(name).or_default() += use_.count;
        }
        outgoing.push(uses);
    }
    let mut pending = vec![entry?];
    let mut once = HashSet::new();
    let mut optimized = 0;
    while let Some(index) = pending.pop() {
        if !once.insert(index) {
            continue;
        }
        let function = &mut functions[index];
        if let Some(value) = function.name.and_then(|name| payload(function, name)).cloned() {
            function.body = vec![value];
            function.changed = true;
            optimized += 1;
        }
        for (name, use_) in &outgoing[index] {
            if !use_.in_loop && incoming[name] == 1 && !exported.contains(name) {
                pending.extend(names.get(name).copied());
            }
        }
    }
    Some(optimized)
}

#[cfg(test)]
mod tests {
    use super::optimize;
    use crate::emission_ir;

    #[test]
    fn only_a_unique_call_outside_loops_loses_its_cache() {
        let input = r#"(module
          (func (export "wit_call") (drop (call $e1))
            (block $done (loop $again (drop (call $e2)) (br $done)))
            (drop (call $e3)) (drop (call $e3)) (call $public))
          (func $public (export "example") (drop (call $e4)))
          (func $e1 (result i32)
            (if (i32.eqz (global.get $v1))
              (then (global.set $v1 (i32.const 11))))
            (global.get $v1))
          (func $e2 (result i32)
            (if (i32.eqz (global.get $d2))
              (then (global.set $v2 (i32.const 12)) (global.set $d2 (i32.const 1))))
            (global.get $v2))
          (func $e3 (result i32)
            (if (i32.eqz (global.get $d3))
              (then (global.set $v3 (i32.const 13)) (global.set $d3 (i32.const 1))))
            (global.get $v3))
          (func $e4 (result i32)
            (if (i32.eqz (global.get $d4))
              (then (global.set $v4 (i32.const 14)) (global.set $d4 (i32.const 1))))
            (global.get $v4)))"#;
        let (mut functions, _, _) = emission_ir::functions(input).unwrap();
        assert_eq!(optimize(&mut functions), Some(1));
        assert_eq!(functions[2].body[0].op, "i32.const");
        for function in &functions[3..] {
            assert_eq!(function.body[0].op, "if");
        }
        let (mut functions, _, _) = emission_ir::functions("(module (func (export \"wit_call\") (call 0)))").unwrap();
        assert_eq!(optimize(&mut functions), None);
    }
}
