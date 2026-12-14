//! Compile static Wasm templates to typed Rust constructors.
use proc_macro2::{Group, TokenStream, TokenTree};
use quote::{format_ident, quote};
use syn::LitStr;
mod ops;
use ops::*;

macro_rules! names {
    ($($op:ident => $name:literal,)*) => {
        fn command(word: &str) -> Option<Op> {
            match word { $($name => Some(Op::$op),)* _ => None }
        }
    }
}
operations!(names);

fn compile(text: &str, suffix: TokenStream, formatted: bool) -> Option<TokenStream> {
    if !text.contains(['(', ')', ';'])
        && !text.contains("unreachable")
        && !text.starts_with("i64.")
        && !(formatted
            && text.starts_with('{')
            && text.ends_with('}')
            && text
                .split('}')
                .filter(|s| !s.is_empty())
                .all(|s| s.trim_start().starts_with('{') && !s.contains(':'))
            && text.matches('{').count() > 1)
    {
        return None;
    }
    let mut args = Vec::new();
    let mut named = std::collections::HashMap::new();
    let mut tokens = suffix.into_iter().peekable();
    while tokens.next().is_some() && tokens.peek().is_some() {
        let mut arg = TokenStream::new();
        while tokens
            .peek()
            .is_some_and(|t| !matches!(t,TokenTree::Punct(p) if p.as_char()==','))
        {
            arg.extend([tokens.next().unwrap()]);
        }
        let parts: Vec<_> = arg.clone().into_iter().collect();
        if let [TokenTree::Ident(name), TokenTree::Punct(eq), rest @ ..] = &parts[..] {
            if eq.as_char() == '=' {
                named.insert(name.to_string(), args.len());
                arg = rest.iter().cloned().collect();
            }
        }
        args.push(arg);
    }
    let mut n = 0usize;
    let mut hole = |key: &str| {
        if key.is_empty() {
            n += 1;
            n - 1
        } else if let Ok(i) = key.parse::<usize>() {
            i
        } else {
            *named.entry(key.to_owned()).or_insert_with(|| {
                let id = format_ident!("{}", key);
                args.push(quote!(#id));
                args.len() - 1
            })
        }
    };
    let mut out = Vec::new();
    let mut input = text;
    while !input.is_empty() {
        input = input.trim_start();
        if input.is_empty() {
            break;
        }
        if input.starts_with(";;") || input.starts_with("(;") {
            let (hook, rest) = if input.starts_with(";;") {
                input.split_once('\n').unwrap_or((input, ""))
            } else {
                input.split_at(input.find(";)")? + 2)
            };
            if hook
                .chars()
                .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || "_;() ".contains(c))
            {
                out.push(quote!(P::Hook(#hook)));
            }
            input = rest;
        } else if let Some(after) = input.strip_prefix('(') {
            let end = after.find([' ', '\n', '\t', '(', ')', '{']).unwrap_or(after.len());
            if end != 0 || !after.starts_with('{') {
                let op = format_ident!("{}", format!("{:?}", command(&after[..end])?));
                out.push(quote!(P::Open(Op::#op)));
            }
            input = &after[end..];
        } else if let Some(after) = input.strip_prefix(')') {
            out.push(quote!(P::End));
            input = after;
        } else {
            let end = input.find([' ', '\r', '\t', '\n', '(', ')']).unwrap_or(input.len());
            let word = &input[..end];
            let word = if let Some((kind, val)) =
                word.split_once("=").filter(|(k, _)| matches!(*k, "offset" | "align"))
            {
                out.push(quote!(P::word(#kind)));
                val
            } else {
                word
            };
            input = &input[end..];
            if word == "unreachable" {
                out.push(quote!(P::Open(Op::Unreachable), P::End));
            } else if word.starts_with("i64.") && word == text {
                let op = format_ident!("{}", format!("{:?}", command(word)?));
                out.push(quote!(P::Open(Op::#op)));
            } else if formatted && word.contains('{') {
                let mut rest = word;
                let mut adjacent = false;
                while let Some((lead, tail)) = rest.split_once('{') {
                    let (key, after) = tail.split_once('}')?;
                    if key.contains(':') {
                        return None;
                    }
                    let i = hole(key);
                    if !lead.is_empty() {
                        if adjacent {
                            out.push(quote!(P::Join));
                        }
                        out.push(quote!(P::word(#lead), P::Join));
                    }
                    out.push(quote!(P::Arg(#i)));
                    adjacent = true;
                    rest = after;
                }
                if !rest.is_empty() {
                    out.push(quote!(P::Join,P::word(#rest)));
                }
            } else if let Ok(n) = word.parse::<i64>().or_else(|_| {
                u64::from_str_radix(
                    word.strip_prefix("0x").unwrap_or(word),
                    if word.starts_with("0x") { 16 } else { 10 },
                )
                .map(|n| n as i64)
            }) {
                out.push(quote!(P::Number(#n)));
            } else {
                out.push(quote!(P::word(#word)));
            }
        }
    }
    if n > args.len() {
        return None;
    }
    Some(quote!({
        use crate::wasm_commands::{Part as P, Op};
        static PARTS: &[P] = &[#(#out),*];
        crate::wasm_commands::Code::build(PARTS, &[#(&(#args)),*])
    }))
}
fn string(token: &TokenTree) -> Option<LitStr> {
    if let TokenTree::Literal(_) = token {
        syn::parse2::<LitStr>(token.clone().into()).ok()
    } else {
        None
    }
}

fn rewrite(input: TokenStream) -> TokenStream {
    let mut tokens = input.into_iter().peekable();
    let mut out = TokenStream::new();
    while let Some(token) = tokens.next() {
        if let TokenTree::Ident(id) = &token {
            let name = id.to_string();
            if matches!(name.as_str(), "format" | "write" | "writeln" | "include_str")
                && matches!(tokens.peek(), Some(TokenTree::Punct(p)) if p.as_char() == '!')
            {
                let bang = tokens.next().unwrap();
                let Some(TokenTree::Group(group)) = tokens.next() else {
                    panic!("expected macro body")
                };
                let args: Vec<_> = group.stream().into_iter().collect();
                let at = if name.starts_with("write") {
                    args.iter()
                        .position(|tok| matches!(tok,TokenTree::Punct(p) if p.as_char()==','))
                        .map(|i| i + 1)
                } else {
                    Some(0)
                };
                if let Some((i, lit)) = at.and_then(|i| Some((i, string(args.get(i)?)?))) {
                    let value = lit.value();
                    if name == "include_str" && value.ends_with(".wat") {
                        let path = lit
                            .span()
                            .unwrap()
                            .local_file()
                            .expect("include_str! requires a source path")
                            .with_file_name(&value);
                        let source = std::fs::read_to_string(&path).unwrap();
                        let code = compile(&source, TokenStream::new(), false)
                            .unwrap_or_else(|| panic!("unsupported template {value}"));
                        out.extend(quote!({const _: &str = include_str!(#lit); #code}));
                        continue;
                    }
                    let prefix: TokenStream = args[..i].iter().cloned().collect();
                    let suffix = rewrite(args[i + 1..].iter().cloned().collect());
                    let value = if name == "writeln" { format!("{value}\n") } else { value };
                    if let Some(code) = compile(&value, suffix.clone(), true) {
                        if i == 0 {
                            out.extend(code);
                        } else {
                            let dst: TokenStream = args[..i - 1].iter().cloned().collect();
                            out.extend(quote!((#dst).append_code(#code)));
                        }
                    } else {
                        out.extend(quote!(#id!(#prefix #lit #suffix)));
                    }
                    continue;
                }
                out.extend([token, bang, TokenTree::Group(group)]);
                continue;
            }
        }
        if let Some(lit) = string(&token) {
            if let Some(code) = compile(&lit.value(), TokenStream::new(), false) {
                out.extend(code);
                continue;
            }
        }
        if let TokenTree::Group(group) = token {
            let mut new = Group::new(group.delimiter(), rewrite(group.stream()));
            new.set_span(group.span());
            out.extend([TokenTree::Group(new)]);
        } else {
            out.extend([token]);
        }
    }
    out
}

#[proc_macro_attribute]
pub fn lower(_: proc_macro::TokenStream, input: proc_macro::TokenStream) -> proc_macro::TokenStream {
    rewrite(input.into()).into()
}
