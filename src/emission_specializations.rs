//! Share emitted functions that differ only in integer literals.
use crate::emission_ir::{self as ir, Function, Node};
use indexmap::IndexMap;
use serde::Serialize;
use std::{borrow::Cow, collections::{HashMap, HashSet}, fmt::Write, ops::Range};
use wast::lexer::{Lexer, TokenKind};

#[derive(Default, Serialize)]
pub(crate) struct Report {
    helpers: usize,
    functions: usize,
    literal_parameters: usize,
    direct_calls: usize,
}

#[derive(PartialEq, Eq, Hash)]
struct Literal {
    ty: &'static str,
    position: Range<usize>,
}

#[derive(PartialEq, Eq, Hash)]
struct Shape<'a> {
    params: Vec<&'a str>,
    results: Vec<&'a str>,
    locals: Vec<&'a str>,
    body: String,
    literals: Vec<Literal>,
}

struct Member<'a> {
    name: &'a str,
    values: Vec<String>,
}

fn shape<'a>(function: &Function<'a>) -> Option<(Shape<'a>, Member<'a>, usize)> {
    let name = function.name?;
    let signature = function.signature()?;
    if signature.params.iter().chain(&signature.results).any(|ty| !ir::integer(ty))
        || function.opaque_body()
        || function.header.iter().any(|decl| decl.op == "import")
    {
        return None;
    }

    // Positional locals cannot be moved when the helper gets new parameters.
    let ir::LocalBindings { names, locals } = function.canonical_locals()?;
    if locals.iter().any(|ty| !ir::integer(ty)) {
        return None;
    }
    let mut size = 0;
    for node in &function.body {
        node.walk(&mut |node| {
            size += if node.local().is_some() || node.integer_literal().is_some() || node.op == "call" {
                2
            } else {
                1
            };
        });
    }
    if size < 16 {
        return None;
    }

    let mut body = String::new();
    let mut literals = Vec::new();
    let mut values = Vec::new();
    for node in &function.body {
        body.push(' ');
        node.render_replacing(&mut body, &|name| &names[name], &|global| global, &mut |node, out| {
            let Some((ty, value)) = node.integer_literal() else { return false };
            let start = out.len();
            write!(out, "(local.get $literal_{})", values.len()).unwrap();
            literals.push(Literal { ty, position: start..out.len() });
            values.push(value.to_string());
            true
        });
    }
    if values.is_empty() || values.len() > 128 {
        return None;
    }
    Some((Shape { params: signature.params, results: signature.results, locals, body, literals },
          Member { name, values }, size))
}

struct Adapter {
    helper: String,
    values: Vec<(&'static str, String)>,
}

impl Adapter {
    fn redirect(&self, call: &mut Node<'_>) {
        call.args[0] = Cow::Owned(self.helper.clone());
        call.children.extend(self.values.iter().map(|(ty, value)| {
            let opcode = if *ty == "i32" { "i32.const" } else { "i64.const" };
            let mut literal = Node::new(opcode, vec![], vec![]);
            literal.args.push(Cow::Owned(value.clone()));
            literal
        }));
    }
}

fn redirect_calls(node: &mut Node<'_>, adapters: &HashMap<&str, Adapter>) -> usize {
    let mut changed = node.children.iter_mut().map(|child| redirect_calls(child, adapters)).sum();
    if matches!(node.op, "call" | "return_call") {
        if let Some(adapter) = node.args.first().and_then(|name| adapters.get(name.as_ref())) {
            adapter.redirect(node);
            changed += 1;
        }
    }
    changed
}

struct LiteralParameters {
    slots: Vec<Option<usize>>,
    inputs: Vec<usize>,
}

impl LiteralParameters {
    fn collect(shape: &Shape<'_>, members: &[Member<'_>]) -> Option<Self> {
        let mut inputs: Vec<usize> = Vec::new();
        let mut slots = Vec::new();
        for (slot, literal) in shape.literals.iter().enumerate() {
            if members[1..].iter().all(|member| member.values[slot] == members[0].values[slot]) {
                slots.push(None);
                continue;
            }
            let input = inputs.iter().copied().find(|&input| {
                literal.ty == shape.literals[input].ty
                    && members.iter().all(|member| member.values[slot] == member.values[input])
            }).unwrap_or_else(|| { inputs.push(slot); slot });
            if inputs.len() > 8 {
                return None;
            }
            slots.push(Some(input));
        }
        (!inputs.is_empty()).then_some(Self { slots, inputs })
    }
}

fn helper(shape: &Shape<'_>, first: &Member<'_>, name: &str, literals: &LiteralParameters) -> String {
    let mut output = format!("(func {name}");
    for (index, ty) in shape.params.iter().enumerate() {
        write!(output, " (param $p{index} {ty})").unwrap();
    }
    for &slot in &literals.inputs {
        write!(output, " (param $literal_{slot} {})", shape.literals[slot].ty).unwrap();
    }
    for ty in &shape.results {
        write!(output, " (result {ty})").unwrap();
    }
    for (index, ty) in shape.locals.iter().enumerate() {
        write!(output, " (local $l{index} {ty})").unwrap();
    }
    let mut start = 0;
    for (slot, literal) in shape.literals.iter().enumerate() {
        output.push_str(&shape.body[start..literal.position.start]);
        if let Some(input) = literals.slots[slot] {
            write!(output, "(local.get $literal_{input})").unwrap();
        } else {
            write!(output, "({}.const {})", literal.ty, first.values[slot]).unwrap();
        }
        start = literal.position.end;
    }
    output.push_str(&shape.body[start..]);
    output.push(')');
    output
}

pub(crate) fn outline(text: &str) -> Result<(Option<String>, Report), String> {
    let spans = ir::module_spans(text)?;
    let mut candidates = IndexMap::<Shape<'_>, (usize, Vec<Member<'_>>)>::new();
    let mut remaining = 32 * 1024 * 1024usize;
    for (_, span) in &spans.functions {
        if !(64..=64 * 1024).contains(&span.len()) {
            continue;
        }
        let Ok(function) = ir::read_function(text, span.start) else { continue };
        let Some((key, member, size)) = shape(&function) else { continue };
        let charge = key.body.len() + member.values.iter().map(|value| value.len() + 48).sum::<usize>() + 256;
        if charge > remaining {
            break;
        }
        remaining -= charge;
        candidates.entry(key).or_insert_with(|| (size, Vec::new())).1.push(member);
    }

    let mut report = Report::default();
    let mut helpers = Vec::new();
    let mut adapters = HashMap::new();
    // Include all declarations so a generated helper cannot collide with a named import.
    let mut names: HashSet<_> = spans.functions.iter().filter_map(|(name, _)| name.map(str::to_owned)).collect();
    for span in &spans.shell {
        let field = &text[span.clone()];
        if field.starts_with("(import") {
            let lexer = Lexer::new(field);
            let mut pos = 0;
            while let Some(token) = ir::next(&lexer, &mut pos)? {
                if token.kind == TokenKind::Id {
                    names.insert(token.src(field).to_owned());
                }
            }
        }
    }
    for (key, (size, members)) in candidates {
        if members.len() < 2 {
            continue;
        }
        let Some(literals) = LiteralParameters::collect(&key, &members) else { continue };
        // Keep the original signature available for addressable references.
        // The final binary-size comparison also accounts for the call sites.
        let wrapper_bytes = 6 + 2 * key.params.len() + 4 * literals.inputs.len();
        if (members.len() - 1) * size <= members.len() * wrapper_bytes + 12 {
            continue;
        }
        let name = ir::helper_name(&mut names, "specialization", helpers.len());
        helpers.push(helper(&key, &members[0], &name, &literals));
        report.helpers += 1;
        report.functions += members.len();
        report.literal_parameters += literals.inputs.len();
        for member in members {
            let values = literals.inputs.iter()
                .map(|&slot| (key.literals[slot].ty, member.values[slot].clone())).collect();
            adapters.insert(member.name, Adapter { helper: name.clone(), values });
        }
    }
    if helpers.is_empty() {
        return Ok((None, report));
    }

    let mut output = String::with_capacity(text.len());
    let mut previous = 0;
    for (_, span) in &spans.functions {
        let Ok(mut function) = ir::read_function(text, span.start) else { continue };
        let changes = if let Some(adapter) = function.name.and_then(|name| adapters.get(name)) {
            let count = function.signature().unwrap().params.len();
            let mut call = Node::new("call", vec![""], Vec::new());
            for slot in 0..count {
                let mut get = Node::new("local.get", vec![], vec![]);
                get.args.push(Cow::Owned(slot.to_string()));
                call.children.push(get);
            }
            adapter.redirect(&mut call);
            function.header.retain(|decl| decl.op != "local");
            function.body = vec![call];
            1
        } else {
            let changed = function.body.iter_mut().map(|node| redirect_calls(node, &adapters)).sum();
            report.direct_calls += changed;
            changed
        };
        if changes != 0 {
            output.push_str(&text[previous..span.start]);
            function.render(&mut output);
            previous = span.end;
        }
    }
    output.push_str(&text[previous..spans.end]);
    for code in &helpers {
        let mut function = ir::read_function(code, 0)?;
        report.direct_calls += function.body.iter_mut().map(|node| redirect_calls(node, &adapters)).sum::<usize>();
        function.render(&mut output);
        output.push('\n');
    }
    output.push_str(&text[spans.end..]);
    Ok((Some(output), report))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shares_typed_literals_and_preserves_direct_and_addressable_calls() {
        let mut text = String::from("(module
            (type $pair (func (param i32) (result i32 i64)))
            (import \"host\" \"write\" (func $write (param i32)))
            (table 1 funcref)
            (elem (i32.const 0) $f1)");
        for member in 0..4 {
            // Stable calls and the branch stay in place. Only the two
            // literals that actually vary become additional parameters.
            let varying = 200 + member;
            write!(text, "(func $f{member} (export \"f{member}\")
                (param $arg{member} i32) (result i32 i64) (local $saved{member} i32)
                (local.set $saved{member} (i32.add (local.get $arg{member}) (i32.const {varying})))
                (if (i32.lt_s (local.get $arg{member}) (i32.const 0)) (then (unreachable)))
                (call $write (i32.const {varying}))").unwrap();
            for index in 0..24 {
                write!(text, "(call $write (i32.add (local.get $saved{member}) (i32.const {index})))").unwrap();
            }
            write!(text, "(local.get $saved{member})(i64.const {}))", -1000 - member).unwrap();
        }
        text.push_str("(func (export \"direct\") (param i32) (result i32 i64) (call $f0 (local.get 0)))
                       (func (export \"indirect\") (param i32) (result i32 i64)
                         (call_indirect (type $pair) (local.get 0) (i32.const 0))))");
        let (output, report) = outline(&text).unwrap();
        let output = output.unwrap();
        assert_eq!(report.helpers, 1);
        assert_eq!(report.functions, 4);
        assert_eq!(report.literal_parameters, 2);
        assert_eq!(report.direct_calls, 1);
        let input_wasm = wat::parse_str(text).unwrap();
        let output_wasm = wat::parse_str(output).unwrap();
        wasmparser::Validator::new().validate_all(&output_wasm).unwrap();
        assert!(output_wasm.len() < input_wasm.len());
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("literal-sharing-input.wasm"), input_wasm).unwrap();
            std::fs::write(directory.join("literal-sharing-output.wasm"), output_wasm).unwrap();
        }
    }

    #[test]
    fn keeps_positional_locals_and_different_side_effects_out_of_the_group() {
        let first = "(local.set $temp (i32.const 255)) (call $one (local.get $temp))".repeat(24);
        let output = |second: String| outline(&format!("(module
            (import \"host\" \"one\" (func $one (param i32)))
            (import \"host\" \"two\" (func $two (param i32)))
            (func $first (local $temp i32) {first})
            (func $second (local $temp i32) {second}))")).unwrap().0;
        let variant = first.replacen("255", "256", 1);
        assert!(output(variant.replace("$one", "$two")).is_none());
        assert!(output(variant.replace("local.get $temp", "local.get 0")).is_none());
    }
}
