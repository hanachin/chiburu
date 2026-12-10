//! Source-only WAT simplification, closed-expression outlining, and sharing.
use crate::emission_ir::{self as ir, Function, Node, Signature, Signatures};
use indexmap::IndexMap;
use serde::Serialize;
use std::{borrow::Cow, collections::{HashMap, HashSet}, fmt::Write};
use wast::lexer::{Lexer, TokenKind};

#[derive(Default, Serialize)]
pub(crate) struct Report {
    #[serde(skip_serializing_if = "Option::is_none")]
    large_module_text_bytes: Option<usize>,
    constant_operations: usize,
    constant_branches: usize,
    empty_blocks: usize,
    unreachable_statements: usize,
    outlined_expression_functions: usize,
    outlined_expression_sites: usize,
    merged_functions: usize,
    shared_native_tails: usize,
    single_execution_expressions: usize,
    scalar_result_reads: usize,
    #[serde(skip_serializing_if = "IndexMap::is_empty")]
    function_aliases: IndexMap<String, String>,
    sequence: crate::sequence_outline::Report,
    cfg_tails: crate::cfg_tails::Report,
    pub(crate) scalar_objects: crate::scalar_objects::Report,
}

impl Report {
    fn large_module(bytes: usize) -> Self {
        Self { large_module_text_bytes: Some(bytes), ..Self::default() }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum LargeMode {
    Local,
    Tails,
    Shared,
    ModuleSharing,
}

impl LargeMode {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Tails => "tails",
            Self::Shared => "shared",
            Self::ModuleSharing => "module_sharing",
        }
    }
}

pub(crate) fn optimize_large_module(text: &str, mode: LargeMode) -> Result<(Option<String>, Report), String> {
    use crate::scalar_objects;
    // Bound the simultaneously decoded bodies, candidate tables and edits.
    const BATCH_TEXT_BYTES: usize = 1024 * 1024;
    let mut report = Report::large_module(text.len());
    let spans = ir::module_spans(text)?;
    let layout = spans.functions.iter().filter(|(name, _)| name.is_some_and(scalar_objects::layout_function))
        .map(|(_, span)| ir::read_function(text, span.start)).collect::<Result<Vec<_>, _>>()?;
    let proven_layout = scalar_objects::layout_is_certified(&layout);
    let mut calls = Signatures::new();
    let mut names = HashSet::new();
    let mut imports = 0;
    if mode != LargeMode::Local {
        for span in &spans.shell {
            let fragment = &text[span.clone()];
            if fragment.starts_with("(import") {
                ir::import_signature(fragment, &mut calls)?;
            }
        }
        imports = calls.len();
        names.extend(calls.keys().cloned());
        for (name, span) in &spans.functions {
            if let Some(name) = name {
                names.insert((*name).to_owned());
                if let Some(signature) = ir::read_signature(text, span.start, true)? {
                    calls.insert((*name).to_owned(), signature);
                }
            }
        }
    }

    // Referenced function names and numeric indices stay valid. Append
    // shared helpers after the last original definition.
    let mut output = None;
    let mut start = 0;
    let mut helpers = Vec::new();
    let mut sequence_changes = crate::sequence_outline::Changes::default();
    let mut projections = None;
    if mode == LargeMode::ModuleSharing {
        let mut scan = crate::sequence_outline::Scan::new(32 * 1024 * 1024);
        for (index, (_, span)) in spans.functions.iter().enumerate() {
            if span.len() < 72 || span.len() > BATCH_TEXT_BYTES { continue; }
            if let Ok(function) = ir::read_function(text, span.start) {
                scan.visit(index, &function, &calls);
            }
        }
        (helpers, report.sequence, sequence_changes) =
            scan.select(&mut names, imports + spans.functions.len(), 0);
        if proven_layout {
            projections = Some(scalar_objects::ModuleProjections::prepare(text, &spans, 64 * 1024));
        }
    }
    let mut pending = spans.functions.iter().enumerate().peekable();
    while pending.peek().is_some() {
        let mut functions = Vec::new();
        let mut bytes = 0;
        while let Some((index, (_, span))) = pending.peek().copied() {
            if bytes + span.len() > BATCH_TEXT_BYTES && !functions.is_empty() { break; }
            pending.next();
            let constructor = span.len() <= 64 * 1024 && proven_layout
                && scalar_objects::has_constructor(&text[span.clone()]);
            if span.len() > BATCH_TEXT_BYTES || (mode == LargeMode::Local && !constructor) { continue; }
            bytes += span.len();
            let Ok(mut function) = ir::read_function(text, span.start) else { continue };
            sequence_changes.apply(index, &mut function);
            if constructor || projections.as_ref().is_some_and(|plan| plan.includes(span.start)) {
                if let Some(projections) = &mut projections {
                    projections.apply(&mut function, &mut report.scalar_objects, &mut names);
                } else {
                    scalar_objects::optimize_local(&mut function, &mut report.scalar_objects);
                }
            }
            if mode != LargeMode::Local && !function.opaque_body() {
                function.changed |= simplify_body(&mut function.body, 0, &mut report);
            }
            functions.push(function);
        }
        if mode != LargeMode::Local {
            crate::cfg_tails::factor_into(&mut functions, &calls, &mut report.cfg_tails);
            if mode == LargeMode::Shared {
                helpers.extend(outline_expressions(&mut functions, &mut calls, &mut names, &mut report));
                let (sequences, stats) = crate::sequence_outline::outline(
                    &mut functions, &calls, &mut names, imports + spans.functions.len() + helpers.len(), report.sequence.helpers,
                );
                report.sequence.extend(stats);
                helpers.extend(sequences);
            }
            helpers.extend(crate::cfg_tails::outline(&mut functions, &calls, &mut names, &mut report.cfg_tails));
        }
        for function in functions.iter().filter(|function| function.changed) {
            let output = output.get_or_insert_with(|| String::with_capacity(text.len()));
            output.push_str(&text[start..function.span.start]);
            function.render(output);
            start = function.span.end;
        }
    }
    if let Some(projections) = projections {
        projections.finish(&mut report.scalar_objects, &mut helpers);
    }
    let Some(mut output) = output else {
        return Ok((None, report));
    };
    output.push_str(&text[start..spans.end]);
    for helper in helpers {
        output.push_str(&helper);
        output.push('\n');
    }
    output.push_str(&text[spans.end..]);
    Ok((Some(output), report))
}

fn integer(value: &str) -> Option<u64> {
    let value = value.replace('_', "");
    let (negative, digits) = if let Some(digits) = value.strip_prefix('-') {
        (true, digits)
    } else {
        (false, value.strip_prefix('+').unwrap_or(&value))
    };
    let magnitude = if let Some(hex) = digits.strip_prefix("0x") {
        u64::from_str_radix(hex, 16).ok()?
    } else {
        digits.parse::<u64>().ok()?
    };
    Some(if negative { magnitude.wrapping_neg() } else { magnitude })
}

fn literal(node: &Node<'_>, ty: &str) -> Option<u64> {
    let [value] = node.args.as_slice() else { return None };
    (node.children.is_empty() && node.op.split_once('.') == Some((ty, "const")))
        .then(|| integer(value)).flatten()
}

fn fold<'a>(node: &Node<'a>) -> Option<Node<'a>> {
    let (ty, op) = node.op.split_once('.')?;
    if !ir::integer(ty) || !node.args.is_empty() {
        return None;
    }
    let narrow = ty == "i32";
    let mask = if narrow { u32::MAX as u64 } else { u64::MAX };
    let signed = |value| if narrow { value as i32 as i64 } else { value as i64 };
    let left = literal(node.children.first()?, ty)? & mask;
    let right = match node.children.as_slice() {
        [_] if op == "eqz" => 0,
        [_, right] if op != "eqz" => literal(right, ty)? & mask,
        _ => return None,
    };
    let shift = (right & if narrow { 31 } else { 63 }) as u32;
    let (value, comparison) = match op {
        "eq" => (u64::from(left == right), true),
        "ne" => (u64::from(left != right), true),
        "eqz" => (u64::from(left == 0), true),
        "lt_u" => (u64::from(left < right), true),
        "le_u" => (u64::from(left <= right), true),
        "gt_u" => (u64::from(left > right), true),
        "ge_u" => (u64::from(left >= right), true),
        "lt_s" => (u64::from(signed(left) < signed(right)), true),
        "le_s" => (u64::from(signed(left) <= signed(right)), true),
        "gt_s" => (u64::from(signed(left) > signed(right)), true),
        "ge_s" => (u64::from(signed(left) >= signed(right)), true),
        "and" => (left & right, false),
        "or" => (left | right, false),
        "xor" => (left ^ right, false),
        "add" => (left.wrapping_add(right), false),
        "sub" => (left.wrapping_sub(right), false),
        "mul" => (left.wrapping_mul(right), false),
        "shl" => (left << shift, false),
        "shr_u" => (left >> shift, false),
        "shr_s" => ((signed(left) >> shift) as u64, false),
        _ => return None,
    };
    let mut result = Node::new(if narrow || comparison { "i32.const" } else { "i64.const" }, vec![], vec![]);
    result.args.push(Cow::Owned((value & mask).to_string()));
    Some(result)
}

fn simplify_node(node: &mut Node<'_>, report: &mut Report) -> bool {
    let changed = if node.block_body() {
        let start = node.children.iter().take_while(|child| child.declaration()).count();
        simplify_body(&mut node.children, start, report)
    } else {
        node.children.iter_mut().fold(false, |changed, child| simplify_node(child, report) | changed)
    };
    if let Some(folded) = fold(node) {
        *node = folded;
        report.constant_operations += 1;
        return true;
    }
    if node.op == "if" && node.args.len() <= 1 && node.args.iter().all(|arg| arg.starts_with('$')) {
        let header = node.children.iter().take_while(|child| child.op == "result").count();
        let arm = match &node.children[header..] {
            [cond, yes] if yes.op == "then" && yes.args.is_empty() && header == 0 =>
                literal(cond, "i32").map(|value| (value as u32 != 0).then_some(header + 1)),
            [cond, yes, no] if yes.op == "then" && no.op == "else"
                && yes.args.is_empty() && no.args.is_empty() =>
                literal(cond, "i32").map(|value| Some(header + if value as u32 != 0 { 1 } else { 2 })),
            _ => None,
        };
        if let Some(arm) = arm {
            // Keep the label and result signature. An inner br may target it.
            let selected = arm.map(|index| std::mem::take(&mut node.children[index].children));
            node.children.truncate(header);
            node.children.extend(selected.into_iter().flatten());
            node.op = "block";
            report.constant_branches += 1;
            return true;
        }
    }
    changed
}

fn simplify_body(body: &mut Vec<Node<'_>>, start: usize, report: &mut Report) -> bool {
    let mut changed = false;
    let mut end = body.len();
    for (index, node) in body.iter_mut().enumerate().skip(start) {
        changed |= simplify_node(node, report);
        if matches!(node.op, "return" | "return_call" | "br" | "unreachable") {
            end = index + 1;
            break;
        }
    }
    if end < body.len() {
        report.unreachable_statements += body.len() - end;
        body.truncate(end);
        changed = true;
    }
    let before = body.len();
    body.retain(|node| !(node.op == "block" && node.children.is_empty()
        && node.args.iter().all(|arg| arg.starts_with('$'))));
    report.empty_blocks += before - body.len();
    changed || before != body.len()
}

fn closed<'a>(
    node: &Node<'a>, locals: &HashMap<&'a str, &'a str>, calls: &Signatures<'a>,
    children: &[Option<(Vec<&'a str>, usize)>],
) -> Option<(Vec<&'a str>, usize)> {
    if matches!(node.op, "local.set" | "local.tee") {
        return None;
    }
    if matches!(node.op, "then" | "else") && !node.args.is_empty() {
        return None;
    }
    if node.op == "result" && node.children.is_empty() {
        let results = node.args.iter().map(|arg| match arg {
            Cow::Borrowed(ty) if ir::integer(ty) => Some(*ty),
            _ => None,
        }).collect::<Option<_>>()?;
        return Some((results, 0));
    }
    let mut results = children.iter().map(|child| child.as_ref().map(|(ty, _)| ty.as_slice()))
        .collect::<Option<Vec<_>>>()?;
    let output = if matches!(node.op, "block" | "if" | "then" | "else") {
        let mut output = Vec::new();
        let header = node.children.iter().take_while(|child| child.op == "result").count();
        for ty in results.drain(..header) {
            output.extend_from_slice(ty);
        }
        match node.op {
            "if" if node.args.len() <= 1 && node.args.iter().all(|arg| arg.starts_with('$')) => {
                match (&node.children[header..], results.as_slice()) {
                    ([_, yes, no], [condition, left, right]) if yes.op == "then" && no.op == "else"
                        && *condition == ["i32"] && *left == output && *right == output => (),
                    ([_, yes], [condition, left]) if yes.op == "then"
                        && *condition == ["i32"] && left.is_empty() && output.is_empty() => (),
                    _ => return None,
                }
            }
            "then" | "else" | "block" if node.args.len() <= 1
                && node.args.iter().all(|arg| arg.starts_with('$')) => {
                let (last, prefix) = results.split_last().map_or((&[][..], &[][..]), |(last, prefix)| (*last, prefix));
                if prefix.iter().any(|ty| !ty.is_empty()) {
                    return None;
                }
                if node.op == "block" {
                    if last != output {
                        return None;
                    }
                } else if header == 0 {
                    output.extend_from_slice(last);
                } else {
                    return None;
                }
            }
            _ => return None,
        }
        output
    } else {
        let sig = ir::instruction(node, locals, calls)?;
        if results.len() != sig.params.len()
            || results.iter().zip(&sig.params).any(|(actual, ty)| *actual != [*ty]) {
            return None;
        }
        sig.results
    };
    let size = 1 + children.iter().flatten().map(|(_, size)| size).sum::<usize>();
    Some((output, size))
}

struct Expression<'a> {
    code: String,
    signature: Signature<'a>,
    count: usize,
}

fn inspect<'a>(
    node: &Node<'a>, locals: &HashMap<&'a str, &'a str>, calls: &Signatures<'a>,
    candidates: &mut IndexMap<(Vec<&'a str>, Vec<&'a str>, String), Expression<'a>>,
    sites: &mut HashMap<usize, (usize, Vec<String>)>,
) -> Option<(Vec<&'a str>, usize)> {
    let children = node.children.iter().map(|child| inspect(child, locals, calls, candidates, sites))
        .collect::<Vec<_>>();
    let (results, size) = closed(node, locals, calls, &children)?;
    if !(12..=160).contains(&size) || matches!(node.op, "then" | "else" | "result") {
        return Some((results, size));
    }
    let mut names = IndexMap::new();
    node.walk(&mut |child| {
        if let Some(name) = child.local() {
            if !names.contains_key(name) {
                names.insert(name.to_owned(), format!("$input_{}", names.len()));
            }
        }
    });
    if names.len() <= 8 && size > 3 * names.len() + 8 {
        let params = names.keys().map(|name| locals[name.as_str()]).collect::<Vec<_>>();
        let mut code = String::new();
        // Branch-free blocks have no observable label names.
        node.render_locals(&mut code, &|name| names.get(name).map_or(name, String::as_str));
        let entry = candidates.entry((params.clone(), results.clone(), code.clone()));
        let key = entry.index();
        let value = entry.or_insert(Expression { code, signature: Signature { params, results: results.clone() }, count: 0 });
        value.count += 1;
        sites.insert(node as *const _ as usize, (key, names.into_keys().collect()));
    }
    Some((results, size))
}

fn selected(node: &Node<'_>, sites: &HashMap<usize, (usize, Vec<String>)>, eligible: &[bool], counts: &mut [usize]) {
    if let Some(&(id, _)) = sites.get(&(node as *const _ as usize)) {
        if eligible[id] {
            counts[id] += 1;
            return;
        }
    }
    for child in &node.children {
        selected(child, sites, eligible, counts);
    }
}

fn outline_expressions<'a>(
    functions: &mut [Function<'a>], calls: &mut Signatures<'a>, names: &mut HashSet<String>,
    report: &mut Report,
) -> Vec<String> {
    let mut candidates = IndexMap::new();
    let mut sites = HashMap::new();
    for function in functions.iter().filter(|function| !function.opaque_body()) {
        let locals = function.locals();
        for node in &function.body {
            inspect(node, &locals, calls, &mut candidates, &mut sites);
        }
    }
    let mut eligible: Vec<_> = candidates.values().map(|candidate| candidate.count >= 3).collect();
    loop {
        let mut counts = vec![0; eligible.len()];
        for function in functions.iter() {
            for node in &function.body {
                selected(node, &sites, &eligible, &mut counts);
            }
        }
        let mut stable = true;
        for (active, count) in eligible.iter_mut().zip(counts) {
            if *active && count < 3 {
                *active = false;
                stable = false;
            }
        }
        if stable {
            break;
        }
    }
    let mut helpers = Vec::new();
    let mut installed = vec![None; eligible.len()];
    let first_helper = report.outlined_expression_functions;
    fn replace<'a>(
        node: &mut Node<'a>, sites: &mut HashMap<usize, (usize, Vec<String>)>,
        eligible: &[bool], install: &mut impl FnMut(usize) -> String, count: &mut usize,
    ) -> bool {
        if let Some((id, inputs)) = sites.remove(&(node as *const _ as usize)) {
            if eligible[id] {
                let mut call = Node::new("call", vec![], vec![]);
                call.args.push(Cow::Owned(install(id)));
                call.children.extend(inputs.into_iter().map(|input| {
                    let mut get = Node::new("local.get", vec![], vec![]);
                    get.args.push(Cow::Owned(input));
                    get
                }));
                *node = call;
                *count += 1;
                return true;
            }
        }
        node.children.iter_mut().fold(false, |changed, child| replace(child, sites, eligible, install, count) | changed)
    }
    for function in functions {
        for node in &mut function.body {
            function.changed |= replace(node, &mut sites, &eligible, &mut |id| {
                installed[id].get_or_insert_with(|| {
                    let name = ir::helper_name(names, "expression", first_helper + helpers.len());
                    let candidate = &candidates[id];
                    let mut helper = format!("(func {name}");
                    for (index, ty) in candidate.signature.params.iter().enumerate() {
                        write!(helper, " (param $input_{index} {ty})").unwrap();
                    }
                    for ty in &candidate.signature.results {
                        write!(helper, " (result {ty})").unwrap();
                    }
                    write!(helper, " {})", candidate.code).unwrap();
                    helpers.push(helper);
                    calls.insert(name.clone(), candidate.signature.clone());
                    name
                }).clone()
            }, &mut report.outlined_expression_sites);
        }
    }
    report.outlined_expression_functions += helpers.len();
    helpers
}

fn positional_function_reference(node: &Node<'_>) -> bool {
    matches!(node.op, "call_indirect" | "return_call_indirect" | "call_ref" |
        "return_call_ref" | "ref.func" | "table" | "elem")
        || matches!(node.op, "call" | "return_call") && !node.args.first().is_some_and(|arg| arg.starts_with('$'))
}

fn canonical_function(function: &Function<'_>, globals: &HashMap<&str, String>) -> Option<String> {
    let signature = function.signature()?;
    let ir::LocalBindings { names, locals } = function.canonical_locals()?;
    let mut key = format!("{:?}:{:?}:{locals:?}", signature.params, signature.results);
    for node in &function.body {
        key.push(' ');
        node.render_bindings(
            &mut key, &|name| names.get(name).map_or(name, String::as_str),
            &|name| globals.get(name).map_or(name, String::as_str),
        );
    }
    Some(key)
}

// Restrict slot aliases to generated continuations that always return
// from the same activation. Their scratch slots are assigned and consumed
// in one straight-line body and have no other readers or writers.
fn continuation_slots<'a>(
    functions: &[Function<'a>], shell: &[std::ops::Range<usize>], text: &'a str,
) -> HashMap<&'a str, HashMap<&'a str, String>> {
    let mut globals = HashMap::new();
    for fragment in shell.iter().map(|span| text[span.clone()].trim()) {
        if let Some(rest) = fragment.strip_prefix("(global $hr") {
            if let Some(end) = rest.find(char::is_whitespace) {
                if !rest[..end].is_empty() && rest[..end].bytes().all(|byte| byte.is_ascii_digit())
                    && rest[end..].trim() == "(mut i32)(i32.const 0))"
                {
                    let name = &fragment[8..11 + end];
                    globals.insert(name, None);
                    continue;
                }
            }
        }
    }
    let mut definitions = HashMap::new();
    for (index, function) in functions.iter().enumerate() {
        if let Some(name) = function.name { definitions.insert(name, index); }
    }
    let mut callers = vec![Vec::new(); functions.len()];
    let mut positional_global = false;
    let mut remaining = vec![0usize; functions.len()];
    for (index, function) in functions.iter().enumerate() {
        let mut private_calls = !function.opaque_body();
        for node in &function.body {
            node.walk(&mut |node| {
                if matches!(node.op, "global.get" | "global.set") {
                    positional_global |= node.args.first().is_none_or(|arg| !arg.starts_with('$'));
                    if let Some(global) = node.args.first().and_then(|arg| globals.get_mut(arg.as_ref())) {
                        if global.is_some_and(|owner| owner != index) {
                            *global = Some(usize::MAX);
                        } else {
                            *global = Some(index);
                        }
                    }
                }
                if matches!(node.op, "call" | "return_call") {
                    if let Some(target) = node.args.first().and_then(|arg| definitions.get(arg.as_ref())) {
                        callers[*target].push(index);
                        remaining[index] += 1;
                    } else {
                        private_calls = false;
                    }
                }
                if matches!(node.op, "call_indirect" | "return_call_indirect" | "call_ref" | "return_call_ref"
                    | "ref.func" | "try" | "try_table" | "throw" | "throw_ref" | "delegate" | "rethrow")
                {
                    private_calls = false;
                }
            });
        }
        if !private_calls { remaining[index] += 1; }
    }
    if positional_global {
        return HashMap::new();
    }
    let mut closed = vec![false; functions.len()];
    let mut ready = remaining.iter().enumerate().filter_map(|(i, &count)| (count == 0).then_some(i))
        .collect::<Vec<_>>();
    while let Some(index) = ready.pop() {
        closed[index] = true;
        for &caller in &callers[index] {
            remaining[caller] -= 1;
            if remaining[caller] == 0 { ready.push(caller); }
        }
    }
    let mut result = HashMap::new();
    for (index, function) in functions.iter().enumerate() {
        let Some(name) = function.name else { continue };
        if !closed[index] || !name.starts_with("$native") || !name.contains("_n") {
            continue;
        }
        let [body, status, value] = function.body.as_slice() else { continue };
        if body.op != "block" || body.args.first().is_none_or(|name| name != "$native_done")
            || status.local() != Some("$native_s") || value.local() != Some("$native_v")
        {
            continue;
        }
        let mut slots = HashMap::<&str, String>::new();
        let mut linear = true;
        for step in &body.children {
            // Apply the assignment only after evaluating its operands.
            let mut check = |node: &Node<'_>| {
                if matches!(node.op, "if" | "block" | "loop" | "br_if" | "br_table" | "return" | "return_call") {
                    linear = false;
                }
                if matches!(node.op, "global.get" | "global.set") {
                    if let Some(&argument) = node.args.first().and_then(|arg| globals.get_key_value(arg.as_ref())).map(|(name, _)| name) {
                        if globals[argument] == Some(index) && !slots.contains_key(argument) {
                            linear = false;
                        }
                    }
                }
            };
            for child in &step.children { child.walk(&mut check); }
            if step.op == "global.set" {
                if let Some((&argument, _)) = step.args.first().and_then(|arg|
                    globals.get_key_value(arg.as_ref()).filter(|(_, owner)| **owner == Some(index)))
                {
                    let next = slots.len();
                    slots.entry(argument).or_insert_with(|| format!("\0native_scratch{next}"));
                }
            } else {
                check(step);
            }
        }
        if linear && !slots.is_empty() {
            result.insert(name, slots);
        }
    }
    result
}

fn merge_functions<'a>(
    functions: &mut Vec<Function<'a>>, protected: &HashSet<&str>,
    slots: &HashMap<&str, HashMap<&str, String>>, report: &mut Report,
) {
    // Without an exact map of references, do not remove any function.
    for function in functions.iter() {
        let mut barrier = function.opaque_body();
        for node in &function.body {
            node.walk(&mut |node| barrier |= positional_function_reference(node));
        }
        if barrier {
            return;
        }
    }
    let no_slots = HashMap::new();
    loop {
        let mut seen = HashMap::new();
        let mut remove = HashMap::new();
        for function in functions.iter() {
            let Some(name) = function.name else { continue };
            if protected.contains(name) || function.header.iter().any(|node| matches!(node.op, "import" | "export")) {
                continue;
            }
            if let Some(key) = canonical_function(function, slots.get(name).unwrap_or(&no_slots)) {
                let representative = *seen.entry(key).or_insert(name);
                if representative != name {
                    remove.insert(name, representative);
                    report.shared_native_tails += usize::from(slots.contains_key(name));
                }
            }
        }
        if remove.is_empty() {
            break;
        }
        for target in report.function_aliases.values_mut() {
            if let Some(name) = remove.get(target.as_str()) {
                *target = (*name).to_owned();
            }
        }
        // Record aliases in source order for deterministic manifests.
        for name in functions.iter().filter_map(|function| function.name) {
            if let Some(target) = remove.get(name) {
                report.function_aliases.insert(name.into(), (*target).into());
            }
        }
        functions.retain(|function| function.name.is_none_or(|name| !remove.contains_key(name)));
        fn redirect(node: &mut Node<'_>, aliases: &HashMap<&str, &str>) -> bool {
            let mut changed = false;
            if matches!(node.op, "call" | "return_call") {
                if let Some(target) = aliases.get(node.args[0].as_ref()) {
                    node.args[0] = Cow::Owned((*target).into());
                    changed = true;
                }
            }
            node.children.iter_mut().fold(changed, |changed, child| redirect(child, aliases) | changed)
        }
        for function in functions.iter_mut() {
            for node in &mut function.body {
                function.changed |= redirect(node, &remove);
            }
        }
    }
    report.merged_functions = report.function_aliases.len();
}

#[cfg(test)]
pub(crate) fn optimize(text: &str, details: bool) -> Result<(Option<String>, Report), String> {
    optimize_module(text, details, false)
}

pub(crate) fn optimize_module(text: &str, details: bool, request_entry: bool) -> Result<(Option<String>, Report), String> {
    let (mut functions, shell, end) = ir::functions(text)?;
    let original = functions.iter().map(|function| function.span.clone()).collect::<Vec<_>>();
    let mut protected = HashSet::new();
    let mut identity_visible = false;
    let mut closed_entry = request_entry;
    let mut imports = 0;
    let mut calls = Signatures::new();
    for span in &shell {
        let fragment = &text[span.clone()];
        let lexer = Lexer::new(fragment);
        let mut position = 0;
        closed_entry &= ["(import", "(memory", "(global", "(data"].iter().any(|field| fragment.starts_with(field));
        while let Some(token) = ir::next(&lexer, &mut position)? {
            let word = token.src(fragment);
            if token.kind == TokenKind::Id {
                protected.insert(word);
            } else if token.kind == TokenKind::Keyword {
                identity_visible |= matches!(word, "table" | "elem" | "ref.func");
                imports += usize::from(word == "import");
            } else if matches!(token.kind, TokenKind::Integer(_)) {
                // Numeric export/start references cannot follow renumbering.
                identity_visible |= fragment.starts_with("(export") || fragment.starts_with("(start");
            }
        }
        if fragment.starts_with("(import") {
            ir::import_signature(fragment, &mut calls)?;
        }
    }
    let mut names = protected.iter().map(|name| (*name).to_owned()).collect::<HashSet<_>>();
    for function in &functions {
        if let Some(name) = function.name {
            names.insert(name.to_owned());
            if let Some(signature) = function.signature() {
                calls.insert(name.to_owned(), signature);
            }
        }
    }
    let mut report = Report::default();
    if closed_entry && !identity_visible {
        report.single_execution_expressions = crate::wasm_expr_cache::optimize(&mut functions).unwrap_or_default();
        report.scalar_result_reads = crate::scalar_results::optimize(&mut functions, &protected, &mut calls);
    }
    let mut scalar_helpers = Vec::new();
    report.scalar_objects = crate::scalar_objects::optimize(&mut functions, &mut names, &mut scalar_helpers);
    for function in &mut functions {
        if !function.opaque_body() {
            function.changed |= simplify_body(&mut function.body, 0, &mut report);
        }
    }
    report.cfg_tails = crate::cfg_tails::factor(&mut functions, &calls);
    let mut expressions = outline_expressions(&mut functions, &mut calls, &mut names, &mut report);
    expressions.extend(scalar_helpers);
    // Put generated expressions through the same sharing and sequence passes.
    // Their spans belong to a different source and are emitted after the originals.
    let expression_module = format!("(module\n{}\n)", expressions.join("\n"));
    let (mut expression_functions, _, _) = ir::functions(&expression_module)?;
    let originals_end = text.len();
    for function in &mut expression_functions {
        function.span.start += originals_end;
        function.span.end += originals_end;
        if let (Some(name), Some(signature)) = (function.name, function.signature()) {
            calls.insert(name.to_owned(), signature);
        }
    }
    functions.extend(expression_functions);
    if !identity_visible {
        let slots = continuation_slots(&functions, &shell, text);
        merge_functions(&mut functions, &protected, &slots, &mut report);
    }
    let (helpers, sequence_report) = crate::sequence_outline::outline(
        &mut functions, &calls, &mut names, imports, 0,
    );
    report.sequence = sequence_report;
    let tail_helpers = crate::cfg_tails::outline(&mut functions, &calls, &mut names, &mut report.cfg_tails);
    if !details {
        report.function_aliases.clear();
    }
    if expressions.is_empty() && helpers.is_empty() && report.merged_functions == 0
        && functions.iter().all(|f| !f.changed)
    {
        return Ok((None, report));
    }

    let mut output = String::with_capacity(text.len());
    let mut position = 0;
    let mut remaining = functions.iter().peekable();
    for span in original {
        output.push_str(&text[position..span.start]);
        if let Some(function) = remaining.next_if(|f| f.span == span) {
            if function.changed {
                function.render(&mut output);
            } else {
                output.push_str(&text[span.clone()]);
            }
        }
        position = span.end;
    }
    output.push_str(&text[position..end]);
    for function in remaining {
        debug_assert!(function.span.start >= originals_end);
        function.render(&mut output);
        output.push('\n');
    }
    for helper in helpers.into_iter().chain(tail_helpers) {
        output.push_str(&helper);
        output.push('\n');
    }
    output.push_str(&text[end..]);
    Ok((Some(output), report))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_tails_share_private_slots_assigned_in_the_same_activation() {
        let mut text = String::from("(module");
        for id in 1..=6 {
            write!(text, " (global $hr{id} (mut i32)(i32.const 0))").unwrap();
            write!(text, " (func $native0_n{id} (result i32 i32)
                (local $native_s i32)(local $native_v i32)
                (block $native_done").unwrap();
            if id == 3 {
                write!(text, " (local.set $native_v (global.get $hr{id}))").unwrap();
            }
            write!(text, " (global.set $hr{id} (i32.const 16))
                (local.set $native_s (i32.const 1))
                (local.set $native_v (global.get $hr{id}))
                (br $native_done))
                (local.get $native_s)(local.get $native_v))").unwrap();
        }
        text.push_str(r#" (func $outside (result i32) (global.get $hr4))
            (func $positional (result i32) (global.get $hr6))
            (func (export "run") (result i32 i32) (call $native0_n2)))"#);
        let (output, report) = optimize(&text, true).unwrap();
        let output = output.unwrap();
        assert_eq!(report.shared_native_tails, 2);
        assert_eq!(report.function_aliases.get("$native0_n2").map(String::as_str), Some("$native0_n1"));
        assert_eq!(report.function_aliases.get("$native0_n5").map(String::as_str), Some("$native0_n1"));
        assert!(!report.function_aliases.contains_key("$native0_n3"));
        assert!(!report.function_aliases.contains_key("$native0_n4"));
        assert!(!report.function_aliases.contains_key("$native0_n6"));
        wasmparser::Validator::new().validate_all(&wat::parse_str(output).unwrap()).unwrap();

        let positional = text.replace("(global.get $hr6))
            (func", "(global.get 5))
            (func");
        assert_eq!(optimize(&positional, true).unwrap().1.shared_native_tails, 0);
    }

    #[test]
    fn outlines_effects_and_writes_back_all_changed_locals() {
        let expression = "(call $effect (i32.add (i32.mul (local.get $a) (i32.const 3))
            (i32.xor (i32.shl (local.get $b) (i32.const 1))
                (i32.add (i32.mul (local.get $a) (i32.const 5)) (i32.shl (i32.const 9) (local.get $b))))))";
        let segment = "(local.set $a (call $effect (local.get $a)))
            (local.set $b (i32.add (local.get $a) (local.get $b)))
            (call $pair (local.get $a) (local.get $b)) (local.set $b) (local.set $a)
            (local.set $a (call $effect (i32.xor (local.get $a) (i32.const 7))))
            (local.set $b (call $effect (i32.add (local.get $a) (local.get $b))))";
        let mut text = String::from("(module
            (import \"test\" \"effect\" (func $host_effect (param i32) (result i32)))
            (func $effect (param $arg i32) (result i32) (call $host_effect (local.get $arg)))
            (func $pair (param $a i32) (param $b i32) (result i32 i32)
                (i32.sub (local.get $a) (local.get $b)) (i32.add (local.get $a) (local.get $b)))
            (func $same0 (param $value i32) (result i32) (i32.xor (local.get $value) (i32.const 19)))
            (func $same1 (param $x i32) (result i32) (i32.xor (local.get $x) (i32.const 19)))
            (func $aliased (result i32) (call $same1 (i32.const 4)))
            (func (export \"run\") (param $a i32) (param $b i32) (result i32 i32)
              (block $exit (if (i32.eq (i64.eqz (i64.const 0)) (i32.const 1))
                (then (block (br $exit)) unreachable) (else unreachable)))
              (local.set $b (i32.add (local.get $b) (call $aliased)))");
        for _ in 0..5 {
            write!(text, " (local.set $a {expression})").unwrap();
        }
        for _ in 0..70 {
            text.push_str(segment);
        }
        text.push_str("(local.get $a) (local.get $b)))");
        let (optimized, report) = optimize(&text, true).unwrap();
        let optimized = optimized.unwrap();
        assert_eq!(report.constant_operations, 2);
        assert_eq!(report.constant_branches, 1);
        assert_eq!(report.function_aliases["$same1"], "$same0");
        assert!(report.outlined_expression_sites >= 5);
        let report = serde_json::to_value(report).unwrap();
        assert!(report["sequence"]["sites"].as_u64().unwrap() > 10);
        assert!(report["sequence"]["functions"].as_array().unwrap().iter()
            .any(|function| function["outputs"] == 2 && function["inputs"] == 2));
        let original = wat::parse_str(&text).unwrap();
        let rewritten = wat::parse_str(&optimized).unwrap();
        assert!(rewritten.len() < original.len());
        let (large, large_report) = optimize_large_module(&text, LargeMode::Shared).unwrap();
        assert!(large_report.sequence.helpers > 0);
        let large = wat::parse_str(&large.unwrap()).unwrap();
        wasmparser::Validator::new().validate_all(&large).unwrap();
        assert!(large.len() < original.len());
        let (module, module_report) = optimize_large_module(&text, LargeMode::ModuleSharing).unwrap();
        assert!(module_report.sequence.helpers > 0);
        let module = wat::parse_str(&module.unwrap()).unwrap();
        wasmparser::Validator::new().validate_all(&module).unwrap();
        assert!(module.len() < original.len());
        if let Some(directory) = std::env::var_os("CHIBURU_EMISSION_TEST_OBSERVATIONS") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("original.wasm"), original).unwrap();
            std::fs::write(directory.join("optimized.wasm"), rewritten).unwrap();
            std::fs::write(directory.join("large.wasm"), large).unwrap();
            std::fs::write(directory.join("module.wasm"), module).unwrap();
            std::fs::write(directory.join("large-passes.json"), serde_json::to_vec(&large_report).unwrap()).unwrap();
            std::fs::write(directory.join("passes.json"), serde_json::to_vec(&report).unwrap()).unwrap();
        }
    }

    #[test]
    fn collects_the_same_sequence_in_different_wat_batches() {
        let padding = " ".repeat(1024 * 1024);
        let steps = "(local.set $value (i32.add (local.get $value) (i32.const 7)))".repeat(14);
        let mut text = String::from("(module");
        for i in 0..8 {
            write!(text, "(func $padding{i} (;{padding};)) (func (export \"run{i}\")
              (param $value i32) (result i32) {steps} (local.get $value))").unwrap();
        }
        text.push(')');
        let (_, batch) = optimize_large_module(&text, LargeMode::Shared).unwrap();
        assert_eq!(batch.sequence.helpers, 0);
        let (optimized, module) = optimize_large_module(&text, LargeMode::ModuleSharing).unwrap();
        assert!(module.sequence.helpers > 0);
        let code = wat::parse_str(&optimized.unwrap()).unwrap();
        wasmparser::Validator::new().validate_all(&code).unwrap();
    }

    #[test]
    fn preserves_function_identity_and_effect_barriers() {
        let source = "(module (type $t (func (result i32)))
            (table 2 funcref) (elem (i32.const 0) $first $second)
            (func $first (type $t) (i32.const 1))
            (func $second (type $t) (i32.const 1))
            (func (export \"div\") (result i32) (i32.div_s (i32.const 1) (i32.const 0))))";
        let (optimized, report) = optimize(source, false).unwrap();
        assert!(optimized.is_none());
        assert_eq!(report.merged_functions, 0);
        assert_eq!(report.constant_operations, 0);
    }
}
