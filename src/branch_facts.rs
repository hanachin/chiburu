//! Implications over immutable Rack request fields and encoded String literals.
use crate::{
    expr::{Expr, Expressions, PureOp},
    ids::ExprId,
    machine::Machine,
    value::Value,
};

#[derive(PartialEq, Eq)]
enum Test {
    Present,
    Equal(Vec<u8>),
    Prefix(Vec<u8>),
    Suffix(Vec<u8>),
    Anchored(Anchored),
    Index(i64),
    Ascii,
    Valid,
}

#[derive(PartialEq, Eq)]
enum Anchored {
    Literal { word: Vec<u8>, newline: bool },
    Repeat { prefix: Vec<u8>, mask: [u8; 32], newline: bool, allow_empty: bool },
}

impl Anchored {
    fn prefix(&self) -> &[u8] {
        match self {
            Self::Literal { word, .. } => word,
            Self::Repeat { prefix, .. } => prefix,
        }
    }

    fn matches(&self, input: &[u8]) -> bool {
        let Some(tail) = input.strip_prefix(self.prefix()) else { return false };
        let (tail, newline) = match self {
            Self::Literal { newline, .. } => (tail, *newline),
            Self::Repeat { mask, newline, allow_empty, .. } => {
                let length = tail.iter().take_while(|&&byte| crate::regexp_binary_atoms::contains(mask, byte)).count();
                if length == 0 && !allow_empty { return false; }
                (&tail[length..], *newline)
            }
        };
        tail.is_empty() || newline && tail == b"\n"
    }

    fn includes(&self, other: &Self) -> bool {
        if let Self::Literal { word, newline } = other {
            return self.matches(word) && (!newline || self.matches(&[word.as_slice(), b"\n"].concat()));
        }
        let Self::Repeat { prefix, mask, newline, allow_empty } = self else { return false };
        let Self::Repeat { prefix: from, mask: accepted, newline: from_newline, allow_empty: from_empty } = other
            else { unreachable!("covered literal") };
        let Some(extra) = from.strip_prefix(prefix.as_slice()) else { return false };
        let contains = |byte| crate::regexp_binary_atoms::contains(mask, byte);
        (*allow_empty || !*from_empty || !extra.is_empty())
            && (!*from_newline || *newline || contains(b'\n'))
            && extra.iter().copied().all(contains)
            && accepted.iter().zip(mask).all(|(left, right)| left & !right == 0)
    }
}

// The finite matcher uses a length-prefixed word table for one alternative.
fn single_word(table: &[u8]) -> Option<Vec<u8>> {
    let [1, 0, 0, 0, a, b, c, d, tail @ ..] = table else { return None };
    (tail.len() == u32::from_le_bytes([*a, *b, *c, *d]) as usize
        && !tail.is_empty() && tail.is_ascii()).then(|| tail.to_vec())
}

fn anchored(arena: &Expressions, value: &Value) -> Option<(ExprId, Test)> {
    let Value::Dynamic { id, .. } = value else { return None };
    let (value, pattern) = match arena.nodes.get(id.0 as usize)? {
        Expr::FiniteMatch { value, table, start: 1, end: end @ (1 | 2), spans: true } => {
            let Value::Bytes(table) = table else { return None };
            (value, Anchored::Literal { word: single_word(table)?, newline: *end == 2 })
        }
        Expr::PrefixCaptureSpans { value, table, newline, allow_empty } => {
            let Value::Bytes(table) = table else { return None };
            let mask = table.get(..32)?.try_into().ok()?;
            let prefix = single_word(table.get(32..)?)?;
            (value, Anchored::Repeat { prefix, mask, newline: *newline, allow_empty: *allow_empty })
        }
        Expr::DotStarSpans { value, prefix, dot_all, final_newline } => {
            let mask = crate::regexp_binary_atoms::mask(|byte| *dot_all || byte != b'\n');
            (value, Anchored::Repeat { prefix: prefix.clone(), mask, newline: *final_newline, allow_empty: true })
        }
        _ => return None,
    };
    if arena.mutable_string_content(value) || arena.may_alias_retagged_string(value) {
        return None;
    }
    Some((field(arena, value)?, Test::Anchored(pattern)))
}

// A wire list has immutable length. Its element schema can prove that an
// index returns nil only when it lies outside the list.
fn list_index(arena: &Expressions, value: &Value, tests_truth: bool) -> Option<(ExprId, Test)> {
    use crate::{expr::Types, host::{Scalar, value_type}};
    let Value::Dynamic { id, .. } = value else { return None };
    let Expr::Apply { op: PureOp::ArrayAt, args } = arena.nodes.get(id.0 as usize)? else { return None };
    let [array @ Value::Dynamic { id, types: Types::ARRAY }, index] = args.as_slice() else { return None };
    let index = index.small().ok().filter(|&index| index >= 0)?;
    if arena.heap_regions(array).is_some() { return None; }
    let (Expr::WireField { kind, .. } | Expr::HostSlot { kind, .. }) = arena.nodes.get(id.0 as usize)? else { return None };
    let Scalar::List(element) = kind else { return None };
    let types = value_type(element);
    if types.contains(Types::NIL) || tests_truth && types.contains(Types::BOOL) { return None; }
    Some((*id, Test::Index(index)))
}

pub(crate) fn field(arena: &Expressions, value: &Value) -> Option<ExprId> {
    let Value::Dynamic { id, .. } = value else {
        return None;
    };
    match arena.nodes.get(id.0 as usize)? {
        Expr::Field(_) => Some(*id),
        // An ordered observation of the field's String pointer still
        // refers to that same request value. Copies have a new identity.
        Expr::Encoded { value, .. } | Expr::Snapshot { value, .. } => field(arena, value),
        _ => None,
    }
}

// The boolean result is false for an inverted atom such as IsNil.
fn atom(arena: &Expressions, value: &Value) -> Option<(ExprId, Test, bool)> {
    let Value::Dynamic { id, .. } = value else {
        return None;
    };
    let Expr::Apply { op, args } = arena.nodes.get(id.0 as usize)? else {
        return None;
    };
    match (op, args.as_slice()) {
        (PureOp::Not, [arg]) => {
            let (field, test, sign) = atom(arena, arg)?;
            Some((field, test, !sign))
        }
        (PureOp::Truth | PureOp::IsNil, [arg]) => {
            let truth = *op == PureOp::Truth;
            let (id, test) = anchored(arena, arg).or_else(|| list_index(arena, arg, truth))
                .or_else(|| Some((field(arena, arg)?, Test::Present)))?;
            Some((id, test, truth))
        }
        (PureOp::AsciiOnly | PureOp::ValidEncoding, [arg]) => {
            // ValidEncoding depends on the exact encoding tag, so only use
            // its implication from a known ASCII value.
            Some((
                field(arena, arg)?,
                if *op == PureOp::AsciiOnly {
                    Test::Ascii
                } else {
                    Test::Valid
                },
                true,
            ))
        }
        (PureOp::Equal | PureOp::StartsWith | PureOp::EndsWith, [lhs, rhs]) => {
            let (arg, literal) = if *op == PureOp::Equal && field(arena, lhs).is_none() {
                (rhs, lhs)
            } else {
                (lhs, rhs)
            };
            let id = field(arena, arg)?;
            if *op == PureOp::Equal && *literal == Value::Nil {
                return Some((id, Test::Present, false));
            }
            let (bytes, encoding) = arena.literal_content(literal)?;
            // Non-ASCII comparison is a fact about the underlying bytes only
            // when both String headers use the same known encoding.
            if !bytes.is_ascii() && arena.encoding(arg) != Some(encoding) {
                return None;
            }
            let test = match op {
                PureOp::Equal => Test::Equal(bytes),
                PureOp::StartsWith => Test::Prefix(bytes),
                _ => Test::Suffix(bytes),
            };
            Some((id, test, true))
        }
        _ => None,
    }
}

fn implies(fact: &Test, truth: bool, query: &Test) -> Option<bool> {
    if fact == query && !matches!(fact, Test::Valid) {
        return Some(truth);
    }
    if let (Test::Index(previous), Test::Index(next)) = (fact, query) {
        return (if truth { next <= previous } else { next >= previous }).then_some(truth);
    }
    if !truth {
        if let (Test::Anchored(pattern), Test::Equal(input)) = (fact, query) {
            return pattern.matches(input).then_some(false);
        }
        if let (Test::Anchored(pattern), Test::Anchored(other)) = (fact, query) {
            return pattern.includes(other).then_some(false);
        }
        // Presence is required for String comparisons. Ascii and validity
        // probes are only meaningful after the receiver was refined to String.
        return (matches!(fact, Test::Present)
            && matches!(query, Test::Equal(_) | Test::Prefix(_) | Test::Suffix(_)))
        .then_some(false);
    }
    let result = match (fact, query) {
        (Test::Equal(_) | Test::Prefix(_) | Test::Suffix(_) | Test::Anchored(_), Test::Present) => true,
        (Test::Equal(bytes), Test::Ascii) => bytes.is_ascii(),
        (Test::Equal(bytes), Test::Valid) if bytes.is_ascii() => true,
        (Test::Equal(input), Test::Anchored(pattern)) => pattern.matches(input),
        (Test::Prefix(prefix), Test::Anchored(pattern))
            if !prefix.starts_with(pattern.prefix()) && !pattern.prefix().starts_with(prefix) => false,
        (Test::Anchored(pattern), Test::Equal(input)) if !pattern.matches(input) => false,
        (Test::Anchored(Anchored::Literal { word, newline: false }), Test::Equal(input)) => word == input,
        (Test::Anchored(pattern), Test::Prefix(prefix)) if pattern.prefix().starts_with(prefix) => true,
        (Test::Anchored(pattern), Test::Prefix(prefix))
            if !prefix.starts_with(pattern.prefix()) => false,
        (Test::Anchored(left), Test::Anchored(right)) if right.includes(left) => true,
        (Test::Anchored(left), Test::Anchored(right))
            if !left.prefix().starts_with(right.prefix()) && !right.prefix().starts_with(left.prefix()) => false,
        (Test::Equal(a), Test::Equal(b)) => a == b,
        (Test::Equal(a), Test::Prefix(b)) => a.starts_with(b),
        (Test::Equal(a), Test::Suffix(b)) => a.ends_with(b),
        (Test::Prefix(a), Test::Equal(b)) if !b.starts_with(a) => false,
        (Test::Suffix(a), Test::Equal(b)) if !b.ends_with(a) => false,
        (Test::Prefix(a), Test::Prefix(b)) if a.starts_with(b) => true,
        (Test::Prefix(a), Test::Prefix(b)) if !b.starts_with(a) => false,
        (Test::Suffix(a), Test::Suffix(b)) if a.ends_with(b) => true,
        (Test::Suffix(a), Test::Suffix(b)) if !b.ends_with(a) => false,
        _ => return None,
    };
    Some(result)
}

fn selection_truth(m: &Machine, arena: &Expressions, test: &Value, fuel: &mut usize) -> Option<bool> {
    if *fuel == 0 {
        return None;
    }
    *fuel -= 1;
    if let Some(truth) = m.resolve(test).truth_known() {
        return Some(truth);
    }
    let Value::Dynamic { id, .. } = test else { return None };
    if let Expr::NativeErrorIn { status, accepted } = &arena.nodes[id.0 as usize] {
        return native_status_truth(m, arena, status, accepted);
    }
    if let Expr::Select { test: guard, yes, no } = &arena.nodes[id.0 as usize] {
        return match selection_truth(m, arena, guard, fuel) {
            Some(true) => selection_truth(m, arena, yes, fuel),
            Some(false) => selection_truth(m, arena, no, fuel),
            None => {
                let left = selection_truth(m, arena, yes, fuel)?;
                (selection_truth(m, arena, no, fuel) == Some(left)).then_some(left)
            }
        };
    }
    None
}

fn native_status_truth(m: &Machine, arena: &Expressions, status: &Value, accepted: &[u32]) -> Option<bool> {
    if let Ok(code) = m.resolve(status).small() {
        return Some(u32::try_from(code).is_ok_and(|code| accepted.contains(&code)));
    }
    let guards = m.state.assumptions.iter().filter_map(|(test, truth)| {
        let (Value::Dynamic { id, .. }, Value::Bool(truth)) = (test, truth) else { return None };
        match &arena.nodes[id.0 as usize] {
            Expr::NativeErrorIn { status: tested, accepted } if tested == status => Some((accepted, *truth)),
            _ => None,
        }
    }).collect::<Vec<_>>();
    if let Some((possible, _)) = guards.iter().find(|(_, truth)| *truth) {
        let mut distinct = possible.iter().filter(|code| guards.iter().all(|(codes, truth)| {
            codes.contains(code) == *truth
        })).map(|code| accepted.contains(code));
        let first = distinct.next()?;
        return distinct.all(|outcome| outcome == first).then_some(first);
    }
    accepted.iter().all(|code| guards.iter().any(|(codes, _)| codes.contains(code))).then_some(false)
}

/// Recover the literal spelling only at an operation that needs it.
/// Replacing the value in the whole branch would lose ordered lookups
/// when a continuation joins the result with a literal default.
pub(crate) fn symbol(m: &Machine, key: &Value) -> Option<std::rc::Rc<str>> {
    if let Value::Symbol(name) = key { return Some(name.clone()); }
    symbol_proof(m, key).map(|(_, _, name)| name)
}

/// Predicates erase the refined type tags of their operands. The expression
/// identity and the literal are sufficient to interpret the comparison.
pub(crate) fn symbol_guard<'a>(arena: &'a Expressions, test: &Value, mut truth: bool)
    -> Option<(&'a Value, &'a std::rc::Rc<str>, bool)>
{
    let mut node = arena.ordered_result(test)?;
    while let Expr::Apply { op: PureOp::Not, args } = node {
        truth = !truth;
        node = arena.ordered_result(args.first()?)?;
    }
    let Expr::Apply { op: PureOp::Equal, args } = node else { return None };
    let ([key, Value::Symbol(name)] | [Value::Symbol(name), key]) = args.as_slice() else { return None };
    Some((key, name, truth))
}

pub(crate) fn symbol_proof<'a>(m: &'a Machine, key: &Value) -> Option<(&'a Value, bool, std::rc::Rc<str>)> {
    let Value::Dynamic { id: key, types: crate::expr::Types::SYMBOL } = key else { return None };
    let arena = m.expressions.borrow();
    m.state.assumptions.iter().find_map(|(test, truth)| {
        let Value::Bool(truth) = truth else { return None };
        let (Value::Dynamic { id, .. }, name, true) = symbol_guard(&arena, test, *truth)? else { return None };
        (id == key).then(|| (test, *truth, name.clone()))
    })
}

/// Local and projected Hash operations can both use a checked Symbol
/// without changing the value of the caller's register. Split the send
/// before performing the first write, never midway through a merge.
pub(crate) fn checked_symbol(m: &Machine, key: &Value) -> Result<Option<std::rc::Rc<str>>, crate::builtins::Failure> {
    if let Some(name) = symbol(m, key) { return Ok(Some(name)); }
    let Some(choices) = symbol_choices(m, key) else { return Ok(None) };
    if choices.len() > 1 { return Err(crate::builtins::Failure::Refine(choices[0].0.clone())); }
    Ok(Some(choices[0].1.clone()))
}

// An affirmative membership test is a disjunction of equalities.
// Reuse it only when every arm tests this same operand and the final arm
// is itself an equality. A fallback of true proves no finite domain.
pub(crate) fn symbol_choices(m: &Machine, key: &Value) -> Option<Vec<(Value, std::rc::Rc<str>)>> {
    use crate::expr::Types;
    if !matches!(key, Value::Dynamic { types: Types::SYMBOL, .. }) { return None; }
    name_choices(m, key)
}

pub(crate) fn name_choices(m: &Machine, key: &Value) -> Option<Vec<(Value, std::rc::Rc<str>)>> {
    use crate::expr::Types;
    let Value::Dynamic { id: key_id, types } = key else { return None };
    let arena = m.expressions.borrow();
    if arena.mutable_string_content(key) { return None; }
    m.state.assumptions.iter().filter_map(|(fact, truth)| {
        if *truth != Value::Bool(true) { return None; }
        let mut next = fact;
        let mut values = Vec::new();
        loop {
            let (test, tail) = match arena.ordered_result(next)? {
                Expr::Select { test, yes: Value::Bool(true), no } => (test.as_ref(), Some(no)),
                Expr::Apply { op: PureOp::Equal, .. } => (next, None),
                _ => return None,
            };
            let Expr::Apply { op: PureOp::Equal, args } = arena.ordered_result(test)? else { return None; };
            let literal = match args.as_slice() {
                [Value::Dynamic { id, .. }, other] | [other, Value::Dynamic { id, .. }]
                    if id == key_id => other,
                _ => return None,
            };
            let name = match (*types, literal) {
                (Types::SYMBOL, Value::Symbol(name)) => name.clone(),
                (Types::BYTES, Value::Bytes(bytes)) =>
                    std::rc::Rc::from(std::str::from_utf8(bytes).ok()?),
                _ => return None,
            };
            match m.resolve(test) {
                Value::Bool(false) => {}
                Value::Bool(true) => return Some(vec![(test.clone(), name)]),
                _ => values.push((test.clone(), name)),
            }
            let Some(tail) = tail else { break };
            next = tail;
        }
        (!values.is_empty()).then_some(values)
    }).min_by_key(Vec::len)
}

pub(crate) fn known(m: &Machine, test: &Value) -> Option<bool> {
    let arena = m.expressions.borrow();
    if let Some(truth) = selection_truth(m, &arena, test, &mut 16) {
        return Some(truth);
    }
    field_implication(m, &arena, test)
}

/// Ask before taking an ordered Boolean snapshot. Its value remains valid after
/// later mutations, while the field assumptions used here may be invalidated.
pub(crate) fn field_implication(m: &Machine, arena: &Expressions, test: &Value) -> Option<bool> {
    let (field, query, sign) = atom(arena, test)?;
    let mut result = None;
    for (value, truth) in m.state.assumptions.iter() {
        let Value::Bool(truth) = truth else { continue };
        let Some((id, fact, fact_sign)) = atom(arena, value) else {
            continue;
        };
        if id != field {
            continue;
        }
        if let Some(implied) = implies(&fact, *truth == fact_sign, &query) {
            let implied = implied == sign;
            // Remain deterministic even if an already unreachable branch
            // contains conflicting inherited assumptions.
            if result.is_some_and(|old| old != implied) {
                return None;
            }
            result = Some(implied);
        }
    }
    result
}

/// Source of an ASCII fact may be a substring or a private copy of the field.
/// Expression IDs retain the original bytes even after aliases are updated.
pub(crate) fn ascii_observation(id: ExprId) -> Value {
    Value::Record("observed-ascii".into(), vec![Value::Dynamic { id, types: crate::expr::Types::BYTES }].into())
}

// A positive lookup constrains the bytes at that read. A String write
// kills this association, but cannot change an already interned Symbol.
pub(crate) const MEMBERSHIP: &str = "observed-membership";

fn observation(kind: &str, id: ExprId) -> Value {
    Value::Record(kind.into(), vec![Value::Dynamic { id, types: crate::expr::Types(0) }].into())
}

pub(crate) fn observe_membership(m: &mut Machine, value: &Value, saved: &Value) {
    let arena = m.expressions.borrow();
    let Some(Expr::Apply { op: PureOp::Truth, args }) = arena.ordered_result(value) else { return };
    let [table] = args.as_slice() else { return };
    if let Some(Expr::FiniteStringLookup { key: Value::Dynamic { id, .. }, .. }) = arena.ordered_result(table) {
        m.state.assumptions.insert(observation(MEMBERSHIP, *id), saved.clone());
    }
}

pub(crate) fn interned(m: &mut Machine, string: &Value, symbol: &Value) {
    let (Value::Dynamic { id, .. }, Value::Dynamic { id: result, .. }) = (string, symbol) else { return };
    let Some(guard) = m.state.assumptions.get(&observation(MEMBERSHIP, *id)) else { return };
    if m.state.assumptions.get(guard) == Some(&Value::Bool(true)) {
        m.state.assumptions.insert(observation("interned-membership", *result), guard.clone());
    }
}

pub(crate) fn interned_names(m: &Machine, state: &crate::state::State, value: &Value) -> Option<std::collections::BTreeSet<std::rc::Rc<str>>> {
    let arena = m.expressions.borrow();
    let Value::Dynamic { id, .. } = value else { return None };
    let mut id = id;
    while let Expr::Snapshot { value: Value::Dynamic { id: inner, .. }, .. } = &arena.nodes[id.0 as usize] {
        id = inner;
    }
    let guard = state.assumptions.get(&observation("interned-membership", *id))?;
    let Expr::Apply { op: PureOp::Truth, args } = arena.ordered_result(guard)? else { return None };
    let Expr::FiniteStringLookup { entries, .. } = arena.ordered_result(args.first()?)? else { return None };
    entries.iter().map(|(key, _)| Some(std::rc::Rc::from(std::str::from_utf8(key).ok()?))).collect()
}

pub(crate) fn ascii_content(m: &Machine, value: &Value) -> bool {
    if crate::request_environment::known_ascii(m, value).is_some() { return true; }
    let arena = m.expressions.borrow();
    crate::ascii_outputs::proven(&arena, value, |id| {
        if let Some(saved) = m.state.assumptions.get(&ascii_observation(id)) {
            if m.state.assumptions.get(saved) == Some(&Value::Bool(true)) { return true; }
        }
        let field_id = matches!(arena.nodes[id.0 as usize], Expr::Field(_));
        m.state.assumptions.iter().any(|(test, truth)| {
            let Value::Bool(truth) = truth else { return false };
            if *truth {
                if let Value::Dynamic { id: test_id, .. } = test {
                    if matches!(arena.nodes.get(test_id.0 as usize),
                                Some(Expr::Apply { op: PureOp::AsciiOnly, args })
                                    if matches!(&args[0], Value::Dynamic { id: argument, .. } if *argument == id))
                    {
                        return true;
                    }
                }
            }
            field_id && matches!(atom(&arena, test), Some((field, fact, sign))
                if field == id && implies(&fact, *truth == sign, &Test::Ascii) == Some(true))
        })
    })
}

pub(crate) fn compatible_strings(m: &Machine, left: &Value, right: &Value) -> bool {
    let arena = m.expressions.borrow();
    let left_encoding = arena.non_ascii_encoding(left);
    let right_encoding = arena.non_ascii_encoding(right);
    left_encoding.is_some() && left_encoding == right_encoding
        || ascii_content(m, left)
        || ascii_content(m, right)
}


/// A checked String stays valid through copies and character-boundary views.
/// Expression operands name the checked bytes even if a later write aliases the
/// Ruby String to a new value.
pub(crate) fn valid_content(m: &Machine, arena: &Expressions, value: &Value) -> bool {
    fn proven(m: &Machine, arena: &Expressions, value: &Value, fuel: &mut usize) -> bool {
        if *fuel == 0 {
            return false;
        }
        *fuel -= 1;
        if arena.known_valid(value) {
            return true;
        }
        let Value::Dynamic { id, .. } = value else { return false };
        if m.state.assumptions.iter().any(|(test, outcome)| {
            let (Value::Dynamic { id: test_id, .. }, Value::Bool(true)) = (test, outcome) else {
                return false;
            };
            matches!(arena.nodes.get(test_id.0 as usize),
                Some(Expr::Apply { op: PureOp::ValidEncoding, args })
                    if matches!(args.as_slice(), [Value::Dynamic { id: checked, .. }] if checked == id))
        }) {
            return true;
        }
        // The JS boundary checks Unicode on entry. A later write through
        // an alias invalidates the guarantee, even when it occurs in a callee.
        if m.at_entry() && m.source_loop.is_none() && m.state.string_write_end == 0
            && !m.native_admission.borrow().dirty
        {
            match &arena.nodes[id.0 as usize] {
                Expr::TextInput => return true,
                Expr::Snapshot { value, .. } | Expr::Copy { value } =>
                    return proven(m, arena, value, fuel),
                Expr::Apply { op: PureOp::StringDeleteEdge { .. }, args }
                    if arena.known_valid(&args[1]) && arena.encoding(&args[1]) == Some(crate::expr::Encoding::Utf8) =>
                    return proven(m, arena, &args[0], fuel),
                _ => {}
            }
        }
        if arena.mutable_string_content(value) {
            return false;
        }
        match &arena.nodes[id.0 as usize] {
            Expr::Snapshot { value, .. }
            | Expr::Copy { value }
            | Expr::StringRange { value, bytes: false, .. } => proven(m, arena, value, fuel),
            Expr::Apply { op: PureOp::CharSlice | PureOp::Strip | PureOp::LStrip | PureOp::RStrip, args } => {
                proven(m, arena, &args[0], fuel)
            }
            Expr::Select { yes, no, .. } => {
                proven(m, arena, yes, fuel) && proven(m, arena, no, fuel)
            }
            _ => false,
        }
    }

    proven(m, arena, value, &mut 24)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::expr::Types;

    #[test]
    fn an_interned_name_survives_a_write_but_the_observed_string_does_not() {
        let world = crate::world::World::new(serde_json::json!({
            "objects":[], "ireps":[], "classes":{}, "methods":{},
        })).unwrap();
        let mut m = Machine::new(world).unwrap();
        let (key, test) = {
            let mut arena = m.expressions.borrow_mut();
            arena.shared_string_writes = true;
            let key = arena.fresh(Expr::TextInput, Types::BYTES);
            let lookup = arena.fresh(Expr::FiniteStringLookup {
                key: key.clone(), entries: vec![
                    (b"a".to_vec(), Value::text("")), (b"b".to_vec(), Value::text("")),
                ].into(), encoding: Some(crate::expr::Encoding::Utf8),
            }, Types::OPTIONAL_BYTES);
            (key, arena.apply(PureOp::Truth, vec![lookup], Types::BOOL))
        };
        let guard = crate::predicate_values::capture(&mut m, &test).unwrap().map_or(test, |(saved, _)| saved);
        let convert = |m: &mut Machine| {
            let name = m.expressions.borrow_mut().fresh(Expr::Apply {
                op: PureOp::StringSymbol, args: vec![key.clone()],
            }, Types::SYMBOL);
            interned(m, &key, &name);
            name
        };
        let before = convert(&mut m);
        assert!(interned_names(&m, &m.state, &before).is_none());
        m.state.assume(guard.clone(), true);
        let checked = convert(&mut m);
        crate::string_replace::invalidate(&mut m);
        m.state.assume(guard, true);
        let after = convert(&mut m);
        assert!(interned_names(&m, &m.state, &after).is_none());
        assert_eq!(interned_names(&m, &m.state, &checked), Some(["a".into(), "b".into()].into()));
    }

    #[test]
    fn immutable_wire_lists_prove_index_presence_in_order() {
        use crate::host::Scalar;
        let mut arena = Expressions::default();
        for (kind, expected_nil, expected_truth) in [
            (Scalar::Record(vec![]), true, true),
            (Scalar::Bool, true, false),
            (Scalar::Option(Box::new(Scalar::Record(vec![]))), false, false),
        ] {
            let list = arena.fresh(Expr::WireField {
                value: Value::Nil, index: 0, kind: Scalar::List(Box::new(kind)),
            }, Types::ARRAY);
            let item = arena.apply(PureOp::ArrayAt, vec![list, Value::int(0)], Types::HASH.union(Types::NIL));
            assert_eq!(list_index(&arena, &item, false).is_some(), expected_nil);
            assert_eq!(list_index(&arena, &item, true).is_some(), expected_truth);
        }
        assert_eq!(implies(&Test::Index(1), false, &Test::Index(2)), Some(false));
        assert_eq!(implies(&Test::Index(1), false, &Test::Index(0)), None);
        assert_eq!(implies(&Test::Index(1), true, &Test::Index(0)), Some(true));
        assert_eq!(implies(&Test::Index(1), true, &Test::Index(2)), None);
    }

    #[test]
    fn anchored_span_predicates_reuse_literals_and_disjoint_prefixes() {
        let mut arena = Expressions::default();
        let path = arena.fresh(Expr::Field(b"PATH_INFO".to_vec()), Types::BYTES);
        let literal = crate::regexp_finite::parse(br"\A(?-mix:/posts)\Z", 0).unwrap();
        let spans = arena.fresh(Expr::FiniteMatch {
            value: path.clone(), table: Value::Bytes(literal.table().into()),
            start: literal.start, end: literal.end, spans: true,
        }, Types::ARRAY.union(Types::NIL));
        let test = arena.apply(PureOp::IsNil, vec![spans], Types::BOOL);
        let (_, literal, sign) = atom(&arena, &test).unwrap();
        assert!(!sign);
        assert_eq!(implies(&Test::Equal(b"/posts".to_vec()), true, &literal), Some(true));
        assert_eq!(implies(&Test::Equal(b"/posts\n".to_vec()), true, &literal), Some(true));
        assert_eq!(implies(&Test::Equal(b"/posts/".to_vec()), true, &literal), Some(false));
        assert_eq!(implies(&literal, true, &Test::Equal(b"/posts".to_vec())), None);
        assert_eq!(implies(&literal, false, &Test::Equal(b"/posts".to_vec())), Some(false));
        let capture = crate::regexp_prefix_capture::text(br"\A/users/(?<id>[^/]+)\z", 0).unwrap();
        let (table, newline, allow_empty) = capture.table();
        let spans = arena.fresh(Expr::PrefixCaptureSpans { value: path.clone(), table: Value::Bytes(table.into()), newline, allow_empty },
            Types::ARRAY.union(Types::NIL));
        let test = arena.apply(PureOp::Truth, vec![spans], Types::BOOL);
        let (_, capture, sign) = atom(&arena, &test).unwrap();
        assert!(sign);
        assert_eq!(implies(&literal, true, &capture), Some(false));
        assert_eq!(implies(&capture, true, &Test::Prefix(b"/users/".to_vec())), Some(true));
        for (path, matches) in [(b"/users/abc".to_vec(), true), (b"/users/".to_vec(), false), (b"/users/a/b".to_vec(), false)] {
            assert_eq!(implies(&Test::Equal(path), true, &capture), Some(matches));
        }
        let spans = arena.fresh(Expr::DotStarSpans {
            value: path.clone(), prefix: b"/posts".to_vec(), dot_all: false, final_newline: true,
        }, Types::ARRAY.union(Types::NIL));
        let test = arena.apply(PureOp::IsNil, vec![spans], Types::BOOL);
        let (_, wildcard, _) = atom(&arena, &test).unwrap();
        assert_eq!(implies(&literal, true, &wildcard), Some(true));
        assert_eq!(implies(&wildcard, false, &literal), Some(false));
        assert_eq!(implies(&wildcard, true, &capture), Some(false));
        for (dot_all, final_newline, expected) in [(false, true, Some(true)), (false, false, None), (true, false, Some(true))] {
            let spans = arena.fresh(Expr::DotStarSpans {
                value: path.clone(), prefix: vec![], dot_all, final_newline,
            }, Types::ARRAY.union(Types::NIL));
            let test = arena.apply(PureOp::IsNil, vec![spans], Types::BOOL);
            let (_, universal, _) = atom(&arena, &test).unwrap();
            assert_eq!(implies(&wildcard, true, &universal), expected);
            assert_eq!(implies(&universal, false, &wildcard), expected.map(|_| false));
        }
    }
}
