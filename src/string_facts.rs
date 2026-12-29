//! Facts about a Ruby String, independent of its backing store. Each of the
//! three Ruby tags owns three bits (ASCII, other UTF-8, broken UTF-8). Union
//! keeps tag and content correlated, even across a control-flow merge.
//! These are demand queries, never part of a method specialization key.
use crate::{
    expr::{Encoding, Expr, Expressions, PureOp},
    ids::ExprId,
    value::Value,
};
use std::collections::HashMap;

const ASCII: u16 = 1;
const MULTI: u16 = 2;
const BROKEN: u16 = 4;
const UTF8: u16 = ASCII | MULTI;
const ANY: u16 = UTF8 | BROKEN;
const TAGS: [Encoding; 3] = [Encoding::Utf8, Encoding::Binary, Encoding::Ascii];

// The encoding discriminants are 0, 4 and 8. Leave one bit free per row.
const fn row(tag: Encoding, bytes: u16) -> u16 {
    bytes << tag as u16
}
const RUBY_VALID: u16 =
    row(Encoding::Utf8, UTF8) | row(Encoding::Binary, ANY) | row(Encoding::Ascii, ASCII);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct StringFacts(u16);

impl StringFacts {
    fn new(tag: Option<Encoding>, bytes: u16) -> Self {
        Self(match tag {
            Some(tag) => row(tag, bytes),
            None => bytes * 0x111,
        })
    }

    fn constant(value: &Value) -> Self {
        match value {
            Value::Bytes(bytes) => Self::literal(Encoding::Utf8, bytes),
            _ => Self::new(None, ANY),
        }
    }

    fn literal(tag: Encoding, bytes: &[u8]) -> Self {
        let content = if bytes.is_ascii() {
            ASCII
        } else if std::str::from_utf8(bytes).is_ok() {
            MULTI
        } else {
            BROKEN
        };
        Self(row(tag, content))
    }

    fn bytes(self) -> u16 {
        (self.0 | self.0 >> 4 | self.0 >> 8) & ANY
    }

    fn retag(self, tag: Option<Encoding>) -> Self {
        Self::new(tag, self.bytes())
    }

    fn valid_only(self) -> Self {
        Self(self.0 & RUBY_VALID)
    }

    pub(crate) fn ruby_valid(self) -> bool {
        self.0 & !RUBY_VALID == 0
    }

    pub(crate) fn utf8(self) -> bool {
        self.bytes() & BROKEN == 0
    }

    pub(crate) fn ascii(self) -> bool {
        self.bytes() == ASCII
    }

    pub(crate) fn non_ascii_tag(self) -> Option<Encoding> {
        let mut tags = TAGS.into_iter().filter(|&tag| self.0 & row(tag, MULTI | BROKEN) != 0);
        let first = tags.next()?;
        tags.next().is_none().then_some(first)
    }

    pub(crate) fn single_byte(self) -> bool {
        // US-ASCII and ASCII-8BIT both count bytes, even if US-ASCII
        // considers some of those bytes invalid.
        self.0 & row(Encoding::Utf8, MULTI | BROKEN) == 0
    }

    pub(crate) fn counts_utf8(self) -> bool {
        self.utf8() && self.0 & (row(Encoding::Binary, MULTI) | row(Encoding::Ascii, MULTI)) == 0
    }

    fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    fn concat(self, rhs: Self) -> Self {
        // The runtime selects the left tag for an ASCII suffix, otherwise
        // the right tag. Compatibility errors are checked separately.
        let left = self.bytes();
        let mut out = if rhs.bytes() & ASCII != 0 { self.0 } else { 0 };
        for tag in TAGS {
            let right = (rhs.0 >> tag as u16) & (MULTI | BROKEN);
            if right == 0 {
                continue;
            }
            let mut result = if left & UTF8 != 0 { right } else { 0 };
            if left & BROKEN != 0 {
                // Two fragments can complete a code point at the join.
                result |= BROKEN;
                if right & BROKEN != 0 {
                    result |= MULTI;
                }
            }
            out |= row(tag, result);
        }
        Self(out)
    }

    fn transform(self, mode: Transform) -> Self {
        let mut out = 0;
        for tag in TAGS {
            let input = (self.0 >> tag as u16) & ANY;
            if input == 0 { continue; }
            // A slice can remove the last non-ASCII character. Cutting a
            // binary "character" is a byte cut, even on UTF-8 input.
            let boundary = match mode {
                Transform::Bytes => false,
                Transform::Characters => tag == Encoding::Utf8,
                Transform::PreserveUtf8 => true,
            };
            let bytes = if input == ASCII { ASCII }
                else if boundary && input & BROKEN == 0 { UTF8 }
                else { ANY };
            out |= row(tag, bytes);
        }
        Self(out)
    }
}

#[derive(Clone, Copy)]
enum Transform { Bytes, Characters, PreserveUtf8 }

impl Expressions {
    /// Cache within one query only. In particular a later discovery of a
    /// shared write or retag must invalidate all earlier proofs. Explicit
    /// postorder traversal also handles long chains of interpolations.
    pub(crate) fn string_facts(&self, value: &Value) -> StringFacts {
        let mut cache = HashMap::<ExprId, StringFacts>::new();
        let mut pending = Vec::new();
        let mut current = value;
        loop {
            let mut missing = None;
            let facts = self.infer_string(current, |child| {
                let Value::Dynamic { id, .. } = child else {
                    return Some(StringFacts::constant(child));
                };
                let result = cache.get(id).copied();
                if result.is_none() { missing = Some(child); }
                result
            });
            if let Some(facts) = facts {
                let Some(parent) = pending.pop() else { return facts };
                let Value::Dynamic { id, .. } = current else { unreachable!() };
                cache.insert(*id, facts);
                current = parent;
            } else {
                pending.push(current);
                current = missing.expect("unresolved String input");
            }
        }
    }

    fn ascii_when_true(&self, test: &Value, value: &Value) -> bool {
        let Value::Dynamic { id, .. } = test else { return false };
        let Expr::Apply { op: PureOp::AsciiOnly, args } = &self.nodes[id.0 as usize] else { return false };
        let [Value::Dynamic { id: checked, .. }] = args.as_slice() else { return false };
        crate::ascii_outputs::proven(self, value, |id| id == *checked)
    }

    fn infer_string<'a>(
        &'a self,
        current: &'a Value,
        mut input: impl FnMut(&'a Value) -> Option<StringFacts>,
    ) -> Option<StringFacts> {
        use StringFacts as Facts;
        let Value::Dynamic { id, .. } = current else {
            return Some(Facts::constant(current));
        };
        let facts = if self.mutable_string_content(current) {
            Facts::new(self.encoding(current), ANY)
        } else {
            match &self.nodes[id.0 as usize] {
                Expr::Copy { value } | Expr::Snapshot { value, .. } => input(value)?,
                Expr::Encoded { value, encoding, .. } => input(value)?.retag(Some(*encoding)),
                Expr::KnownBytes { encoding, bytes, .. }
                | Expr::ResponseField { encoding: Some(encoding), literal: Some(bytes), .. } =>
                    Facts::literal(*encoding, bytes),
                Expr::ClassName { display, .. } =>
                    Facts::literal(if display.is_ascii() { Encoding::Ascii } else { Encoding::Utf8 }, display.as_bytes()),
                Expr::Select { test, yes, no } => {
                    let yes_facts = input(yes)?;
                    let no_facts = input(no)?;
                    // Concat may choose a different tag for an ASCII suffix.
                    // Keep the true arm's ASCII proof local to that arm.
                    if !self.shared_string_writes && !yes_facts.ascii()
                        && self.ascii_when_true(test, yes)
                    {
                        Facts::new(self.encoding(yes), ASCII).union(no_facts)
                    } else {
                        yes_facts.union(no_facts)
                    }
                }
                Expr::Apply { op: PureOp::Concat | PureOp::PathJoin, args } =>
                    input(&args[0])?.concat(input(&args[1])?),
                Expr::TextInput | Expr::TextParameter(_) => Facts::new(Some(Encoding::Utf8), UTF8),
                Expr::Field(_) if self.request_fields_utf8 =>
                    Facts::new(Some(Encoding::Utf8), UTF8),
                Expr::HostSlot { slot, kind: crate::host::Scalar::Bytes { utf8: true }, .. }
                    if *slot != u32::MAX => Facts::new(Some(Encoding::Utf8), UTF8),
                // A scan may prove a common tag for non-ASCII results.
                // An ASCII result can still carry any of the three tags.
                Expr::ScanRead { non_ascii: Some(tag), .. } =>
                    Facts::new(Some(*tag), ANY).union(Facts::new(None, ASCII)),
                Expr::Parameter { valid: true, encoding, .. } =>
                    Facts::new(*encoding, ANY).valid_only(),
                Expr::WireField { value: Value::Dynamic { id, .. }, index: 0, .. }
                    if matches!(self.nodes[id.0 as usize], Expr::FirstSubstitute { .. }) =>
                    Facts::new(self.encoding(current), ANY).valid_only(),
                Expr::StringRange { value, bytes, .. } =>
                    input(value)?.transform(if *bytes { Transform::Bytes } else { Transform::Characters }),
                Expr::StringCharacter { value } => input(value)?.transform(Transform::Characters),
                Expr::Apply { op: PureOp::StringScrub, .. } =>
                    Facts(Facts::new(self.encoding(current), ANY).0 & RUBY_VALID),
                Expr::Apply { op: PureOp::CharSlice | PureOp::StringReverse | PureOp::UnicodeCase { .. }, args } =>
                    input(&args[0])?.transform(Transform::Characters),
                // An entire UTF-8 edge can only end or start at a character
                // boundary. ASCII replacements cannot split multibyte text.
                Expr::Apply { op: PureOp::StringDeleteEdge { .. }, args } if input(&args[1])?.utf8() =>
                    input(&args[0])?.transform(Transform::PreserveUtf8),
                Expr::Substitute { value, pattern, replacement, .. }
                    if input(pattern)?.ascii() && input(replacement)?.ascii() =>
                    input(value)?.transform(Transform::PreserveUtf8),
                Expr::Apply { op: PureOp::Slice | PureOp::ByteSliceOne | PureOp::StringDeleteEdge { .. }, args } =>
                    input(&args[0])?.transform(Transform::Bytes),
                Expr::Apply { op: PureOp::StringRepeat | PureOp::Strip | PureOp::LStrip | PureOp::RStrip
                    | PureOp::Downcase | PureOp::Upcase | PureOp::CapitalizeAscii | PureOp::SwapcaseAscii, args } =>
                    input(&args[0])?.transform(Transform::PreserveUtf8),
                Expr::Apply { op: PureOp::StringNeedleSlice, args } => input(&args[1])?,
                Expr::Apply { op: PureOp::ArrayAt, args } if self.element_valid(&args[0]) =>
                    Facts::new(self.encoding(current), ANY).valid_only(),
                Expr::Apply { op: PureOp::ArrayJoin, args }
                    if self.element_valid(&args[0]) && input(&args[1])?.ruby_valid() =>
                    Facts::new(self.encoding(current), ANY).valid_only(),
                Expr::DiagnosticText { value, byte_escapes: false, .. } =>
                    Facts::new(Some(Encoding::Utf8), if input(value)?.utf8() { UTF8 } else { ANY }),
                _ => Facts::new(self.encoding(current), if self.ascii_known(current) { ASCII } else { ANY }),
            }
        };
        Some(if self.shared_string_retags && self.may_alias_retagged_string(current) {
            facts.retag(None)
        } else {
            facts
        })
    }

    pub(crate) fn known_utf8_bytes(&self, value: &Value) -> bool {
        self.string_facts(value).utf8()
    }

    pub fn known_valid(&self, value: &Value) -> bool {
        self.string_facts(value).ruby_valid()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::expr::Types;

    #[test]
    fn valid_on_both_arms_does_not_prove_unicode_at_the_host_boundary() {
        let mut arena = Expressions::default();
        let test = arena.intern(Expr::Field(b"TEST".to_vec()), Types::OPTIONAL_BYTES);
        let prefix = arena.encoded(Value::text("a"), Encoding::Binary, Types::BYTES);
        let mixed = arena.select(test.clone(), Value::text("🍓"), prefix).unwrap();
        assert_eq!(arena.non_ascii_encoding(&mixed), Some(Encoding::Utf8));
        assert!(arena.string_facts(&mixed).counts_utf8());
        let raw = Value::Bytes(std::rc::Rc::new(vec![0xff]));
        let binary = arena.encoded(raw, Encoding::Binary, Types::BYTES);
        let selected = arena.select(test, Value::text("🍓"), binary).unwrap();
        let facts = arena.string_facts(&selected);
        assert!(facts.ruby_valid());
        assert!(!facts.utf8());
        assert!(!facts.single_byte());
        assert!(!facts.retag(Some(Encoding::Utf8)).ruby_valid());

        let ascii_tag = arena.encoded(Value::text("🍓"), Encoding::Ascii, Types::BYTES);
        let facts = arena.string_facts(&ascii_tag);
        assert!(facts.single_byte() && facts.utf8());
        assert!(!facts.ruby_valid());
        assert!(!facts.transform(Transform::Characters).utf8());
    }

    #[test]
    fn ascii_guard_on_a_suffix_refines_only_the_corresponding_concat() {
        let mut arena = Expressions::default();
        let source = arena.intern(Expr::Field(b"SUFFIX".to_vec()), Types::BYTES);
        let suffix = arena.encoded(source, Encoding::Binary, Types::BYTES);
        let test = arena.apply(PureOp::AsciiOnly, vec![suffix.clone()], Types::BOOL);
        let text = arena.apply(PureOp::Concat, vec![Value::text("-"), suffix.clone()], Types::BYTES);
        let utf8 = arena.encoded(text, Encoding::Utf8, Types::BYTES);
        let result = arena.select(test.clone(), utf8, suffix.clone()).unwrap();
        assert_eq!(arena.non_ascii_encoding(&result), Some(Encoding::Binary));
        let unrelated = arena.select(test, Value::text("沖"), suffix).unwrap();
        assert_eq!(arena.non_ascii_encoding(&unrelated), None);
    }

    #[test]
    fn concatenation_covers_every_compatible_tag_and_byte_pair() {
        let values: &[&[u8]] = &[b"", b"a", &[0xff], "あ".as_bytes(), &[0xe3], &[0x81, 0x82], &[0x80], &[0]];
        for &left in values {
            for &right in values {
                for a in TAGS {
                    for b in TAGS {
                        let tag = if a == b || right.is_ascii() { a }
                            else if left.is_ascii() { b } else { continue };
                        let bytes = [left, right].concat();
                        let actual = StringFacts::literal(tag, &bytes);
                        let facts = StringFacts::literal(a, left).concat(StringFacts::literal(b, right));
                        assert_eq!(facts.0 & actual.0, actual.0, "{a:?} {left:?} + {b:?} {right:?}");
                        if std::str::from_utf8(left).is_ok() || std::str::from_utf8(right).is_ok() {
                            assert_eq!(facts, actual);
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn long_shared_interpolations_keep_their_proof_without_recursive_expansion() {
        let mut arena = Expressions::default();
        let mut text = Value::text("🍓");
        for _ in 0..4096 {
            text = arena.intern(Expr::Apply {
                op: PureOp::Concat, args: vec![text.clone(), text],
            }, Types::BYTES);
        }
        assert!(arena.string_facts(&text).counts_utf8());
    }
}
