//! Bounded automata for captureless Ruby Regexp matching.
use crate::regexp_binary_atoms::{atom, contains, Language, Mask};
use crate::regexp_syntax::{take, trivia};
use std::collections::HashMap;
type StateSet = u128;

#[derive(Clone, Copy)]
enum Edge {
    Epsilon,
    Eof,
    Bytes(Mask),
}

type Graph = Vec<Vec<(u8, Edge)>>;

pub(crate) struct Dfa {
    pub(crate) table: Vec<u8>,
    pub(crate) states: u8,
    pub(crate) columns: u16,
}

enum Node {
    Bytes(Mask),
    Eof,
    Group(Vec<Vec<Node>>),
    Repeat {
        body: Box<Node>,
        minimum: u8,
        maximum: Option<u8>,
    },
}

fn sequence(source: &mut &[u8], depth: u8, language: Language) -> Option<Vec<Node>> {
    if depth >= 32 {
        return None;
    }
    let mut nodes = Vec::new();
    loop {
        trivia(source, false)?;
        if source.first().is_none_or(|b| matches!(b, b'|' | b')')) {
            break;
        }
        let body = if take(source, b"(?:") {
            let mut branches = vec![sequence(source, depth + 1, language)?];
            while take(source, b"|") {
                branches.push(sequence(source, depth + 1, language)?);
            }
            if !take(source, b")") {
                return None;
            }
            Node::Group(branches)
        } else if matches!(language, Language::Dfa) && take(source, br"\z") {
            nodes.push(Node::Eof);
            continue;
        } else {
            Node::Bytes(atom(source, language)?)
        };
        trivia(source, false)?;
        let repetition = if take(source, b"*") {
            Some((0, None, false))
        } else if take(source, b"+") {
            Some((1, None, false))
        } else if take(source, b"?") {
            Some((0, Some(1), false))
        } else if take(source, b"{") {
            Some(bounds(source)?)
        } else {
            None
        };
        if let Some((minimum, maximum, exact)) = repetition {
            if matches!(language, Language::Text) && maximum.is_none() {
                return None;
            }
            trivia(source, false)?;
            let optional = take(source, b"?") && exact;
            let repeated = Node::Repeat {
                body: Box::new(body),
                minimum,
                maximum,
            };
            nodes.push(if optional {
                // Ruby reads {n}? as an optional group of exactly n repetitions.
                Node::Repeat {
                    body: Box::new(repeated),
                    minimum: 0,
                    maximum: Some(1),
                }
            } else {
                repeated
            });
        } else {
            nodes.push(body);
        }
    }
    Some(nodes)
}

// Only a mandatory first atom of a single, start-anchored sequence can
// rule out a match without inspecting the rest of the subject.
pub(crate) fn rejects_initial(source: &[u8], flags: i64, byte: u8) -> bool {
    if flags & !33 != 0 || !byte.is_ascii() || !source.is_ascii() || source.len() > 512 {
        return false;
    }
    let Some(mut rest) = source.strip_prefix(br"\A") else { return false };
    let Some(nodes) = sequence(&mut rest, 0, Language::TextRun) else { return false };
    if !rest.is_empty() {
        return false;
    }
    let Some(Node::Bytes(mask)) = nodes.first() else { return false };
    !contains(mask, byte) && (flags & 1 == 0
        || !contains(mask, byte.to_ascii_lowercase()) && !contains(mask, byte.to_ascii_uppercase()))
}

fn number(source: &mut &[u8]) -> Option<Option<u8>> {
    let mut result = None;
    while let Some((&digit @ b'0'..=b'9', rest)) = source.split_first() {
        let value = result.unwrap_or(0) * 10 + digit - b'0';
        if value > 8 {
            return None;
        }
        result = Some(value);
        *source = rest;
    }
    Some(result)
}

fn bounds(source: &mut &[u8]) -> Option<(u8, Option<u8>, bool)> {
    let minimum = number(source)?;
    let exact = !take(source, b",");
    let (minimum, maximum) = if !exact {
        let maximum = number(source)?;
        (minimum.or(maximum.map(|_| 0))?, maximum)
    } else {
        let minimum = minimum?;
        (minimum, Some(minimum))
    };
    (take(source, b"}") && maximum.is_none_or(|max| minimum <= max))
        .then_some((minimum, maximum, exact))
}

fn state(graph: &mut Graph) -> Option<u8> {
    if graph.len() == 128 {
        return None;
    }
    let id = graph.len() as u8;
    graph.push(Vec::new());
    Some(id)
}

fn edge(graph: &mut Graph, from: u8, to: u8, kind: Edge) {
    graph[usize::from(from)].push((to, kind));
}

fn emit_sequence(graph: &mut Graph, nodes: &[Node], mut from: u8, to: u8) -> Option<()> {
    for node in nodes {
        let next = state(graph)?;
        emit(graph, node, from, next)?;
        from = next;
    }
    edge(graph, from, to, Edge::Epsilon);
    Some(())
}

fn emit(graph: &mut Graph, node: &Node, mut from: u8, to: u8) -> Option<()> {
    match node {
        Node::Bytes(mask) => edge(graph, from, to, Edge::Bytes(*mask)),
        Node::Eof => edge(graph, from, to, Edge::Eof),
        Node::Group(branches) => {
            for branch in branches {
                let start = state(graph)?;
                edge(graph, from, start, Edge::Epsilon);
                emit_sequence(graph, branch, start, to)?;
            }
        }
        Node::Repeat {
            body,
            minimum,
            maximum,
        } => {
            for _ in 0..*minimum {
                let next = state(graph)?;
                emit(graph, body, from, next)?;
                from = next;
            }
            if let Some(maximum) = maximum {
                for _ in *minimum..*maximum {
                    edge(graph, from, to, Edge::Epsilon);
                    let next = state(graph)?;
                    emit(graph, body, from, next)?;
                    from = next;
                }
                edge(graph, from, to, Edge::Epsilon);
            } else {
                edge(graph, from, to, Edge::Epsilon);
                let next = state(graph)?;
                emit(graph, body, from, next)?;
                edge(graph, next, from, Edge::Epsilon);
            }
        }
    }
    Some(())
}

fn members(mut states: StateSet) -> impl Iterator<Item = usize> {
    std::iter::from_fn(move || {
        if states == 0 {
            return None;
        }
        let state = states.trailing_zeros() as usize;
        states &= states - 1;
        Some(state)
    })
}

fn closure(graph: &Graph, mut states: StateSet, eof: bool) -> StateSet {
    let mut todo = states;
    while let Some(state) = members(todo).next() {
        todo &= todo - 1;
        for &(target, edge) in &graph[state] {
            if matches!(edge, Edge::Epsilon) || eof && matches!(edge, Edge::Eof) {
                let bit = 1 << target;
                if states & bit == 0 {
                    todo |= bit;
                    states |= bit;
                }
            }
        }
    }
    states
}

pub(crate) fn compile(source: &[u8], flags: i64) -> Option<Dfa> {
    if !matches!(flags, 0 | 32) || !source.is_ascii() || source.len() > 512 {
        return None;
    }
    let mut source = source.strip_prefix(br"\A")?.strip_suffix(br"\z")?;
    let nodes = sequence(&mut source, 0, Language::Dfa)?;
    if !source.is_empty() {
        return None;
    }
    let mut graph = Vec::new();
    let begin = state(&mut graph)?;
    let end = state(&mut graph)?;
    emit_sequence(&mut graph, &nodes, begin, end)?;
    determinize(&graph, begin, end, false)
}

pub(crate) enum Text {
    Literal(Vec<u8>),
    Search(Dfa),
}

pub(crate) fn compile_text(mut source: &[u8], flags: i64) -> Option<Text> {
    if flags != 0 || !source.is_ascii() || source.len() > 256 {
        return None;
    }
    let mut branches = vec![sequence(&mut source, 0, Language::Text)?];
    while take(&mut source, b"|") {
        branches.push(sequence(&mut source, 0, Language::Text)?);
    }
    if !source.is_empty() {
        return None;
    }
    if let [nodes] = branches.as_slice() {
        let literal = nodes.iter().map(|node| {
            let Node::Bytes(bytes) = node else { return None };
            let mut accepted = (0..128u8).filter(|&byte| contains(bytes, byte));
            let byte = accepted.next()?;
            accepted.next().is_none().then_some(byte)
        }).collect::<Option<Vec<_>>>();
        if let Some(literal) = literal.filter(|literal| !literal.is_empty()) {
            return Some(Text::Literal(literal));
        }
    }
    let mut graph = Vec::new();
    let begin = state(&mut graph)?;
    let end = state(&mut graph)?;
    emit(&mut graph, &Node::Group(branches), begin, end)?;
    determinize(&graph, begin, end, true).map(Text::Search)
}

fn determinize(graph: &Graph, begin: u8, end: u8, search: bool) -> Option<Dfa> {
    let masks = graph
        .iter()
        .flatten()
        .filter_map(|(_, edge)| {
            if let Edge::Bytes(mask) = edge {
                Some(mask)
            } else {
                None
            }
        })
        .collect::<Vec<_>>();
    let mut map = Vec::with_capacity(256);
    let mut columns = Vec::new();
    let mut classes = HashMap::new();
    for byte in 0..=255u8 {
        let key = masks
            .iter()
            .map(|mask| contains(mask, byte))
            .collect::<Vec<_>>();
        let column = *classes.entry(key).or_insert_with(|| {
            let column = columns.len() as u8;
            columns.push(byte);
            column
        });
        map.push(column);
    }
    let root = closure(graph, 1 << begin, false);
    if search && root & (1 << end) != 0 {
        return None;
    }
    let mut states = vec![root];
    let mut indices = HashMap::from([(root, 0)]);
    let mut accept = Vec::new();
    let mut transitions = Vec::new();
    while accept.len() < states.len() {
        let current = states[accept.len()];
        accept.push(u8::from(closure(graph, current, !search) & (1 << end) != 0));
        for &byte in &columns {
            let mut next = 0;
            for state in members(current) {
                for &(target, edge) in &graph[state] {
                    if matches!(edge, Edge::Bytes(mask) if contains(&mask, byte)) {
                        next |= 1 << target;
                    }
                }
            }
            // Search permits a fresh match after every byte.
            let next = closure(graph, next | if search { root } else { 0 }, false);
            let index = if let Some(&index) = indices.get(&next) {
                index
            } else {
                if states.len() == 128 {
                    return None;
                }
                let index = states.len() as u8;
                states.push(next);
                indices.insert(next, index);
                index
            };
            transitions.push(index);
        }
    }
    map.extend(accept);
    map.extend(transitions);
    Some(Dfa {
        table: map,
        states: states.len() as u8,
        columns: columns.len() as u16,
    })
}

#[cfg(test)]
mod tests {
    use super::rejects_initial;

    #[test]
    fn requires_a_disjoint_mandatory_initial_byte() {
        let pattern = br"\A[a-z][a-z0-9+.\-]*:";
        assert!(rejects_initial(pattern, 1, b'/'));
        assert!(rejects_initial(pattern, 0, b'A'));
        assert!(!rejects_initial(pattern, 1, b'A'));
        assert!(!rejects_initial(pattern, 1, 0xc3));
        assert!(!rejects_initial(br"\A[A-Z]", 1, b'a'));
        for pattern in [
            &br"^a"[..], br"\Aa|/", br"\Aa?/", br"\Aa*/", br"\Aa{0,2}/",
            br"\Aa{1}?/", br"\A(?:a|/)", br"\A(?i:a)", br"\A[^a]",
        ] {
            assert!(!rejects_initial(pattern, 0, b'/'), "{pattern:?}");
        }
    }
}
