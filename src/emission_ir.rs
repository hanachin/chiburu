//! The folded instruction subset emitted by the native WAT generator.
use std::{borrow::Cow, collections::HashMap, fmt::Write, ops::Range};
use wast::lexer::{Lexer, Token, TokenKind};

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct Node<'a> {
    pub(crate) op: &'a str,
    pub(crate) args: Vec<Cow<'a, str>>,
    pub(crate) children: Vec<Self>,
    folded: bool,
}

impl<'a> Node<'a> {
    pub(crate) fn new(op: &'a str, args: Vec<&'a str>, children: Vec<Self>) -> Self {
        Self { op, args: args.into_iter().map(Cow::Borrowed).collect(), children, folded: true }
    }

    pub(crate) fn local(&self) -> Option<&str> {
        matches!(self.op, "local.get" | "local.set" | "local.tee")
            .then(|| self.args.first().map(Cow::as_ref)).flatten()
    }

    pub(crate) fn walk(&self, f: &mut impl FnMut(&Self)) {
        f(self);
        for child in &self.children {
            child.walk(f);
        }
    }

    pub(crate) fn render(&self, out: &mut String) {
        self.render_locals(out, &|name| name);
    }

    pub(crate) fn render_locals<'b>(&'b self, out: &mut String, rename: &impl Fn(&'b str) -> &'b str) {
        self.render_bindings(out, rename, &|name| name);
    }

    pub(crate) fn render_bindings<'b>(
        &'b self, out: &mut String, local: &impl Fn(&'b str) -> &'b str,
        global: &impl Fn(&'b str) -> &'b str,
    ) {
        self.render_replacing(out, local, global, &mut |_, _| false);
    }

    pub(crate) fn render_replacing<'b>(
        &'b self, out: &mut String, local: &impl Fn(&'b str) -> &'b str,
        global: &impl Fn(&'b str) -> &'b str,
        replace: &mut impl FnMut(&'b Self, &mut String) -> bool,
    ) {
        if replace(self, out) {
            return;
        }
        if !self.folded {
            out.push_str(self.op);
            return;
        }
        out.push('(');
        out.push_str(self.op);
        for arg in &self.args {
            out.push(' ');
            out.push_str(match self.op {
                "local.get" | "local.set" | "local.tee" => local(arg),
                "global.get" | "global.set" => global(arg),
                _ => arg,
            });
        }
        for child in &self.children {
            out.push(' ');
            child.render_replacing(out, local, global, replace);
        }
        out.push(')');
    }

    pub(crate) fn integer_literal(&self) -> Option<(&'static str, &Cow<'a, str>)> {
        let ty = match self.op {
            "i32.const" => "i32",
            "i64.const" => "i64",
            _ => return None,
        };
        match self.args.as_slice() {
            [value] if self.folded && self.children.is_empty() => Some((ty, value)),
            _ => None,
        }
    }

    pub(crate) fn block_body(&self) -> bool {
        matches!(self.op, "block" | "loop" | "then" | "else")
    }

    pub(crate) fn declaration(&self) -> bool {
        matches!(self.op, "type" | "param" | "result" | "local" | "export" | "import")
    }
}

pub(crate) struct Function<'a> {
    pub(crate) span: Range<usize>,
    pub(crate) name: Option<&'a str>,
    pub(crate) header: Vec<Node<'a>>,
    pub(crate) body: Vec<Node<'a>>,
    pub(crate) changed: bool,
}

#[derive(Clone, Default)]
pub(crate) struct Signature<'a> {
    pub(crate) params: Vec<&'a str>,
    pub(crate) results: Vec<&'a str>,
}

pub(crate) type Signatures<'a> = HashMap<String, Signature<'a>>;

pub(crate) struct LocalBindings<'a> {
    pub(crate) names: HashMap<String, String>,
    pub(crate) locals: Vec<&'a str>,
}

impl<'a> Function<'a> {
    pub(crate) fn signature(&self) -> Option<Signature<'a>> {
        signature(&self.header)
    }

    pub(crate) fn locals(&self) -> HashMap<&'a str, &'a str> {
        self.header.iter()
            .filter(|node| matches!(node.op, "param" | "local"))
            .filter_map(|node| match node.args.as_slice() {
                [Cow::Borrowed(name), Cow::Borrowed(ty)] if name.starts_with('$') => Some((*name, *ty)),
                _ => None,
            })
            .collect()
    }

    pub(crate) fn canonical_locals(&self) -> Option<LocalBindings<'a>> {
        let mut names = HashMap::new();
        let mut position = 0;
        for param in self.header.iter().filter(|node| node.op == "param") {
            if let Some(name) = param.args.first().filter(|arg| arg.starts_with('$')) {
                names.insert(name.to_string(), format!("$p{position}"));
                position += 1;
            } else {
                position += param.args.len();
            }
        }
        let declared = self.locals();
        let mut locals = Vec::new();
        let mut valid = true;
        for node in &self.body {
            node.walk(&mut |node| {
                let Some(name) = node.local() else { return };
                if names.contains_key(name) {
                    return;
                }
                if let Some(&ty) = declared.get(name) {
                    names.insert(name.to_owned(), format!("$l{}", locals.len()));
                    locals.push(ty);
                } else {
                    valid = false;
                }
            });
        }
        valid.then_some(LocalBindings { names, locals })
    }

    pub(crate) fn opaque_body(&self) -> bool {
        let mut opaque = false;
        for node in &self.body {
            node.walk(&mut |node| {
                // Multi-token linear instructions have no child structure.
                opaque |= !node.folded && !matches!(node.op, "unreachable" | "nop");
            });
        }
        opaque
    }

    pub(crate) fn render(&self, out: &mut String) {
        out.push_str("(func");
        if let Some(name) = self.name {
            write!(out, " {name}").unwrap();
        }
        for node in self.header.iter().chain(&self.body) {
            out.push(' ');
            node.render(out);
        }
        out.push(')');
    }
}

fn signature<'a>(header: &[Node<'a>]) -> Option<Signature<'a>> {
    let mut sig = Signature::default();
    for decl in header {
        let target = match decl.op {
            "type" => return None,
            "param" => &mut sig.params,
            "result" => &mut sig.results,
            _ => continue,
        };
        if !decl.children.is_empty() {
            return None;
        }
        for arg in &decl.args {
            if let Cow::Borrowed(ty) = arg {
                if !ty.starts_with('$') {
                    target.push(*ty);
                }
            }
        }
    }
    Some(sig)
}

pub(crate) fn integer(ty: &str) -> bool {
    matches!(ty, "i32" | "i64")
}

/// Inputs and results in Wasm stack order. Every non-listed instruction
/// is a barrier. In particular, globals and control transfers stay in place.
pub(crate) fn instruction<'a>(
    node: &Node<'a>, locals: &HashMap<&'a str, &'a str>, calls: &Signatures<'a>,
) -> Option<Signature<'a>> {
    let one = |ty| vec![ty];
    let pair = |ty| vec![ty; 2];
    let (params, results) = match node.op {
        "local.get" | "local.set" | "local.tee" => {
            let ty = *locals.get(node.local()?)?;
            if !integer(ty) || node.args.len() != 1 {
                return None;
            }
            match node.op {
                "local.get" => (vec![], one(ty)),
                "local.set" => (one(ty), vec![]),
                _ => (one(ty), one(ty)),
            }
        }
        "call" if node.args.len() == 1 => {
            let sig = calls.get(node.args[0].as_ref())?;
            return sig.params.iter().chain(&sig.results).all(|ty| integer(ty)).then(|| sig.clone());
        }
        "memory.copy" | "memory.fill" if node.args.is_empty() => (vec!["i32"; 3], vec![]),
        "memory.size" if node.args.is_empty() => (vec![], one("i32")),
        "memory.grow" if node.args.is_empty() => (one("i32"), one("i32")),
        op => {
            let (ty, operation) = op.split_once('.')?;
            if !integer(ty) {
                return None;
            }
            match operation {
                "const" if node.args.len() == 1 => (vec![], one(ty)),
                "load" | "load8_s" | "load8_u" | "load16_s" | "load16_u" |
                "load32_s" | "load32_u" => (one("i32"), one(ty)),
                "store" | "store8" | "store16" | "store32" => (vec!["i32", ty], vec![]),
                _ if !node.args.is_empty() => return None,
                "wrap_i64" if ty == "i32" => (one("i64"), one("i32")),
                "extend_i32_s" | "extend_i32_u" if ty == "i64" => (one("i32"), one("i64")),
                "eqz" => (one(ty), one("i32")),
                "clz" | "ctz" | "popcnt" | "extend8_s" | "extend16_s" | "extend32_s" =>
                    (one(ty), one(ty)),
                "add" | "sub" | "mul" | "div_s" | "div_u" | "rem_s" | "rem_u" |
                "and" | "or" | "xor" | "shl" | "shr_s" | "shr_u" | "rotl" | "rotr" =>
                    (pair(ty), one(ty)),
                "eq" | "ne" | "lt_s" | "lt_u" | "gt_s" | "gt_u" | "le_s" | "le_u" |
                "ge_s" | "ge_u" => (pair(ty), one("i32")),
                _ => return None,
            }
        }
    };
    Some(Signature { params, results })
}

pub(crate) fn visit_bodies<'a>(
    body: &[Node<'a>], f: &mut impl FnMut(&[Node<'a>]),
) {
    f(body);
    for node in body {
        visit_nested_bodies(node, f);
    }
}

fn visit_nested_bodies<'a>(node: &Node<'a>, f: &mut impl FnMut(&[Node<'a>])) {
    if node.block_body() {
        let start = node.children.iter().take_while(|child| child.declaration()).count();
        visit_bodies(&node.children[start..], f);
    } else {
        for child in &node.children {
            visit_nested_bodies(child, f);
        }
    }
}

pub(crate) fn edit_bodies<'a>(
    body: &mut [Node<'a>], f: &mut impl FnMut(&mut Vec<Node<'a>>, usize),
) {
    for node in body {
        if node.block_body() {
            let start = node.children.iter().take_while(|child| child.declaration()).count();
            f(&mut node.children, start);
        } else {
            edit_bodies(&mut node.children, f);
        }
    }
}

pub(crate) fn next(lexer: &Lexer<'_>, position: &mut usize) -> Result<Option<Token>, String> {
    while let Some(token) = lexer.parse(position).map_err(|error| error.to_string())? {
        if !matches!(token.kind, TokenKind::LineComment | TokenKind::BlockComment | TokenKind::Whitespace) {
            return Ok(Some(token));
        }
    }
    Ok(None)
}

fn token(lexer: &Lexer<'_>, position: &mut usize) -> Result<Token, String> {
    next(lexer, position)?.ok_or_else(|| "incomplete emitted WAT".into())
}

fn parse_node<'a>(
    lexer: &Lexer<'a>, text: &'a str, position: &mut usize, current: Token, depth: usize,
) -> Result<Node<'a>, String> {
    if current.kind != TokenKind::LParen {
        return Ok(Node { op: current.src(text), args: vec![], children: vec![], folded: false });
    }
    if depth >= 512 {
        return Err("emitted WAT exceeds folded depth".into());
    }
    let op = token(lexer, position)?.src(text);
    let mut node = Node::new(op, vec![], vec![]);
    loop {
        let current = token(lexer, position)?;
        match current.kind {
            TokenKind::RParen => return Ok(node),
            TokenKind::LParen => node.children.push(parse_node(lexer, text, position, current, depth + 1)?),
            _ if node.children.is_empty()
                && (!node.block_body() || node.args.is_empty() && current.kind == TokenKind::Id) =>
                node.args.push(Cow::Borrowed(current.src(text))),
            _ => node.children.push(parse_node(lexer, text, position, current, depth + 1)?),
        }
    }
}

fn function<'a>(lexer: &Lexer<'a>, text: &'a str, position: &mut usize, start: usize) -> Result<Function<'a>, String> {
    let mut first = token(lexer, position)?;
    let name = (first.kind == TokenKind::Id).then(|| first.src(text));
    if name.is_some() {
        first = token(lexer, position)?;
    }
    let mut header = Vec::new();
    let mut body = Vec::new();
    while first.kind != TokenKind::RParen {
        let node = parse_node(lexer, text, position, first, 0)?;
        if body.is_empty() && node.declaration() {
            header.push(node);
        } else {
            body.push(node);
        }
        first = token(lexer, position)?;
    }
    Ok(Function { span: start..*position, name, header, body, changed: false })
}

pub(crate) fn read_function(text: &str, start: usize) -> Result<Function<'_>, String> {
    let lexer = Lexer::new(text);
    let mut position = start;
    if token(&lexer, &mut position)?.kind != TokenKind::LParen
        || token(&lexer, &mut position)?.src(text) != "func"
    {
        return Err("expected emitted WAT function".into());
    }
    function(&lexer, text, &mut position, start)
}

pub(crate) struct ModuleSpans<'a> {
    pub(crate) functions: Vec<(Option<&'a str>, Range<usize>)>,
    pub(crate) shell: Vec<Range<usize>>,
    pub(crate) end: usize,
}

pub(crate) fn module_spans(text: &str) -> Result<ModuleSpans<'_>, String> {
    let lexer = Lexer::new(text);
    let mut position = 0;
    if token(&lexer, &mut position)?.kind != TokenKind::LParen
        || token(&lexer, &mut position)?.src(text) != "module"
    {
        return Err("expected emitted WAT module".into());
    }
    let mut functions = Vec::new();
    let mut shell = Vec::new();
    loop {
        let start = token(&lexer, &mut position)?;
        match start.kind {
            TokenKind::RParen => return Ok(ModuleSpans { functions, shell, end: start.offset }),
            TokenKind::LParen => (),
            _ => return Err("unexpected emitted WAT field".into()),
        }
        let is_function = token(&lexer, &mut position)?.src(text) == "func";
        let mut lookahead = position;
        let name = if is_function {
            let name = token(&lexer, &mut lookahead)?;
            (name.kind == TokenKind::Id).then(|| name.src(text))
        } else { None };
        let mut depth = 1;
        while depth != 0 {
            match token(&lexer, &mut position)?.kind {
                TokenKind::LParen => depth += 1,
                TokenKind::RParen => depth -= 1,
                _ => (),
            }
        }
        if is_function {
            functions.push((name, start.offset..position));
        } else {
            shell.push(start.offset..position);
        }
    }
}

pub(crate) fn read_signature(text: &str, start: usize, named: bool) -> Result<Option<Signature<'_>>, String> {
    let lexer = Lexer::new(text);
    let mut position = start;
    token(&lexer, &mut position)?; // '('
    token(&lexer, &mut position)?; // 'func'
    if named { token(&lexer, &mut position)?; }
    let mut header = Vec::new();
    loop {
        let current = token(&lexer, &mut position)?;
        if current.kind != TokenKind::LParen { break; }
        let mut peek = position;
        let op = token(&lexer, &mut peek)?.src(text);
        if !matches!(op, "type" | "param" | "result" | "local" | "export" | "import") { break; }
        header.push(parse_node(&lexer, text, &mut position, current, 0)?);
    }
    Ok(signature(&header))
}

pub(crate) fn functions(text: &str) -> Result<(Vec<Function<'_>>, Vec<Range<usize>>, usize), String> {
    let lexer = Lexer::new(text);
    let mut position = 0;
    if token(&lexer, &mut position)?.kind != TokenKind::LParen
        || token(&lexer, &mut position)?.src(text) != "module"
    {
        return Err("expected emitted WAT module".into());
    }
    let mut functions = Vec::new();
    let mut shell = Vec::new();
    loop {
        let current = token(&lexer, &mut position)?;
        match current.kind {
            TokenKind::RParen => return Ok((functions, shell, current.offset)),
            TokenKind::LParen => (),
            _ => return Err("unexpected emitted WAT field".into()),
        }
        if token(&lexer, &mut position)?.src(text) != "func" {
            let mut depth = 1;
            while depth > 0 {
                match token(&lexer, &mut position)?.kind {
                    TokenKind::LParen => depth += 1,
                    TokenKind::RParen => depth -= 1,
                    _ => (),
                }
            }
            shell.push(current.offset..position);
            continue;
        }
        functions.push(function(&lexer, text, &mut position, current.offset)?);
    }
}

pub(crate) fn helper_name(names: &mut std::collections::HashSet<String>, kind: &str, index: usize) -> String {
    let mut name = format!("$shared_{kind}_{index}");
    while !names.insert(name.clone()) {
        name.push('_');
    }
    name
}

pub(crate) fn import_signature<'a>(text: &'a str, calls: &mut Signatures<'a>) -> Result<(), String> {
    let lexer = Lexer::new(text);
    let mut position = 0;
    let first = token(&lexer, &mut position)?;
    let import = parse_node(&lexer, text, &mut position, first, 0)?;
    if let [function] = import.children.as_slice() {
        if function.op == "func" {
            if let (Some(name), Some(sig)) = (function.args.first(), signature(&function.children)) {
                calls.insert(name.to_string(), sig);
            }
        }
    }
    Ok(())
}
