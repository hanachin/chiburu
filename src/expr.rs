//! Interned, source-derived expressions. No request samples enter this arena.
mod residual;
pub(crate) mod relocate;
pub(crate) use residual::Scalar;
use crate::{ids::ExprId, value::Value};
use hashbrown::HashTable;
use serde::{Deserialize, Serialize};
use std::{
    cell::RefCell,
    collections::BTreeMap,
    hash::{BuildHasher, RandomState},
    rc::Rc,
};
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Types(pub u16);
impl Types {
    pub const NIL: Self = Self(1);
    pub const BOOL: Self = Self(2);
    pub const INT: Self = Self(4);
    pub const BYTES: Self = Self(8);
    pub const ARRAY: Self = Self(16);
    pub const HASH: Self = Self(32);
    pub const QUERY_PARAMS: Self = Self(64);
    pub const INDIFFERENT_HASH: Self = Self(128);
    pub const SYMBOL: Self = Self(256);
    /// Request-local reference with a statically known instance layout.
    /// The backing record is private and must never dispatch as a Ruby Array.
    pub const INSTANCE: Self = Self(512);
    pub const OPTIONAL_BYTES: Self = Self(9);
    pub fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }
    pub fn contains(self, other: Self) -> bool {
        self.0 & other.0 != 0
    }
    pub fn subset(self, other: Self) -> bool {
        self.0 & !other.0 == 0
    }

    // A represented instance has its own Ruby class but uses the same
    // header as a private Array. TypeTest inspects that physical tag. A
    // test of the tag can never distinguish these two representations.
    fn storage_tags(self) -> impl Iterator<Item = (Types, u16)> {
        CLASS_DOMAINS.into_iter().map(|(kind, bit, _)| (kind, bit))
            .chain([(Self::INSTANCE, Self::ROW_TAG)])
            .filter(move |(kind, _)| self.contains(*kind))
    }

    pub(crate) const ROW_TAG: u16 = 16;

    pub(crate) fn tag_mask(self) -> u16 {
        self.storage_tags().fold(0, |all, (_, bit)| all | bit)
    }

    pub(crate) fn with_tags(self, mask: u16) -> Self {
        self.storage_tags().filter(|(_, bit)| mask & bit != 0)
            .fold(Self(0), |all, (kind, _)| all.union(kind))
    }
}
pub(crate) const CLASS_DOMAINS: [(Types, u16, &str); 10] = [
    (Types::NIL, 1, "NilClass"),
    (Types::INT, 2, "Integer"),
    (Types::BOOL, 4, "FalseClass"),
    (Types::BYTES, 8, "String"),
    (Types::ARRAY, Types::ROW_TAG, "Array"),
    (Types::BOOL, 32, "TrueClass"),
    (Types::HASH, 64, "Hash"),
    (Types::QUERY_PARAMS, 128, "<nested Hash subclass>"),
    (Types::INDIFFERENT_HASH, 1024, "<Hash subclass>"),
    (Types::SYMBOL, 2048, "Symbol"),
];
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum StringEditSpan {
    Index { start: Value, count: Value, bytes: bool },
    Match { needle: Value },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum HashLookupKind {
    Assoc,
    Rassoc,
    Key,
    HasValue,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PureOp {
    /// A read of the immutable request input. Ruby updates shadow it in State.
    RequestRead { encoding: Encoding, presence: bool },
    Equal,
    /// A separate pure Wasm body. Its boolean result must stay opaque
    /// to every caller, even when a specialization has constant inputs.
    EditPredicate { key: u32 },
    CharacterLength,
    Not,
    Truth,
    IsNil,
    Add,
    Subtract,
    Multiply,
    GuardedMultiply,
    Divide,
    Modulo,
    BitXor,
    Absolute,
    Int61Fits,
    Int61ProductFits,
    BoundedInteger { low: i64, high: i64 },
    KnownIntegers([i64; crate::integer_limits::FINITE_LIMIT]),
    Less,
    LessEqual,
    Greater,
    GreaterEqual,
    ToString,
    SymbolText,
    StringSymbol,
    Concat,
    PathJoin,
    ByteSize,
    CountByte(u8),
    Empty,
    StartsWith,
    EndsWith,
    Include,
    Slice,
    CharSlice,
    ByteSliceOne,
    GetByte,
    LineEnd,
    Upcase,
    Downcase,
    CapitalizeAscii,
    SwapcaseAscii,
    Strip,
    StringReverse,
    StringScrub,
    StringSuccessor,
    MatchPrefix,
    MatchSuffix,
    MatchLastGroup,
    StringDeleteEdge { suffix: bool },
    StringSplitLimit,
    StringLines { chomp: bool },
    Sha256Hex,
    Base64Encode { line: u32, mode: u8 },
    Base64Decode { mode: u8 },
    Base64End,
    PackInteger { width: u8, big: bool },
    PackUnicode,
    UnpackIntegers { width: u8, big: bool, signed: bool, count: i32 },
    StringRepeat,
    StringReverseShort,
    StringChopLength,
    StringChompLength,
    LStrip,
    RStrip,
    UnicodeCase { upper: bool },
    Reverse,
    IntegerParse,
    ParseInteger { radix: i8, strict: bool },
    ExactDecimal,
    ValidEncoding,
    AsciiOnly,
    CaseCmp,
    CaseEqual,
    StringOrder,
    StringHash,
    IntegerHash,
    CollectionHashMix { shift: u8 },
    RangeHash { exclusive: bool },
    ScalarArrayHash { elements: Types },
    StringNeedleSlice,
    Octet,
    NonAsciiOctet,
    Pad { width: u16, pad: u8, right: bool },
    ArrayAt,
    ArrayLength,
    ArrayJoin,
    JoinEncoding,
    ConcatEncoding,
    JoinWithEncoding,
    JoinEncodingError,
    ArrayInclude,
    ArrayEqual,
    SharedArrayEqual { invert: bool },
    HashCompare { mode: u8 },
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum Encoding {
    Utf8 = 0,
    Binary = 4,
    Ascii = 8,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum StringUnitKind {
    Byte,
    Character,
    Codepoint,
}
pub type PairShape = [(Types, Option<Encoding>); 2];
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ScanPart {
    Column { element: Types, encoding: Option<Encoding> },
    Last,
    At(i32),
    Capture,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Iteration {
    Map,
    MapPrefix,
    MapLive(ExprId),
    Compact,
    ReverseReturn,
    FindPosition { first: u32 },
    Select,
    Reject,
    Any,
    All,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ArrayEdit {
    Clear,
    Pop,
    Reverse,
    Rotate(Value),
    UniqueIntegers,
    Append(Value),
    Replace(Value),
    Set { index: Value, item: Value, may_gap: bool },
    Splice { start: Value, count: Value, replacement: Option<Value>, may_gap: bool },
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum FieldKey {
    /// A named instance variable on a Ruby object. It has no address yet.
    Ivar { class: Rc<str>, name: Rc<str> },
    /// A named view of a scalar projection. The backing tuple can be
    /// shared with other projections until the object becomes writable.
    Projection { class: Rc<str>, name: Rc<str> },
}

impl FieldKey {
    pub(crate) fn ivar(class: &str, name: &str) -> Self {
        Self::Ivar { class: class.into(), name: name.into() }
    }
}

/// A request-owned Hash header. A plain table is directly observable.
/// The three indices for a default-proc table are internal.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum HashPartition {
    Whole(u64),
    Strings(u64),
    Integers(u64),
    Records(u64),
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Expr {
    /// Ruby created a String containing a heap address. Its type is known,
    /// but its bytes are unavailable in a static artifact.
    AddressText(u32),
    /// A fresh Ruby UTF-8 string with a link-time value. Neither its size
    /// nor its contents are available to the specializer.
    TextParameter(u32),
    FiniteStringLookup {
        key: Value,
        entries: Rc<Vec<(Vec<u8>, Value)>>,
        encoding: Option<Encoding>,
    },
    NativeErrorIn { status: Value, accepted: Vec<u32> },
    NativeErrorField { pointer: Value, field: u8, encoding: Option<Encoding>, frozen: bool },
    NativeValue {
        event: u32,
        field: u8,
        encoding: Option<Encoding>,
        hash_values: Option<Types>,
        array_values: Option<Types>,
        #[serde(default)]
        dense_array: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        fresh_string: bool,
    },
    ResponseField {
        packed: Value,
        index: i64,
        encoding: Option<Encoding>,
        literal: Option<Rc<Vec<u8>>>,
    },
    KnownBytes {
        value: Value,
        bytes: Rc<Vec<u8>>,
        encoding: Encoding,
    },
    Field(Vec<u8>),
    Body,
    TextInput,
    SavedArray(u64),
    SavedHash(HashPartition),
    ClassName {
        class: Rc<str>,
        display: Rc<str>,
    },
    WireField {
        value: Value,
        index: usize,
        kind: crate::host::Scalar,
    },
    MatchCapture {
        subject: Value,
        spans: Value,
        indices: Vec<i64>,
        allow_whole_negative: bool,
        alphabet: Option<Rc<crate::constant_names::Alphabet>>,
    },
    CaptureList {
        subject: Value,
        spans: Value,
    },
    SpanPairs {
        value: Value,
        captureless: bool,
        #[serde(default)]
        capture_origin: Option<Rc<(Value, BTreeMap<i64, [u8; 32]>)>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        capture_alphabets: Option<Rc<(Value, BTreeMap<i64, crate::constant_names::Alphabet>)>>,
    },
    ArrayCopy {
        value: Value,
    },
    SharedArrayContents {
        array: Value,
        element: Types,
    },
    InstanceView { row: Value, member: usize },
    LoadField {
        row: Value, field: FieldKey,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        modes: Option<crate::heap_strings::Modes>,
    },
    SamePointer {
        left: Value,
        right: Value,
    },
    StringFrozen { value: Value },
    CollectionFrozen { value: Value },
    EncodingIs {
        value: Value,
        encoding: Encoding,
    },
    CharClassIndex {
        value: Value,
        mask: Value,
        position: Value,
    },
    StringIndex {
        value: Value,
        needle: Value,
        #[serde(default)]
        start: i64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        offset: Option<Rc<Value>>,
    },
    StringSplice {
        value: Value,
        replacement: Value,
        span: StringEditSpan,
    },
    StringSetByte {
        value: Value,
        index: Value,
        byte: Value,
    },
    StringSearch {
        value: Value,
        needle: Value,
        offset: Value,
        reverse: bool,
    },
    StringRange {
        value: Value,
        start: Value,
        end: Rc<Value>,
        inclusive: bool,
        bytes: bool,
    },
    HashPairs { hash: Value, values: Types, keys: Types },
    HashValues { hash: Value, values: Types, #[serde(default)] keys: bool },
    HashSearch { hash: Value, query: Value, kind: HashLookupKind, values: Types, keys: Types },
    HashShiftSlot { event: u32, values: Types, keys: Types },
    HashFromPairs { pairs: Value },
    Flatten { value: Value, depth: u8 },
    ArrayLiteral {
        items: Vec<Value>,
    },
    SharedEmptyArray,
    HeapParameter { values: Types },
    HashPairParameter {
        values: Types,
        keys: Types,
        #[serde(default)]
        ascii_keys: Option<Rc<Vec<Vec<u8>>>>,
    },
    ArrayConcat {
        left: Value,
        right: Value,
    },
    BacktracePrefix {
        items: Vec<Value>,
        tail: Value,
        // Source coordinates for a live editor only. The emitted values
        // and the serialized expression already contain the rendered text.
        #[serde(skip)]
        sites: Option<Rc<[crate::backtrace_values::Site]>>,
    },
    BacktraceConcat {
        left: Value,
        right: Value,
    },
    ReadBacktrace {
        value: Value,
    },
    ArrayWindow {
        array: Value,
        start: Value,
        count: Rc<Value>,
    },
    ArrayEdit {
        array: Value,
        edit: Rc<ArrayEdit>,
    },
    ArrayWithPrefix {
        original: Value,
        prefix: Value,
    },
    TypeTest {
        value: Value,
        accepted: u16,
    },
    DecimalCompare {
        value: Value,
        limit: i64,
        relation: PureOp,
    },
    InputLength {
        value: Value,
    },
    StringCharacter {
        value: Value,
    },
    StringOrdinal {
        value: Value,
    },
    StringUnits {
        value: Value,
        mode: StringUnitKind,
    },
    DiagnosticText {
        value: Value,
        byte_escapes: bool,
        lowercase_hex: bool,
    },
    Parameter {
        encoding: Option<Encoding>,
        valid: bool,
        #[serde(default)]
        pair: Option<PairShape>,
        #[serde(default)]
        private_pair: bool,
    },
    /// Zero-based position of the current item in a private Array snapshot.
    IterationIndex { parameter: ExprId, array: ExprId },
    ArrayParameter {
        element: Types,
        encoding: Option<Encoding>,
        valid: bool,
    },
    FiniteMatch {
        value: Value,
        table: Value,
        start: u8,
        end: u8,
        spans: bool,
    },
    DfaSpans {
        value: Value,
        table: Value,
        states: u8,
        columns: u16,
    },
    DfaTest {
        value: Value,
        table: Value,
        states: u8,
        columns: u16,
    },
    PrefixCaptureSpans { value: Value, table: Value, newline: bool, allow_empty: bool },
    AffixCaptureSpans { value: Value, table: Value, newline: bool, allow_empty: bool },
    ByteMaskSpans {
        value: Value,
        table: Value,
        capture: bool,
    },
    LookaheadSpans {
        value: Value,
        table: Value,
    },
    DotStarSpans {
        value: Value,
        #[serde(default)]
        prefix: Vec<u8>,
        dot_all: bool,
        final_newline: bool,
    },
    LineLiteralSpans {
        value: Value,
        literal: Vec<u8>,
    },
    WordSlashSpans {
        value: Value,
    },
    Substitute {
        value: Value,
        pattern: Value,
        replacement: Rc<Value>,
        fold_ascii: bool,
        global: bool,
    },
    FirstSubstitute {
        value: Value,
        spans: Value,
        replacement: Rc<Value>,
    },
    TableMatched {
        value: Value,
        table: Value,
    },
    TranslateAscii {
        value: Value,
        table: Value,
        unicode: bool,
        alphabet: Option<Rc<crate::constant_names::Alphabet>>,
    },
    AsciiStringOp {
        value: Value,
        from: u8,
        to: Option<u8>,
    },
    TextLoop {
        input: Value,
        program: Rc<crate::text_loop::Program>,
        key: u32,
    },
    TableSubstitute {
        value: Value,
        table: Value,
        #[serde(default)]
        line_start: bool,
    },
    HexSubstitute {
        value: Value,
    },
    SplitSpans {
        value: Value,
    },
    SplitFields {
        value: Value,
        encoding: Encoding,
    },
    Split {
        value: Value,
        separator: Value,
        limit: i32,
        delimiter: u8,
    },
    StackEmpty {
        encoding: Encoding,
    },
    StackParameter {
        encoding: Encoding,
    },
    StackPush {
        stack: Value,
        item: Value,
    },
    StackPop {
        stack: Value,
    },
    // A read from the updated prefix. Position is normalized and in
    // [0, cursor). Distance bounds the history needed by this read.
    ScanRead {
        history: Value,
        position: Value,
        distance: u32,
        non_ascii: Option<Encoding>,
    },
    // A scan has one execution shared by the complete column, observed
    // positions and the final captured value.
    Scan {
        array: Value,
        parameter: ExprId,
        previous: ExprId,
        history: ExprId,
        seed: Option<Box<Value>>,
        update: Value,
        capture: Option<Box<(ExprId, Value, Value)>>,
        bounds: Option<(i64, i64)>,
    },
    ScanOutput { scan: Value, part: ScanPart },
    // Each field binds a loop parameter, an initial value and a next value.
    FoldFields {
        array: Value,
        parameter: ExprId,
        fields: Vec<(ExprId, Value, Value)>,
    },
    Fold {
        array: Value,
        initial: Value,
        parameter: ExprId,
        accumulator: ExprId,
        body: Rc<Value>,
        #[serde(default)]
        halt_on_false: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        halt_on_nil: bool,
    },
    Iterate {
        array: Value,
        parameter: ExprId,
        body: Value,
        #[serde(default)]
        guard: Option<Rc<Value>>,
        mode: Iteration,
    },
    Apply {
        op: PureOp,
        args: Vec<Value>,
    },
    Select {
        test: Rc<Value>,
        yes: Value,
        no: Value,
    },
    Copy {
        value: Value,
    },
    Encoded {
        value: Value,
        encoding: Encoding,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        request_input: bool,
    },
    CalendarTime {
        seconds: Value,
        offset: Value,
        separator: u8,
    },
    Clock {
        event: u32,
    },
    HostSlot {
        event: u32,
        slot: u32,
        kind: crate::host::Scalar,
    },
    EachArray {
        event: ExprId,
        shared: bool,
        element: Types,
        encoding: Option<Encoding>,
        #[serde(default)]
        pair: Option<PairShape>,
        #[serde(default)]
        private_pairs: bool,
        #[serde(default)]
        private_strings: bool,
    },
    #[serde(alias = "EachMessage")]
    EachValue {
        event: ExprId,
        encoding: Option<Encoding>,
        #[serde(default)]
        shared: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pair: Option<PairShape>,
    },
    EachCursor { event: ExprId, indexed: bool },
    ScannerCount { event: u32 },
    EachHash {
        event: ExprId,
        // Loop slots can wrap an existing Hash. Only an allocating
        // initializer proves the collector is private to this activation.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        fresh: bool,
        #[serde(default)]
        values: Option<Types>,
    },
    HashReadSlot {
        event: u32,
        types: Types,
        #[serde(default)]
        encoding: Option<Encoding>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        environment_string: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        owned_string: bool,
    },
    Snapshot {
        event: u32,
        value: Value,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        frozen: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        ascii: bool,
    },
    CollectionSlot {
        event: u32,
        #[serde(default)]
        values: Option<Types>,
    },
    HashLookup {
        hash: Value,
        key: Value,
        contains: bool,
    },
    IvarDecimalSnapshot {
        source: Value,
    },
    HandlerValue {
        event: u32,
        field: u8,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        joined_string: bool,
        // Every incoming String with a different tag is permanently ASCII.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        non_ascii: Option<Encoding>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        shared_heap_read: bool,
        encoding: Option<Encoding>,
        #[serde(default)]
        modes: Option<crate::heap_strings::Modes>,
        element: Option<(Types, Option<Encoding>)>,
    },
    RegionPack {
        items: Vec<Value>,
    },
    RegionValue {
        event: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        alphabet: Option<Rc<crate::constant_names::Alphabet>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        field: Option<usize>,
        #[serde(default)]
        modes: crate::heap_strings::Modes,
        #[serde(default)]
        integer_bounds: Option<(i64, i64)>,
    },
}
impl Expr {
    pub(crate) fn visit_inputs<'a>(&'a self, mut visit: impl FnMut(&'a Value)) {
        match self {
            Self::FiniteStringLookup { key, entries, .. } => {
                visit(key);
                for (_, value) in entries.iter() { visit(value); }
            }
            Self::NativeErrorIn { status, .. } => visit(status),
            Self::NativeErrorField { pointer, .. } => visit(pointer),
            Self::InstanceView { row, .. } | Self::LoadField { row, .. } => visit(row),
            Self::SamePointer { left, right } => {
                visit(left);
                visit(right);
            }
            Self::Apply { args, .. } | Self::ArrayLiteral { items: args } | Self::RegionPack { items: args } => {
                for value in args {
                    visit(value);
                }
            }
            Self::CalendarTime {
                seconds, offset, ..
            } => {
                visit(seconds);
                visit(offset);
            }
            Self::Select { test, yes, no } => {
                for value in [test, yes, no] {
                    visit(value);
                }
            }
            Self::Copy { value }
            | Self::Encoded { value, .. }
            | Self::KnownBytes { value, .. }
            | Self::TypeTest { value, .. }
            | Self::IvarDecimalSnapshot { source: value }
            | Self::DecimalCompare { value, .. }
            | Self::InputLength { value }
            | Self::DiagnosticText { value, .. }
            | Self::StringCharacter { value } | Self::StringOrdinal { value }
            | Self::StringUnits { value, .. }
            | Self::HexSubstitute { value }
            | Self::AsciiStringOp { value, .. }
            | Self::ArrayCopy { value }
            | Self::SharedArrayContents { array: value, .. }
            | Self::SplitSpans { value }
            | Self::SplitFields { value, .. }
            | Self::StringFrozen { value }
            | Self::CollectionFrozen { value }
            | Self::EncodingIs { value, .. }
            | Self::DotStarSpans { value, .. }
            | Self::LineLiteralSpans { value, .. }
            | Self::WordSlashSpans { value }
            | Self::WireField { value, .. } => visit(value),
            Self::SpanPairs { value, capture_origin, capture_alphabets, .. } => {
                visit(value);
                if let Some((subject, _)) = capture_origin.as_deref() {
                    visit(subject);
                }
                if let Some((subject, _)) = capture_alphabets.as_deref() {
                    visit(subject);
                }
            }
            Self::StringRange {
                value, start, end, ..
            } => {
                for value in [value, start, end] {
                    visit(value);
                }
            }
            Self::StringSplice { value, replacement, span } => {
                visit(value);
                visit(replacement);
                match span {
                    StringEditSpan::Index { start, count, .. } => {
                        visit(start);
                        visit(count);
                    }
                    StringEditSpan::Match { needle } => visit(needle),
                }
            }
            Self::StringSetByte { value, index, byte } => {
                visit(value);
                visit(index);
                visit(byte);
            }
            Self::StringSearch { value, needle, offset, .. } => {
                for value in [value, needle, offset] {
                    visit(value);
                }
            }
            Self::CharClassIndex { value, mask, position } => {
                visit(value);
                visit(mask);
                visit(position);
            }
            Self::StringIndex { value, needle, offset, .. } => {
                visit(value);
                visit(needle);
                if let Some(offset) = offset {
                    visit(offset);
                }
            }
            Self::HashPairs { hash, .. } | Self::HashValues { hash, .. } => visit(hash),
            Self::HashSearch { hash, query, .. } => {
                visit(hash);
                visit(query);
            }

            Self::HashFromPairs { pairs } => visit(pairs),
            Self::Flatten { value, .. } => visit(value),
            Self::HashLookup { hash, key, .. } => {
                visit(hash);
                visit(key);
            }
            Self::ResponseField { packed, .. } => visit(packed),
            Self::MatchCapture { subject, spans, .. } | Self::CaptureList { subject, spans } => {
                visit(subject);
                visit(spans);
            }
            Self::TextLoop { input, .. } => visit(input),
            Self::StackPush { stack, item } => {
                visit(stack);
                visit(item);
            }
            Self::StackPop { stack } => visit(stack),
            Self::BacktracePrefix { items, tail, .. } => {
                for item in items {
                    visit(item);
                }
                visit(tail);
            }
            Self::ReadBacktrace { value } => visit(value),
            Self::ArrayConcat { left, right } | Self::BacktraceConcat { left, right } => {
                visit(left);
                visit(right);
            }
            Self::ArrayWindow { array, start, count } => {
                visit(array);
                visit(start);
                visit(count);
            }
            Self::ArrayEdit { array, edit } => match edit.as_ref() {
                ArrayEdit::Clear => {}
                ArrayEdit::Pop | ArrayEdit::Reverse | ArrayEdit::UniqueIntegers => visit(array),
                ArrayEdit::Rotate(count) => {
                    visit(array);
                    visit(count);
                }
                ArrayEdit::Append(values) => {
                    visit(array);
                    visit(values);
                }
                ArrayEdit::Replace(value) => visit(value),
                ArrayEdit::Set { index, item, .. } => {
                    visit(array);
                    visit(index);
                    visit(item);
                }
                ArrayEdit::Splice { start, count, replacement, .. } => {
                    visit(array);
                    visit(start);
                    visit(count);
                    if let Some(replacement) = replacement {
                        visit(replacement);
                    }
                }
            },
            Self::ArrayWithPrefix { original, prefix } => {
                visit(original);
                visit(prefix);
            }
            Self::FiniteMatch { value, table, .. }
            | Self::TableSubstitute { value, table, .. }
            | Self::TranslateAscii { value, table, .. }
            | Self::DfaSpans { value, table, .. }
            | Self::DfaTest { value, table, .. }
            | Self::PrefixCaptureSpans { value, table, .. }
            | Self::AffixCaptureSpans { value, table, .. }
            | Self::ByteMaskSpans { value, table, .. }
            | Self::LookaheadSpans { value, table }
            | Self::TableMatched { value, table } => {
                visit(value);
                visit(table);
            }
            Self::FirstSubstitute {
                value,
                spans,
                replacement,
            } => {
                for v in [value, spans, replacement] {
                    visit(v);
                }
            }
            Self::Substitute {
                value,
                pattern,
                replacement,
                ..
            } => {
                for v in [value, pattern, replacement] {
                    visit(v);
                }
            }
            Self::Split {
                value, separator, ..
            } => {
                visit(value);
                visit(separator);
            }
            Self::ScanRead { history, position, .. } => {
                visit(history);
                visit(position);
            }
            Self::ScanOutput { scan, .. } => visit(scan),
            Self::Scan { array, seed, update, capture, .. } => {
                visit(array);
                if let Some(value) = seed { visit(value); }
                visit(update);
                if let Some((_, initial, body)) = capture.as_deref() {
                    visit(initial);
                    visit(body);
                }
            }
            Self::FoldFields { array, fields, .. } => {
                visit(array);
                for (_, initial, body) in fields {
                    visit(initial);
                    visit(body);
                }
            }
            Self::Fold {
                array,
                initial,
                body,
                ..
            } => {
                visit(array);
                visit(initial);
                visit(body);
            }
            Self::Iterate {
                array, body, guard, ..
            } => {
                visit(array);
                visit(body);
                if let Some(guard) = guard {
                    visit(guard);
                }
            }
            Self::AddressText(_) | Self::TextParameter(_)
            | Self::Field(_)
            | Self::TextInput | Self::Body
            | Self::SharedEmptyArray
            | Self::SavedArray(_) | Self::SavedHash(_)
            | Self::ClassName { .. }
            | Self::Clock { .. }
            | Self::HostSlot { .. }
            | Self::EachArray { .. }
            | Self::EachHash { .. }
            | Self::EachCursor { .. } | Self::ScannerCount { .. }
            | Self::HashReadSlot { .. } | Self::HashShiftSlot { .. }
            // A captured value only reads its event slot at execution time.
            // The source expression remains available for type/encoding proofs.
            | Self::Snapshot { .. }
            | Self::CollectionSlot { .. }
            | Self::HandlerValue { .. }
            | Self::EachValue { .. }
            | Self::RegionValue { .. }
            | Self::NativeValue { .. }
            | Self::Parameter { .. }
            | Self::HeapParameter { .. }
            | Self::HashPairParameter { .. }
            | Self::IterationIndex { .. }
            | Self::ArrayParameter { .. }
            | Self::StackEmpty { .. }
            | Self::StackParameter { .. } => {}
        }
    }
}

/// Old snapshots encode a nonempty frozen Array directly as its elements.
/// A mutable header has the same element initialization, with no final freeze.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub(crate) enum ArraySeed {
    Frozen(Vec<Value>),
    Mutable { items: Vec<Value> },
}

impl ArraySeed {
    pub(crate) fn frozen(&self) -> bool { matches!(self, Self::Frozen(_)) }
    pub(crate) fn items(&self) -> &[Value] {
        match self { Self::Frozen(items) | Self::Mutable { items } => items }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Expressions {
    /// The wire decoder validates these bytes before executing any Ruby code.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub optional_request_fields: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_field_names: Option<std::collections::BTreeSet<Vec<u8>>>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    pub required_request_fields: std::collections::BTreeSet<Vec<u8>>,
    #[serde(default)]
    pub request_fields_utf8: bool,
    pub nodes: Vec<Expr>,
    #[serde(skip)]
    pub(crate) runtime_branch_seen: bool,
    /// Compiler-only layout of private object rows, keyed by the ordered Array snapshot.
    #[serde(skip)]
    pub(crate) object_rows: BTreeMap<ExprId, Rc<crate::arrays::objects::Layout>>,
    #[serde(skip)]
    // References and the element layout of arrays produced by mapping references.
    pub(crate) instance_refs: BTreeMap<ExprId, crate::arrays::objects::live::Shape>,
    /// Indexed child -> enclosing record and literal key, for layout discovery only.
    #[serde(skip)]
    pub(crate) record_children: BTreeMap<ExprId, (ExprId, Vec<u8>)>,
    /// One layout per saved Hash of closed tuples. A hit and a miss may
    /// supply distinct row addresses under the same checked schema.
    #[serde(skip)]
    pub(crate) tuple_layouts: BTreeMap<ExprId, u64>,
    #[serde(skip)]
    index: ExpressionIndex,
    #[serde(default)]
    pub scopes: BTreeMap<ExprId, ExprId>,
    #[serde(skip)]
    pub scope: Option<ExprId>,
    #[serde(skip)]
    pub(crate) heap_strings: BTreeMap<ExprId, crate::heap_strings::Slot>,
    #[serde(skip)]
    pub(crate) backtraces: std::collections::BTreeSet<ExprId>,
    #[serde(skip)]
    pub(crate) source_frames: std::collections::BTreeSet<ExprId>,
    #[serde(skip)]
    pub(crate) return_choices: std::collections::BTreeSet<ExprId>,
    #[serde(skip)]
    pub(crate) binding_error_shapes: Vec<crate::native_arguments::Shape>,
    #[serde(skip)]
    pub(crate) shared_string_writes: bool,
    #[serde(skip)]
    pub(crate) shared_string_retags: bool,
    // A changing shared header needs a stable pointer for earlier copies.
    // A runtime encoding input alone does not imply such a change.
    pub(crate) pin_string_copies: bool,
    #[serde(skip)]
    pub(crate) row_encodings: bool,
    pub(crate) shared_collection_freeze: bool,
    #[serde(skip)]
    escaped_strings: std::collections::BTreeSet<ExprId>,
    #[serde(skip)]
    escape_reads: Vec<(ExprId, RefCell<BTreeMap<ExprId, bool>>)>,
    #[serde(skip)]
    pub(crate) frozen_strings: std::collections::BTreeSet<ExprId>,
    #[serde(skip)]
    pub(crate) saved_strings: std::collections::BTreeSet<ExprId>,
    /// A request initializes each live saved Array once, before invoking Ruby.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) saved_array_seeds: BTreeMap<u64, ArraySeed>,
    #[serde(skip)]
    // Domain trees are immutable. Consecutive checkpoints typically
    // refer to the same trees for almost the entire caller prefix.
    heap_regions: BTreeMap<ExprId, Rc<crate::heap_regions::Regions>>,
    // Block formals and ordered reads inherit immutable wire shapes.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) row_shapes: BTreeMap<ExprId, crate::host::Scalar>,
    #[serde(skip)]
    pub(crate) array_headers: BTreeMap<ExprId, ExprId>,
    #[serde(skip)]
    pub(crate) array_copy_sources: BTreeMap<ExprId, ExprId>,
    #[serde(skip)]
    pub(crate) array_child_hash_origins: BTreeMap<ExprId, Rc<std::collections::BTreeSet<crate::hash_iteration_effects::Root>>>,
    #[serde(skip)]
    pub(crate) hash_copy_sites: BTreeMap<ExprId, crate::runtime_hashes::CopySite>,
}
pub type SharedExpressions = Rc<RefCell<Expressions>>;

// Keep the expression and its operands in a single arena allocation. The index
// resolves hash collisions by comparing the original expressions.
#[derive(Clone, Debug, Default)]
struct ExpressionIndex {
    entries: HashTable<(u64, ExprId)>,
    interned: Vec<bool>,
    hash_builder: RandomState,
}

impl PartialEq for ExpressionIndex {
    fn eq(&self, other: &Self) -> bool {
        // Expression arena equality checks the nodes separately. Table
        // capacity and the randomized fingerprints have no semantic role.
        self.interned == other.interned
    }
}

impl Eq for ExpressionIndex {}

// Facts about already allocated IDs can affect a subsequent body analysis.
// New IDs have disjoint storage and are kept alive with the retained plan.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct PrefixFacts {
    row_shapes: Vec<(ExprId, crate::host::Scalar)>,
    return_choices: Vec<ExprId>,
    strings: Vec<(ExprId, crate::heap_strings::Slot)>,
    escaped: Vec<ExprId>,
    frozen: Vec<ExprId>,
    saved: Vec<ExprId>,
    backtraces: Vec<ExprId>,
    source_frames: Vec<ExprId>,
    regions: Vec<(ExprId, Rc<crate::heap_regions::Regions>)>,
    array_headers: Vec<(ExprId, ExprId)>,
    array_copy_sources: Vec<(ExprId, ExprId)>,
    array_child_hash_origins: Vec<(ExprId, Rc<std::collections::BTreeSet<crate::hash_iteration_effects::Root>>)>,
    hash_copy_sites: Vec<(ExprId, crate::runtime_hashes::CopySite)>,
}

/// The arena metadata at one native build boundary. Expressions and scopes
/// stay at their original indices; replay requires the exact preceding arena.
#[derive(Debug)]
pub(crate) struct ArenaCheckpoint {
    pub(crate) len: usize,
    facts: PrefixFacts,
    runtime_branch_seen: bool,
    interned: Vec<bool>,
}

pub(crate) fn stable_request_test(arena: &Expressions, test: &Value) -> bool {
    let Value::Dynamic { id, .. } = test else { return false };
    let node = match &arena.nodes[id.0 as usize] {
        Expr::Apply { op: PureOp::Truth | PureOp::Not | PureOp::IsNil, args } => match args.as_slice() {
            [Value::Dynamic { id, .. }] => &arena.nodes[id.0 as usize],
            _ => return false,
        },
        node => node,
    };
    let source = match node {
        Expr::Encoded { value: Value::Dynamic { id, .. }, request_input: true, .. } => &arena.nodes[id.0 as usize],
        node => node,
    };
    matches!(source, Expr::Field(_))
}

impl Expressions {
    pub(crate) fn checkpoint(&self) -> ArenaCheckpoint {
        let len = self.nodes.len();
        ArenaCheckpoint {
            len,
            facts: self.prefix_facts(ExprId(len as u32)),
            runtime_branch_seen: self.runtime_branch_seen,
            interned: self.index.interned.clone(),
        }
    }

    pub(crate) fn matches_checkpoint(&self, old: &Self, point: &ArenaCheckpoint) -> bool {
        self.nodes.len() == point.len
            && old.nodes.get(..point.len) == Some(self.nodes.as_slice())
            && self.scopes.iter().eq(old.scopes.range(..ExprId(point.len as u32)))
            && self.index.interned == point.interned
            && self.prefix_facts(ExprId(point.len as u32)) == point.facts
            && self.binding_error_shapes == old.binding_error_shapes
            && self.shared_string_writes == old.shared_string_writes
            && self.shared_string_retags == old.shared_string_retags
            && self.pin_string_copies == old.pin_string_copies
            && self.row_encodings == old.row_encodings
            && self.shared_collection_freeze == old.shared_collection_freeze
    }

    pub(crate) fn replayable_since(&self, point: &ArenaCheckpoint) -> bool {
        if self.nodes.len() < point.len {
            return false;
        }
        (0..point.len).all(|index| {
            self.index.interned.get(index).copied().unwrap_or(false)
                == point.interned.get(index).copied().unwrap_or(false)
        })
    }

    pub(crate) fn replay_tail(&mut self, old: &Self, end: &ArenaCheckpoint) {
        let start = self.nodes.len();
        self.nodes.extend_from_slice(&old.nodes[start..end.len]);
        self.scopes.extend(old.scopes.range(ExprId(start as u32)..ExprId(end.len as u32))
            .map(|(&node, &scope)| (node, scope)));
        self.restore_index_and_facts(start, end);
    }

    fn restore_index_and_facts(&mut self, start: usize, end: &ArenaCheckpoint) {
        self.runtime_branch_seen |= end.runtime_branch_seen;
        for offset in start..end.interned.len() {
            if end.interned[offset] {
                let id = ExprId(offset as u32);
                let hash = self.index.hash_builder.hash_one(&self.nodes[offset]);
                self.index.entries.insert_unique(hash, (hash, id), |entry| entry.0);
            }
        }
        self.index.interned.clone_from(&end.interned);
        let facts = &end.facts;
        self.row_shapes = facts.row_shapes.iter().cloned().collect();
        self.return_choices = facts.return_choices.iter().copied().collect();
        self.heap_strings = facts.strings.iter().copied().collect();
        self.escaped_strings = facts.escaped.iter().copied().collect();
        self.frozen_strings = facts.frozen.iter().copied().collect();
        self.saved_strings = facts.saved.iter().copied().collect();
        self.backtraces = facts.backtraces.iter().copied().collect();
        self.source_frames = facts.source_frames.iter().copied().collect();
        self.heap_regions = facts.regions.iter().cloned().collect();
        self.array_headers = facts.array_headers.iter().copied().collect();
        self.array_copy_sources = facts.array_copy_sources.iter().copied().collect();
        self.array_child_hash_origins = facts.array_child_hash_origins.iter().cloned().collect();
        self.hash_copy_sites = facts.hash_copy_sites.iter().copied().collect();
    }

    /// A completed pass supplies expression contents and scopes for replay.
    /// Checkpoints already carry the interning and heap facts at each boundary.
    pub(crate) fn retain_replay_prefix(&mut self, len: usize) {
        self.nodes.truncate(len);
        self.nodes.shrink_to_fit();
        self.scopes.split_off(&ExprId(len as u32));
        self.row_shapes.split_off(&ExprId(len as u32));
        *self = Self {
            nodes: std::mem::take(&mut self.nodes),
            scopes: std::mem::take(&mut self.scopes),
            row_shapes: std::mem::take(&mut self.row_shapes),
            binding_error_shapes: std::mem::take(&mut self.binding_error_shapes),
            shared_string_writes: self.shared_string_writes,
            shared_string_retags: self.shared_string_retags,
            pin_string_copies: self.pin_string_copies,
            row_encodings: self.row_encodings,
            shared_collection_freeze: self.shared_collection_freeze,
            ..Self::default()
        };
    }

    pub(crate) fn prefix_facts(&self, end: ExprId) -> PrefixFacts {
        PrefixFacts {
            row_shapes: self.row_shapes.range(..end).map(|(&id, shape)| (id, shape.clone())).collect(),
            return_choices: self.return_choices.range(..end).copied().collect(),
            strings: self.heap_strings.range(..end).map(|(&id, &slot)| (id, slot)).collect(),
            escaped: self.escaped_strings.range(..end).copied().collect(),
            frozen: self.frozen_strings.range(..end).copied().collect(),
            saved: self.saved_strings.range(..end).copied().collect(),
            backtraces: self.backtraces.range(..end).copied().collect(),
            source_frames: self.source_frames.range(..end).copied().collect(),
            regions: self.heap_regions.range(..end).map(|(&id, region)| (id, region.clone())).collect(),
            array_headers: self.array_headers.range(..end).map(|(&id, &source)| (id, source)).collect(),
            array_copy_sources: self.array_copy_sources.range(..end).map(|(&id, &source)| (id, source)).collect(),
            array_child_hash_origins: self.array_child_hash_origins.range(..end)
                .map(|(&id, origins)| (id, origins.clone())).collect(),
            hash_copy_sites: self.hash_copy_sites.range(..end).map(|(&id, &site)| (id, site)).collect(),
        }
    }

    /// Keep the operands of published callees alive, but make the discarded
    /// caller's operations invisible to subsequent expression interning.
    pub(crate) fn detach_after(&mut self, len: usize) {
        for offset in len..self.index.interned.len() {
            if self.index.interned[offset] {
                let id = ExprId(offset as u32);
                let hash = self.index.hash_builder.hash_one(&self.nodes[offset]);
                self.index.entries.find_entry(hash, |entry| entry.1 == id)
                    .expect("interned expression must be indexed").remove();
            }
        }
        self.index.interned.truncate(len);
    }

    /// Discard expressions made by a rejected, isolated analysis attempt.
    pub(crate) fn truncate(&mut self, len: usize) {
        for (offset, expr) in self.nodes.drain(len..).enumerate() {
            let id = ExprId((len + offset) as u32);
            if self.index.interned.get(len + offset) == Some(&true) {
                let hash = self.index.hash_builder.hash_one(&expr);
                self.index.entries.find_entry(hash, |entry| entry.1 == id)
                    .expect("interned expression must be indexed").remove();
            }
            self.scopes.remove(&id);
            self.heap_strings.remove(&id);
            self.backtraces.remove(&id);
            self.source_frames.remove(&id);
            self.return_choices.remove(&id);
            self.frozen_strings.remove(&id);
            self.saved_strings.remove(&id);
            self.escaped_strings.remove(&id);
            self.heap_regions.remove(&id);
            self.row_shapes.remove(&id);
            self.array_headers.remove(&id);
            self.array_copy_sources.remove(&id);
            self.array_child_hash_origins.remove(&id);
            self.hash_copy_sites.remove(&id);
            self.instance_refs.remove(&id);
            self.record_children.remove(&id);
            self.tuple_layouts.remove(&id);
            self.object_rows.remove(&id);
        }
        self.index.interned.truncate(len);
        while self.index.interned.last() == Some(&false) {
            self.index.interned.pop();
        }
    }
    pub(crate) fn shared_regions(&self, id: ExprId) -> Option<Rc<crate::heap_regions::Regions>> {
        self.heap_regions.get(&id).cloned()
    }
    pub(crate) fn heap_regions(&self, value: &Value) -> Option<&crate::heap_regions::Regions> {
        let Value::Dynamic { id, .. } = value else { return None };
        self.heap_regions.get(id).map(Rc::as_ref)
    }
    pub(crate) fn set_heap_regions(&mut self, value: &Value, domains: crate::heap_regions::Regions) {
        if let Value::Dynamic { id, .. } = value {
            self.heap_regions.insert(*id, Rc::new(domains));
        }
    }
    pub(crate) fn inherit_heap_regions(&mut self, source: &Value, result: &Value) {
        if let Some(domains) = self.heap_regions(source) {
            self.set_heap_regions(result, domains.tail());
        }
    }
    pub fn intern(&mut self, expr: Expr, types: Types) -> Value {
        let hash = self.index.hash_builder.hash_one(&expr);
        let id = if let Some(entry) = self.index.entries.find(hash, |entry| self.nodes[entry.1.0 as usize] == expr) {
            entry.1
        } else {
            let id = ExprId(self.nodes.len() as u32);
            self.nodes.push(expr);
            self.index.entries.insert_unique(hash, (hash, id), |entry| entry.0);
            self.index.interned.resize(id.0 as usize, false);
            self.index.interned.push(true);
            id
        };
        Value::Dynamic { id, types }
    }
    // Keep a two-valued Integer exact across a join. Both leaves must be
    // constants, so this never duplicates a host operation or builds a tree.
    fn fold_selected_integer(&mut self, op: PureOp, args: &[Value]) -> Option<Value> {
        use num_traits::ToPrimitive;
        let (source, constant) = match (op, args) {
            (PureOp::ToString, [source]) => (source, None),
            (PureOp::Add | PureOp::Subtract | PureOp::Multiply, [source, Value::Integer(n)]) =>
                (source, Some(n.to_i64()?)),
            _ => return None,
        };
        let Value::Dynamic { id, .. } = source else { return None };
        let Expr::Select { test, yes: Value::Integer(yes), no: Value::Integer(no) } =
            &self.nodes[id.0 as usize] else { return None };
        let test = test.as_ref().clone();
        let (yes, no) = (yes.to_i64()?, no.to_i64()?);
        if op == PureOp::ToString {
            let bytes = self.select(test, Value::text(&yes.to_string()), Value::text(&no.to_string())).ok()?;
            let copy = self.fresh_copy(bytes);
            return Some(self.encoded(copy, Encoding::Ascii, Types::BYTES));
        }
        let rhs = constant?;
        let fold = |n: i64| {
            let v = match op {
                PureOp::Add => n.checked_add(rhs)?,
                PureOp::Subtract => n.checked_sub(rhs)?,
                PureOp::Multiply => n.checked_mul(rhs)?,
                _ => return None,
            };
            (crate::integer_limits::MINIMUM..=crate::integer_limits::MAXIMUM)
                .contains(&i128::from(v)).then(|| Value::int(v))
        };
        self.select(test, fold(yes)?, fold(no)?).ok()
    }

    // After Ruby dispatch has proved both operations, testing for an
    // empty string suffices even when computing its length would scan UTF-8.
    fn positive_string_length(&mut self, left: &Value, right: &Value) -> Option<Value> {
        let (Value::Dynamic { id, .. }, Value::Integer(n)) = (left, right) else { return None };
        if !num_traits::Zero::is_zero(n) { return None; }
        let Expr::Apply { op: PureOp::CharacterLength | PureOp::ByteSize, args } =
            &self.nodes[id.0 as usize] else { return None };
        if types(args.first()?) != Some(Types::BYTES) { return None; }
        let empty = self.apply(PureOp::Empty, args.clone(), Types::BOOL);
        Some(self.apply(PureOp::Not, vec![empty], Types::BOOL))
    }

    pub fn apply(&mut self, op: PureOp, mut args: Vec<Value>, types: Types) -> Value {
        // Length and fixed post-loop subscripts do not require retaining
        // the complete updated column.
        if let Some(Value::Dynamic { id, .. }) = args.first() {
            if let Some(Expr::ScanOutput { scan, part: ScanPart::Column { .. } }) = self.nodes.get(id.0 as usize) {
                if op == PureOp::ArrayAt {
                    if let Ok(index) = args[1].small() {
                        let limit = crate::integer_limits::MEMORY_LIMIT as i64;
                        if !(-limit..limit).contains(&index) { return Value::Nil; }
                        let part = if index == -1 { ScanPart::Last } else { ScanPart::At(index as i32) };
                        return self.intern(Expr::ScanOutput { scan: scan.clone(), part }, types);
                    }
                } else if matches!(op, PureOp::ByteSize | PureOp::Empty) {
                    if let Some(id) = self.scan_source(scan) {
                        if let Expr::Scan { array, .. } = &self.nodes[id.0 as usize] {
                            args[0] = array.clone();
                        }
                    }
                }
            }
        }
        if let (PureOp::Equal, [value, Value::Symbol(name)] | [Value::Symbol(name), value]) = (op, args.as_slice()) {
            if let Some(result) = crate::arrays::objects::tree::symbol_test(self, value, name) {
                return Value::Bool(result);
            }
        }
        if let Some(value) = self.fold_selected_integer(op, &args) { return value; }
        if let [value] = args.as_slice() {
            if matches!(op, PureOp::ByteSize | PureOp::Empty | PureOp::CharacterLength) {
                if let Some(result) = crate::scalar_objects::measure(self, op, value) { return result; }
            }
            if op == PureOp::Truth && self::types(value) == Some(Types::BOOL) {
                return value.clone();
            }
            if op == PureOp::ByteSize {
                if let Some(bytes) = self.literal_bytes(value) {
                    return Value::int(bytes.len() as i64);
                }
            }
            if let PureOp::CountByte(needle) = op {
                if let Some(bytes) = self.literal_bytes(value) {
                    return Value::int(bytes.iter().filter(|&&byte| byte == needle).count() as i64);
                }
            }
            if matches!(op, PureOp::AsciiOnly | PureOp::ValidEncoding) {
                if let Some((bytes, encoding)) = self.literal_content(value) {
                    let valid = match (op, encoding) {
                        (PureOp::AsciiOnly, _) | (_, Encoding::Ascii) => bytes.is_ascii(),
                        (_, Encoding::Utf8) => std::str::from_utf8(&bytes).is_ok(),
                        (_, Encoding::Binary) => true,
                    };
                    return Value::Bool(valid);
                }
            }
            if matches!(op, PureOp::Empty | PureOp::CharacterLength) {
                if let Some((bytes, encoding)) = self.literal_content(value) {
                    if op == PureOp::Empty {
                        return Value::Bool(bytes.is_empty());
                    }
                    if encoding != Encoding::Utf8 || bytes.is_ascii() {
                        return Value::int(bytes.len() as i64);
                    }
                    if let Ok(text) = std::str::from_utf8(&bytes) {
                        return Value::int(text.chars().count() as i64);
                    }
                }
            }
            let known = |value: &Value| {
                if matches!(
                    value,
                    Value::Dynamic {
                        types: Types(0),
                        ..
                    }
                ) {
                    return None;
                }
                match op {
                    PureOp::IsNil => value.nil_known(),
                    PureOp::Truth => value.truth_known(),
                    PureOp::Not => value.truth_known().map(|truth| !truth),
                    _ => None,
                }
            };
            if let Some(truth) = known(value) {
                return Value::Bool(truth);
            }
            if matches!(op, PureOp::IsNil | PureOp::Truth | PureOp::Not)
                && crate::expr::types(value) == Some(Types::INT.union(Types::NIL))
            {
                if let Some(source) = crate::decimal_integer::source(self, value).cloned() {
                    return self.apply(op, vec![source], types);
                }
            }
            if let Value::Dynamic { id, .. } = value {
                if let Expr::Select { test, yes, no } = &self.nodes[id.0 as usize] {
                    if let (Some(yes), Some(no)) = (known(yes), known(no)) {
                        // A nil/truth test needs the selected type, so it need
                        // not materialize a deferred arbitrary-size Integer.
                        return self
                            .select(test.as_ref().clone(), Value::Bool(yes), Value::Bool(no))
                            .expect("Boolean select");
                    }
                }
            }
        }
        if matches!(op, PureOp::CharSlice | PureOp::ByteSliceOne) {
            let slice = match args.as_slice() {
                [source, start] => start.small().ok().map(|start| (source, start, 1, true)),
                [source, start, length] => start.small().ok().zip(length.small().ok())
                    .map(|(start, length)| (source, start, length, false)),
                _ => None,
            };
            if let Some((source, start, length, single)) = slice {
                if let Some((bytes, encoding)) = self.literal_content(source) {
                    let offsets = if op == PureOp::CharSlice
                        && encoding == Encoding::Utf8 && !bytes.is_ascii()
                    {
                        std::str::from_utf8(&bytes).ok().map(|text| {
                            text.char_indices().map(|(offset, _)| offset)
                                .chain(std::iter::once(bytes.len())).collect::<Vec<_>>()
                        })
                    } else {
                        None
                    };
                    if offsets.is_some() || op == PureOp::ByteSliceOne
                        || encoding != Encoding::Utf8 || bytes.is_ascii()
                    {
                        let size = offsets.as_ref().map_or(bytes.len(), |offsets| offsets.len() - 1) as i64;
                        let start = if start < 0 { start + size } else { start };
                        if start < 0 || start > size || length < 0 || single && start == size {
                            return Value::Nil;
                        }
                        let end = start + length.min(size - start);
                        let offset = |index: i64| {
                            let index = index as usize;
                            offsets.as_ref().map_or(index, |offsets| offsets[index])
                        };
                        let copy = self.fresh_copy(Value::Bytes(
                            bytes[offset(start)..offset(end)].to_vec().into(),
                        ));
                        return self.encoded(copy, encoding, Types::BYTES);
                    }
                }
            }
        }
        if let [source, Value::Integer(start), Value::Integer(length)] = args.as_slice() {
            if op == PureOp::Slice {
                use num_traits::ToPrimitive;
                if let (Some((bytes, encoding)), Some(start), Some(length)) = (
                    self.literal_content(source),
                    start.to_i64(),
                    length.to_i64(),
                ) {
                    let size = bytes.len() as i64;
                    let start = if start < 0 { start + size } else { start };
                    if start < 0 || start > size || length < 0 {
                        return Value::Nil;
                    }
                    let end = start + length.min(size - start);
                    let copy = self.fresh_copy(Value::Bytes(
                        bytes[start as usize..end as usize].to_vec().into(),
                    ));
                    return self.encoded(copy, encoding, Types::BYTES);
                }
            }
        }
        if let [left, right] = args.as_slice() {
            if op == PureOp::Greater {
                if let Some(nonempty) = self.positive_string_length(left, right) {
                    return nonempty;
                }
            }
            if op == PureOp::Equal {
                // This primitive already has built-in equality semantics.
                // Disjoint scalar tags decide it before predicate interning
                // erases the tags. In particular, do not force a deferred
                // decimal just to compare it with a String.
                if let (Some(a), Some(b)) = (self::types(left), self::types(right)) {
                    let scalars = Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL).union(Types::SYMBOL);
                    if a.0 != 0 && b.0 != 0 && !a.contains(b) && a.union(b).subset(scalars) {
                        return Value::Bool(false);
                    }
                }
                match (left, right) {
                    (Value::Class(_), other) | (other, Value::Class(_))
                        if self::types(other).is_some_and(|domain| domain.0 != 0) => return Value::Bool(false),
                    _ => {}
                }
            }
            if op == PureOp::Equal && matches!((left, right),
                (Value::Nil | Value::Bool(_), Value::Nil | Value::Bool(_))) {
                return Value::Bool(left == right);
            }
            if matches!(
                op,
                PureOp::Equal | PureOp::StartsWith | PureOp::EndsWith | PureOp::Include
            ) {
                if let (Some(left), Some(right)) =
                    (self.literal_bytes(left), self.literal_bytes(right))
                {
                    if left.is_ascii() && right.is_ascii() {
                        return Value::Bool(match op {
                            PureOp::Equal => left == right,
                            PureOp::StartsWith => left.starts_with(&right),
                            PureOp::EndsWith => left.ends_with(&right),
                            _ => {
                                right.is_empty()
                                    || left.windows(right.len()).any(|window| window == right)
                            }
                        });
                    }
                }
            }
            if matches!(
                op,
                PureOp::Equal
                    | PureOp::Less
                    | PureOp::LessEqual
                    | PureOp::Greater
                    | PureOp::GreaterEqual
            ) && self::types(left) == Some(Types::INT)
                && self::types(right) == Some(Types::INT)
            {
                if let Some(value) = self.compare_integers(op, left, right) {
                    return Value::Bool(value);
                }
            }
        }
        // Predicates consume content, not String allocation identity or path-refined type tags.
        if matches!(
            op,
            PureOp::Equal | PureOp::IsNil | PureOp::Truth | PureOp::Not
        ) {
            for value in &mut args {
                if let Some((bytes, _)) = self.literal_content(value).filter(|(bytes, encoding)| {
                    op != PureOp::Equal || *encoding == Encoding::Utf8 || bytes.is_ascii()
                }) {
                    *value = Value::Bytes(Rc::new(bytes));
                } else if let Value::Dynamic { id, .. } = value {
                    *value = Value::Dynamic {
                        id: *id,
                        types: Types(0),
                    };
                }
            }
        }
        let expr = Expr::Apply { op, args };
        if matches!(
            op,
            PureOp::Concat | PureOp::PathJoin
                | PureOp::Pad { .. }
                | PureOp::ToString
                | PureOp::Slice
                | PureOp::CharSlice
                | PureOp::ByteSliceOne
                | PureOp::Strip
                | PureOp::StringReverse
                | PureOp::StringScrub | PureOp::StringSuccessor
                | PureOp::MatchPrefix | PureOp::MatchSuffix | PureOp::MatchLastGroup
                | PureOp::StringDeleteEdge { .. }
                | PureOp::StringSplitLimit | PureOp::StringLines { .. }
                | PureOp::Sha256Hex
                | PureOp::Base64Encode { .. }
                | PureOp::Base64Decode { .. }
                | PureOp::PackInteger { .. }
                | PureOp::PackUnicode
                | PureOp::UnpackIntegers { .. }
                | PureOp::StringRepeat
                | PureOp::LStrip
                | PureOp::RStrip
                | PureOp::UnicodeCase { .. }
                | PureOp::ArrayJoin
                | PureOp::JoinWithEncoding
                | PureOp::Downcase
                | PureOp::CapitalizeAscii
                | PureOp::SwapcaseAscii
                | PureOp::Upcase
        ) {
            self.fresh(expr, types)
        } else {
            self.intern(expr, types)
        }
    }
    fn selected_boolean<'a>(&'a self, mut test: &'a Value, mut truth: bool, value: &Value) -> Option<bool> {
        let Value::Dynamic { id: value, types: Types::BOOL } = value else { return None };
        while let Value::Dynamic { id, .. } = test {
            if id == value {
                return Some(truth);
            }
            let Expr::Apply { op: op @ (PureOp::Truth | PureOp::Not), args } =
                self.nodes.get(id.0 as usize)? else { return None };
            truth ^= *op == PureOp::Not;
            test = &args[0];
        }
        None
    }

    pub fn select(&mut self, test: Value, mut yes: Value, mut no: Value) -> Result<Value, String> {
        // A branch that returns the tested Boolean already knows its value.
        // For a general Ruby value, its truth does not determine its value.
        if let Some(truth) = self.selected_boolean(&test, true, &yes)
            .or_else(|| self.integer_branch_implication(&test, true, &yes))
        {
            yes = Value::Bool(truth);
        }
        if let Some(truth) = self.selected_boolean(&test, false, &no)
            .or_else(|| self.integer_branch_implication(&test, false, &no))
        {
            no = Value::Bool(truth);
        }
        if yes == no {
            return Ok(yes);
        }
        if matches!(test, Value::Bool(_) | Value::Nil) {
            return Ok(if test.truth_known() == Some(true) { yes } else { no });
        }
        // Boolean materialization is a predicate, not a second control split.
        // Normalize it before interning so callers share the same value.
        match (&yes, &no) {
            (Value::Bool(true), Value::Bool(false)) =>
                return Ok(self.apply(PureOp::Truth, vec![test], Types::BOOL)),
            (Value::Bool(false), Value::Bool(true)) =>
                return Ok(self.apply(PureOp::Not, vec![test], Types::BOOL)),
            _ => (),
        }
        let types = types(&yes)
            .ok_or("join requires scalar values")?
            .union(types(&no).ok_or("join requires scalar values")?);
        let reference = if types.contains(Types::INSTANCE) {
            use crate::arrays::objects::live::shape;
            match (shape(self, &yes), shape(self, &no)) {
                (Some(a), Some(b)) if a == b => Some(a),
                (Some(a), None) if no == Value::Nil => Some(a),
                (None, Some(b)) if yes == Value::Nil => Some(b),
                _ => return Err("join changes instance layout".into()),
            }
        } else { None };
        let regions = match (self.heap_regions(&yes), self.heap_regions(&no)) {
            (Some(left), Some(right)) => Some(left.join(right)),
            (Some(regions), None) if no == Value::Nil => Some(regions.clone()),
            (None, Some(regions)) if yes == Value::Nil => Some(regions.clone()),
            _ => None,
        };
        let value = self.intern(Expr::Select { test: test.into(), yes, no }, types);
        if let Some(reference) = reference {
            crate::arrays::objects::live::bind(self, &value, reference);
        }
        if let Some(regions) = regions {
            self.set_heap_regions(&value, regions);
        }
        Ok(value)
    }
}
pub fn types(value: &Value) -> Option<Types> {
    match value {
        Value::Nil => Some(Types::NIL),
        Value::Bool(_) => Some(Types::BOOL),
        Value::Integer(_) => Some(Types::INT),
        Value::Bytes(_) => Some(Types::BYTES),
        Value::Dynamic { types, .. } => Some(*types),
        _ => None,
    }
}

impl Expressions {
    pub fn fresh(&mut self, expr: Expr, types: Types) -> Value {
        let id = ExprId(self.nodes.len() as u32);
        self.nodes.push(expr);
        if let Some(scope) = self.scope {
            self.scopes.insert(id, scope);
        }
        Value::Dynamic { id, types }
    }
    pub fn fresh_copy(&mut self, value: Value) -> Value {
        self.fresh(Expr::Copy { value }, Types::BYTES)
    }
    // The caller may mark additional strings as escaped when passing the
    // actuals. A closed body depends only on the older IDs it consulted.
    pub(crate) fn begin_escape_reads(&mut self, start: ExprId) {
        self.escape_reads.push((start, RefCell::default()));
    }

    pub(crate) fn end_escape_reads(&mut self) -> BTreeMap<ExprId, bool> {
        let (_, reads) = self.escape_reads.pop().unwrap();
        let reads = reads.into_inner();
        self.forward_escape_reads(&reads);
        reads
    }

    pub(crate) fn forward_escape_reads(&self, reads: &BTreeMap<ExprId, bool>) {
        if let Some((start, outer)) = self.escape_reads.last() {
            let mut outer = outer.borrow_mut();
            for (&id, &value) in reads.range(..*start) {
                outer.entry(id).or_insert(value);
            }
        }
    }

    fn observe_escape(&self, id: ExprId) {
        if let Some((start, reads)) = self.escape_reads.last() {
            if id < *start {
                reads.borrow_mut().entry(id).or_insert_with(|| self.escaped_strings.contains(&id));
            }
        }
    }

    fn string_escaped(&self, id: ExprId) -> bool {
        self.observe_escape(id);
        self.escaped_strings.contains(&id)
    }

    pub(crate) fn retry_facts(&self, start: ExprId, end: ExprId) -> PrefixFacts {
        let mut facts = self.prefix_facts(end);
        facts.escaped.retain(|&id| id >= start);
        facts
    }

    pub(crate) fn matches_escapes(&self, reads: &BTreeMap<ExprId, bool>) -> bool {
        reads.iter().all(|(id, expected)| self.escaped_strings.contains(id) == *expected)
    }

    // These IDs are private to the rolled-back attempt. Never unescape
    // an older string, even if the child did not depend on its content.
    pub(crate) fn isolate_retry(&mut self, start: ExprId, end: ExprId, facts: &PrefixFacts) {
        let later = self.escaped_strings.split_off(&end);
        self.escaped_strings.split_off(&start);
        self.escaped_strings.extend(facts.escaped.iter().copied());
        self.escaped_strings.extend(later);
        if self.nodes.len() == end.0 as usize {
            self.detach_after(start.0 as usize);
        }
    }

    pub(crate) fn borrow_string_parameter(&mut self, id: ExprId) {
        self.escaped_strings.insert(id);
    }

    pub(crate) fn note_string_escape(&mut self, value: &Value) {
        if !self.mutates_strings() {
            return;
        }
        let mut pending = vec![value.clone()];
        while let Some(Value::Dynamic { id, .. }) = pending.pop() {
            self.observe_escape(id);
            if !self.escaped_strings.insert(id) {
                continue;
            }
            match &self.nodes[id.0 as usize] {
                Expr::Snapshot { value, .. } | Expr::KnownBytes { value, .. } =>
                    pending.push(value.clone()),
                Expr::Select { yes, no, .. } =>
                    pending.extend([yes.clone(), no.clone()]),
                _ => {}
            }
        }
    }

    pub(crate) fn mutates_strings(&self) -> bool {
        self.shared_string_writes || self.shared_string_retags
    }

    pub(crate) fn mutable_string_content(&self, value: &Value) -> bool {
        if !self.shared_string_writes || !types(value).is_some_and(|domain| domain == Types(0) || domain.contains(Types::BYTES)) {
            return false;
        }
        let mut pending = vec![value];
        let mut seen = std::collections::BTreeSet::new();
        while let Some(value) = pending.pop() {
            let Value::Dynamic { id, .. } = value else { continue };
            // A Hash iterator yields the stored, frozen String for its key.
            // The value in the other field can still be mutated by an alias.
            if self.hash_pair_field(value, 0) { continue; }
            if !seen.insert(*id) {
                continue;
            }
            if self.string_escaped(*id) {
                return true;
            }
            match &self.nodes[id.0 as usize] {
                Expr::Field(_) | Expr::Encoded { request_input: true, .. } | Expr::TextInput | Expr::Body
                | Expr::Apply { op: PureOp::RequestRead { presence: false, .. }, .. }
                | Expr::HashLookup { contains: false, .. }
                | Expr::HashReadSlot { .. } | Expr::EachValue { shared: true, .. }
                | Expr::NativeValue { .. } | Expr::NativeErrorField { .. }
                | Expr::Parameter { .. } | Expr::HandlerValue { .. } | Expr::RegionValue { .. } => return true,
                Expr::LoadField { .. } | Expr::Apply { op: PureOp::ArrayAt, .. } => return true,
                Expr::Snapshot { value, .. } | Expr::KnownBytes { value, .. } => pending.push(value),
                Expr::Select { yes, no, .. } => pending.extend([yes, no]),
                _ => {}
            }
        }
        false
    }

    pub(crate) fn literal_prefix(&self, key: &Value) -> Vec<u8> {
        let mut current = key;
        while !self.mutable_string_content(current) {
            let Value::Dynamic { id, .. } = current else { break };
            match &self.nodes[id.0 as usize] {
                Expr::Apply { op: PureOp::Concat, args } => current = &args[0],
                Expr::Copy { value } | Expr::Encoded { value, .. } | Expr::Snapshot { value, .. } => current = value,
                _ => break,
            }
        }
        self.literal_bytes(current).unwrap_or_default()
    }

    pub fn literal_bytes(&self, value: &Value) -> Option<Vec<u8>> {
        self.literal_bytes_at(value, &mut 1024)
    }

    fn literal_bytes_at<'a>(&'a self, mut value: &'a Value, remaining: &mut usize) -> Option<Vec<u8>> {
        // A captured pointer can be narrowed after it was read. Keep that
        // proof through snapshots and encoding views of the same bytes.
        let is_string = types(value) == Some(Types::BYTES);
        while *remaining != 0 {
            *remaining -= 1;
            if self.mutable_string_content(value) {
                return None;
            }
            match value {
                Value::Bytes(b) => return Some(b.as_ref().clone()),
                Value::Dynamic { id, .. } => match self.nodes.get(id.0 as usize)? {
                    Expr::Copy { value: v } | Expr::Encoded { value: v, .. }
                    | Expr::Snapshot { value: v, .. } => value = v,
                    Expr::Select { yes, no, .. } if is_string && *no == Value::Nil => value = yes,
                    Expr::Select { yes, no, .. } if is_string && *yes == Value::Nil => value = no,
                    Expr::Apply { op: PureOp::ArrayAt, .. } if self.hash_pair_origin(value, 0).is_some() => {
                        let pair = self.hash_pair_origin(value, 0)?;
                        let Expr::HashPairParameter { ascii_keys, .. } = &self.nodes[pair.0 as usize] else { return None };
                        let [only] = ascii_keys.as_deref()?.as_slice() else { return None };
                        return Some(only.clone());
                    }
                    Expr::StringRange { value, start, end, inclusive, bytes } => {
                        let input = self.literal_bytes_at(value, remaining)?;
                        if !bytes && !input.is_ascii() { return None; }
                        let length = input.len() as i64;
                        let offset = |v: &Value, default| {
                            if *v == Value::Nil { return Some(default); }
                            let n = v.small().ok()?;
                            Some(if n < 0 { length + n } else { n })
                        };
                        let first = offset(start, 0)?;
                        if first < 0 || first > length { return None; }
                        let last = if **end == Value::Nil { length } else {
                            offset(end, length)?.saturating_add(i64::from(*inclusive))
                        }.clamp(first, length);
                        return Some(input[first as usize..last as usize].to_vec());
                    }
                    Expr::Apply { op: op @ (PureOp::Upcase | PureOp::Downcase | PureOp::CapitalizeAscii |
                        PureOp::SwapcaseAscii | PureOp::UnicodeCase { .. }), args } => {
                        let [input] = args.as_slice() else { return None; };
                        let mut bytes = self.literal_bytes_at(input, remaining)?;
                        crate::string_transforms::map_ascii_case(op, &mut bytes)?;
                        return Some(bytes);
                    }
                    Expr::Apply { op: PureOp::ToString, args } => return match args.as_slice() {
                        [Value::Nil] => Some(vec![]),
                        [Value::Bool(true)] => Some(b"true".to_vec()),
                        [Value::Bool(false)] => Some(b"false".to_vec()),
                        _ => None,
                    },
                    Expr::ClassName { display, .. } => return Some(display.as_bytes().to_vec()),
                    Expr::ResponseField { literal, .. } => return literal.as_deref().cloned(),
                    Expr::KnownBytes { bytes, .. } => return Some(bytes.as_ref().clone()),
                    Expr::Apply { op: PureOp::Concat, args } => {
                        let mut left = self.literal_bytes_at(&args[0], remaining)?;
                        left.extend(self.literal_bytes_at(&args[1], remaining)?);
                        return Some(left);
                    }
                    Expr::Apply { op: PureOp::RStrip, args } => {
                        let mut bytes = self.literal_bytes_at(&args[0], remaining)?;
                        if !bytes.is_ascii() { return None; }
                        while bytes.last().is_some_and(|byte|
                            matches!(byte, 0 | b'\t'..=b'\r' | b' ')) {
                            bytes.pop();
                        }
                        return Some(bytes);
                    }
                    _ => return None,
                },
                _ => return None,
            }
        }
        None
    }
}

impl Expressions {
    pub(crate) fn split_result(&self, value: &Value) -> Option<&Expr> {
        self.ordered_result(value).filter(|node| matches!(node, Expr::Split { .. } | Expr::SplitFields { .. }))
    }

    // A snapshot fixes execution order. Inspect the source to determine
    // the shape, but keep using the snapshot in the generated code.
    pub(crate) fn ordered_result(&self, value: &Value) -> Option<&Expr> {
        let Value::Dynamic { id, .. } = value else { return None };
        let mut node = self.nodes.get(id.0 as usize)?;
        while let Expr::Snapshot { value: Value::Dynamic { id, .. }, .. } = node {
            node = self.nodes.get(id.0 as usize)?;
        }
        Some(node)
    }

    // The snapshot fixes execution order. Bounds and demand belong to
    // the underlying operation, shared by all of its projections.
    pub(crate) fn scan_source(&self, value: &Value) -> Option<ExprId> {
        let Value::Dynamic { id, .. } = self.snapshot_source(value)? else { return None };
        matches!(self.nodes.get(id.0 as usize)?, Expr::Scan { .. }).then_some(*id)
    }

    fn snapshot_source(&self, value: &Value) -> Option<&Value> {
        let Value::Dynamic { id, .. } = value else { return None };
        match self.nodes.get(id.0 as usize)? {
            Expr::Snapshot { value, .. } => Some(value),
            _ => None,
        }
    }

    pub fn encoding(&self, value: &Value) -> Option<Encoding> {
        if let (true, Value::Dynamic { id, .. }) = (self.row_encodings, value) {
            if let Some(kind) = self.row_shapes.get(id) {
                return crate::host::string_encoding(kind);
            }
            if let Expr::HashLookup { hash, key, contains: false } = &self.nodes[id.0 as usize] {
                if let Some((_, Some(mode))) = self.row_column(hash, key) { return Some(mode); }
            }
        }
        if self.shared_string_retags && self.may_alias_retagged_string(value) {
            return None;
        }
        if let Some(source) = self.snapshot_source(value) {
            return self.encoding(source);
        }
        match value {
            Value::Bytes(_) => Some(Encoding::Utf8),
            Value::Dynamic { id, .. } => match &self.nodes[id.0 as usize] {
                Expr::Apply { op: PureOp::Sha256Hex | PureOp::Base64Encode { .. } | PureOp::PackUnicode, .. } => Some(Encoding::Utf8),
                Expr::Apply { op: PureOp::PackInteger { .. } | PureOp::Base64Decode { mode: 3 }, .. } =>
                    Some(Encoding::Binary),
                Expr::LoadField { row, field, modes } => match modes {
                    Some(modes) => modes.singleton(),
                    None => crate::arrays::objects::tree::encoding(self, row, field),
                },
                Expr::StringCharacter { value } => self.encoding(value),
                Expr::TextParameter(_) | Expr::CalendarTime { .. }
                | Expr::DiagnosticText { .. }
                | Expr::Apply {
                    op: PureOp::JoinEncodingError,
                    ..
                } => Some(Encoding::Utf8),
                Expr::ClassName { display, .. } => Some(if display.is_ascii() {
                    Encoding::Ascii
                } else {
                    Encoding::Utf8
                }),
                Expr::RegionValue { modes, .. } => modes.singleton(),
                Expr::HandlerValue { encoding, .. } => *encoding,
                Expr::NativeValue { encoding, .. } | Expr::NativeErrorField { encoding, .. } => *encoding,
                Expr::HostSlot { kind, .. } | Expr::WireField { kind, .. }
                    if types(value) == Some(Types::BYTES) => crate::host::string_encoding(kind),
                Expr::Encoded { encoding, .. } => Some(*encoding),
                Expr::KnownBytes { encoding, .. } => Some(*encoding),
                Expr::FiniteStringLookup { encoding, .. } => *encoding,
                Expr::Apply {
                    op: PureOp::NonAsciiOctet,
                    ..
                } => Some(Encoding::Binary),
                Expr::Parameter { encoding, .. } => *encoding,
                Expr::ResponseField { encoding, .. } => *encoding,
                Expr::HashLookup { hash, key, contains: false } => self.row_column(hash, key)?.1,
                Expr::HashReadSlot { encoding, .. } => *encoding,
                Expr::EachValue { encoding, .. } => *encoding,
                Expr::Iterate { mode: Iteration::ReverseReturn, body, .. } => self.encoding(body),
                Expr::TranslateAscii { value, unicode, .. } => self
                    .encoding(value)
                    .filter(|mode| !*unicode || *mode == Encoding::Utf8),
                Expr::MatchCapture { subject, .. } => self.encoding(subject),
                Expr::StringSplice { value, .. } | Expr::StringSetByte { value, .. } =>
                    self.encoding(value),
                Expr::Substitute { value, .. }
                | Expr::AsciiStringOp {
                    value, to: Some(_), ..
                } => self.encoding(value),
                Expr::Apply {
                    op: PureOp::ArrayAt,
                    args,
                } => self
                    .pair(&args[0])
                    .and_then(|pair| {
                        let index = args[1].small().ok()?;
                        (if index < 0 { index + 2 } else { index })
                            .try_into()
                            .ok()
                            .and_then(|index: usize| {
                                pair.get(index).and_then(|(_, encoding)| *encoding)
                            })
                    })
                    .or_else(|| self.element(&args[0]).and_then(|(_, encoding)| encoding)),
                Expr::Field(_) | Expr::TextInput | Expr::Body => Some(Encoding::Utf8),
                // A computed key can return the same String as a literal
                // field whose encoding was changed by String#replace.
                Expr::Apply { op: PureOp::RequestRead { encoding, presence: false }, .. } =>
                    (!(self.shared_string_writes && self.shared_string_retags)).then_some(*encoding),
                Expr::Copy { value } | Expr::StringRange { value, .. } => self.encoding(value),
                Expr::Fold { initial, body, .. } => join_element_types(
                    (types(initial)?, self.encoding(initial)), (types(body)?, self.encoding(body)),
                ).1,
                Expr::Select { yes, no, .. } => {
                    let a = self.encoding(yes);
                    if yes == &Value::Nil {
                        self.encoding(no)
                    } else if no == &Value::Nil || a == self.encoding(no) {
                        a
                    } else {
                        None
                    }
                }
                Expr::Apply {
                    op:
                        PureOp::Slice
                        | PureOp::CharSlice
                        | PureOp::ByteSliceOne
                        | PureOp::Strip
                        | PureOp::StringReverse
                        | PureOp::StringScrub | PureOp::StringSuccessor
                        | PureOp::MatchPrefix | PureOp::MatchSuffix | PureOp::MatchLastGroup
                        | PureOp::StringDeleteEdge { .. }
                        | PureOp::StringRepeat
                        | PureOp::LStrip
                        | PureOp::RStrip
                        | PureOp::UnicodeCase { .. }
                        | PureOp::Downcase
                        | PureOp::CapitalizeAscii
                        | PureOp::SwapcaseAscii
                        | PureOp::Pad { .. }
                        | PureOp::Upcase,
                    args,
                } => self.encoding(&args[0]),
                Expr::Apply { op: PureOp::StringNeedleSlice, args } => self.encoding(&args[1]),
                Expr::Apply {
                    op: PureOp::ToString,
                    args,
                } if types(&args[0]).is_some_and(|t| !t.contains(Types::BYTES)) => {
                    Some(Encoding::Ascii)
                }
                Expr::Apply {
                    op: PureOp::Concat | PureOp::PathJoin,
                    args,
                } => {
                    let a = self.encoding(&args[0]);
                    if a.is_some() && a == self.non_ascii_encoding(&args[1])
                        || self.ascii_known(&args[1])
                    {
                        a
                    } else {
                        None
                    }
                }
                _ => None,
            },
            _ => None,
        }
    }

    pub(crate) fn may_alias_retagged_string(&self, value: &Value) -> bool {
        if types(value).is_some_and(|types| types != Types(0) && !types.contains(Types::BYTES)) {
            return false;
        }
        if crate::heap_strings::collection_value(self, value) {
            return true;
        }
        let mut pending = vec![value];
        let mut seen = std::collections::BTreeSet::new();
        while let Some(value) = pending.pop() {
            let Value::Dynamic { id, types } = value else { continue };
            if !types.contains(Types::BYTES) || !seen.insert(*id) {
                continue;
            }
            if self.string_escaped(*id) {
                return true;
            }
            match &self.nodes[id.0 as usize] {
                Expr::LoadField { .. } | Expr::HandlerValue { shared_heap_read: true, .. } => return true,
                Expr::Snapshot { value, .. } | Expr::KnownBytes { value, .. } => pending.push(value),
                Expr::Select { yes, no, .. } => pending.extend([yes, no]),
                _ => {}
            }
        }
        false
    }
    pub fn ascii_known(&self, value: &Value) -> bool {
        crate::ascii_outputs::proven(self, value, |_| false)
    }

    /// The encoding of a String conditional on its containing a non-ASCII byte.
    pub fn non_ascii_encoding(&self, value: &Value) -> Option<Encoding> {
        if self.shared_string_retags && self.may_alias_retagged_string(value) {
            return self.encoding(value);
        }
        if let Some(source) = self.snapshot_source(value) {
            return self.non_ascii_encoding(source);
        }
        if let Some(encoding) = self.encoding(value) {
            return Some(encoding);
        }
        let Value::Dynamic { id, .. } = value else {
            return None;
        };
        match &self.nodes[id.0 as usize] {
            Expr::Apply {
                op: PureOp::Concat | PureOp::PathJoin,
                args,
            } => {
                let a = &args[0];
                let b = &args[1];
                if self.ascii_known(a) {
                    self.non_ascii_encoding(b)
                } else if self.ascii_known(b) {
                    self.non_ascii_encoding(a)
                } else {
                    let mode = self.non_ascii_encoding(a);
                    (mode == self.non_ascii_encoding(b))
                        .then_some(mode)
                        .flatten()
                }
            }
            Expr::Apply {
                op: PureOp::ArrayJoin,
                args,
            } => {
                let (types, encoding) = self.element(&args[0])?;
                // A nonempty runtime join uses the represented element
                // encoding. Its empty result is ASCII, regardless of that tag.
                if types == Types::BYTES {
                    encoding
                } else {
                    None
                }
            }
            Expr::TranslateAscii { unicode: true, .. } => Some(Encoding::Utf8),
            // nil.to_s has a distinct tag, but its empty bytes cannot
            // select a different encoding when appended to a String.
            Expr::Apply { op: PureOp::ToString, args }
                if types(&args[0]) == Some(Types::OPTIONAL_BYTES) =>
                    self.non_ascii_encoding(&args[0]),
            Expr::Copy { value } => self.non_ascii_encoding(value),
            Expr::ScanRead { non_ascii, .. } | Expr::HandlerValue { non_ascii, .. } => *non_ascii,
            Expr::Select { .. } => self.string_facts(value).non_ascii_tag(),
            _ => None,
        }
    }

    pub fn element_valid(&self, value: &Value) -> bool {
        if let Some(source) = self.snapshot_source(value) {
            return self.element_valid(source);
        }
        let Value::Dynamic { id, .. } = value else {
            return false;
        };
        match &self.nodes[id.0 as usize] {
            Expr::Apply { op: PureOp::StringLines { .. }, args } => self.known_valid(&args[0]),
            Expr::StringUnits { value, mode } =>
                *mode != StringUnitKind::Character || self.known_valid(value),
            Expr::Split { .. } | Expr::SplitFields { .. } | Expr::TextLoop { .. }
            | Expr::Apply { op: PureOp::StringSplitLimit, .. } => true,
            Expr::ArrayParameter { valid, .. } => *valid,
            Expr::ArrayLiteral { items } => items
                .iter()
                .all(|item| *item == Value::Nil || self.known_valid(item)),
            Expr::BacktracePrefix { tail, .. } => *tail == Value::Nil || self.element_valid(tail),
            Expr::ReadBacktrace { value } => self.element_valid(value),
            Expr::ArrayConcat { left, right } | Expr::BacktraceConcat { left, right } => {
                self.element_valid(left) && self.element_valid(right)
            }
            Expr::ArrayCopy { value } | Expr::ArrayWindow { array: value, .. } => self.element_valid(value),
            Expr::ArrayEdit { array, edit } => match edit.as_ref() {
                ArrayEdit::Clear => true,
                ArrayEdit::Pop | ArrayEdit::Reverse | ArrayEdit::UniqueIntegers | ArrayEdit::Rotate(_) =>
                    self.element_valid(array),
                ArrayEdit::Append(values) => self.element_valid(array) && self.element_valid(values),
                ArrayEdit::Replace(value) => self.element_valid(value),
                ArrayEdit::Set { item, .. } => self.element_valid(array)
                    && (!types(item).is_some_and(|ty| ty.contains(Types::BYTES)) || self.known_valid(item)),
                ArrayEdit::Splice { replacement, .. } => self.element_valid(array)
                    && replacement.as_ref().is_none_or(|value| self.element_valid(value)),
            },
            Expr::ArrayWithPrefix { original, prefix } => {
                self.element_valid(original) && self.element_valid(prefix)
            }
            Expr::Iterate {
                mode: Iteration::Map | Iteration::MapPrefix | Iteration::MapLive(_),
                body,
                ..
            } => self.known_valid(body),
            Expr::Iterate {
                mode: Iteration::Select | Iteration::Reject | Iteration::Compact,
                array,
                ..
            } => self.element_valid(array),
            Expr::Select { yes, no, .. } => self.element_valid(yes) && self.element_valid(no),
            _ => false,
        }
    }
    pub(crate) fn row_column(&self, hash: &Value, key: &Value) -> Option<(Types, Option<Encoding>)> {
        let crate::host::Scalar::StringMap(map) = self.wire_shape(hash)? else { return None };
        if map.columns.is_empty() { return None; }
        map.column(&self.literal_bytes(key)?)
    }

    pub fn wire_shape(&self, value: &Value) -> Option<&crate::host::Scalar> {
        if let Some(source) = self.snapshot_source(value) {
            return self.wire_shape(source);
        }
        let Value::Dynamic { id, .. } = value else {
            return None;
        };
        match self.nodes.get(id.0 as usize)? {
            Expr::HeapParameter { .. } => self.row_shapes.get(id),
            Expr::ArrayCopy { value } | Expr::ReadBacktrace { value } => self.wire_shape(value),
            Expr::ArrayConcat { left, right } => {
                let shape = self.wire_shape(left)?;
                (matches!(shape, crate::host::Scalar::List(_))
                    && self.wire_shape(right) == Some(shape)).then_some(shape)
            }
            Expr::SpanPairs { .. }
            | Expr::FiniteMatch { spans: true, .. }
            | Expr::DotStarSpans { .. }
            | Expr::LineLiteralSpans { .. } | Expr::WordSlashSpans { .. }
            | Expr::SplitSpans { .. }
            | Expr::PrefixCaptureSpans { .. } | Expr::AffixCaptureSpans { .. } | Expr::ByteMaskSpans { .. }
            | Expr::LookaheadSpans { .. }
            | Expr::DfaSpans { .. } => Some(crate::regexp::span_pairs_shape()),
            Expr::HostSlot { kind, .. } | Expr::WireField { kind, .. } => {
                Some(crate::host::unwrapped(kind))
            }
            Expr::Apply {
                op: PureOp::ArrayAt,
                args,
            } => {
                if let crate::host::Scalar::List(element) = self.wire_shape(&args[0])? {
                    Some(crate::host::unwrapped(element))
                } else {
                    None
                }
            }
            _ => None,
        }
    }
    pub fn is_span_list(&self, value: &Value) -> bool {
        matches!(value, Value::Dynamic { id, .. } if matches!(self.nodes.get(id.0 as usize),
            Some(Expr::SpanPairs { .. } | Expr::SplitSpans { .. } | Expr::FiniteMatch { spans: true, .. } | Expr::DotStarSpans { .. } | Expr::LineLiteralSpans { .. } | Expr::WordSlashSpans { .. } | Expr::PrefixCaptureSpans { .. } | Expr::AffixCaptureSpans { .. } | Expr::ByteMaskSpans { .. } | Expr::LookaheadSpans { .. } | Expr::DfaSpans { .. })))
    }
    /// A successful regexp search contains the full match at slot zero.
    /// Other captures may be absent. Each participating span has two offsets.
    /// Lower bound for a position known to lie in this exact Array
    /// version. A search result only has this property on its Integer arm.
    pub(crate) fn array_position(&self, array: &Value, index: &Value) -> Option<u32> {
        let Value::Dynamic { id, types: Types::INT } = index else { return None };
        match &self.nodes[id.0 as usize] {
            Expr::IterationIndex { array: rows, .. }
                if matches!(array, Value::Dynamic { id, .. } if id == rows) => Some(0),
            Expr::Iterate { array: rows, mode: Iteration::FindPosition { first }, .. }
                if rows == array => Some(*first),
            _ => None,
        }
    }

    pub(crate) fn span_element(&self, array: &Value, index: &Value) -> Option<Types> {
        let i = index.small().ok()?;
        if i == 0 && self.is_span_list(array) {
            Some(Types::ARRAY)
        } else if (-2..2).contains(&i) && self.is_span_pair(array) {
            Some(Types::INT)
        } else {
            None
        }
    }
    pub fn is_span_pair(&self, value: &Value) -> bool {
        let Value::Dynamic { id, .. } = value else {
            return false;
        };
        if let Some(Expr::ArrayCopy { value }) = self.nodes.get(id.0 as usize) {
            return self.is_span_pair(value);
        }
        let Some(Expr::Apply {
            op: PureOp::ArrayAt,
            args,
        }) = self.nodes.get(id.0 as usize)
        else {
            return false;
        };
        self.is_span_list(&args[0])
    }
    pub fn element(&self, array: &Value) -> Option<(Types, Option<Encoding>)> {
        if let Some(source) = self.snapshot_source(array) {
            return self.element(source);
        }
        let Value::Dynamic { id, .. } = array else {
            return None;
        };
        if let Some(crate::host::Scalar::List(kind)) = self.wire_shape(array) {
            return Some((
                crate::host::value_type(kind),
                crate::host::string_encoding(kind),
            ));
        }
        match self.nodes.get(id.0 as usize)? {
            Expr::ScanOutput { part: ScanPart::Column { element, encoding }, .. } => Some((*element, *encoding)),
            Expr::HashShiftSlot { values, keys, .. }
            | Expr::HashSearch { kind: HashLookupKind::Assoc | HashLookupKind::Rassoc, values, keys, .. } =>
                Some((keys.union(*values), None)),
            Expr::HashPairs { .. } => Some((Types::ARRAY, None)),
            Expr::HashValues { values, .. } => Some((*values, None)),
            Expr::Flatten { value, depth } => {
                if *depth != 0 {
                    let [left, right] = self.element_pair(value)?;
                    return Some(join_element_types(left, right));
                }
                self.element(value)
            }
            Expr::Apply { op: PureOp::ArrayAt, args } =>
                self.element_pair(&args[0]).map(|[left, right]| join_element_types(left, right)),
            Expr::Apply { op: PureOp::UnpackIntegers { .. }, .. } =>
                Some((Types::INT.union(Types::NIL), None)),
            Expr::Apply { op: PureOp::StringSplitLimit | PureOp::StringLines { .. }, args } =>
                Some((Types::BYTES, self.encoding(&args[0]))),
            Expr::StringUnits { value, mode: StringUnitKind::Character } =>
                Some((Types::BYTES, self.encoding(value))),
            Expr::StringUnits { .. } => Some((Types::INT, None)),
            Expr::ArrayCopy { value } | Expr::ArrayWindow { array: value, .. }
            | Expr::Snapshot { value, .. } => self.element(value),
            Expr::SharedArrayContents { element, .. } => Some((*element, None)),
            Expr::HandlerValue { element, .. } => *element,
            Expr::NativeValue { field: 3, .. } | Expr::NativeErrorField { field: 3, .. } =>
                Some((Types::BYTES, Some(Encoding::Utf8))),
            Expr::NativeValue { field: 0, array_values: Some(values), .. }
            | Expr::CollectionSlot { values: Some(values), .. }
            | Expr::HeapParameter { values } => Some((*values, None)),
            Expr::EachArray { element, encoding, .. }
            | Expr::ArrayParameter { element, encoding, .. } => Some((*element, *encoding)),
            Expr::HashPairParameter { values, ascii_keys, keys } => Some((values.union(if ascii_keys.is_some() { Types::BYTES } else { *keys }), None)),
            Expr::EachValue { pair: Some([first, second]), .. } =>
                Some(join_element_types(*first, *second)),
            Expr::ArrayLiteral { items } => items.iter().try_fold((Types(0), None), |acc, item| {
                Some(join_element_types(acc, (types(item)?, self.encoding(item))))
            }),
            Expr::BacktracePrefix { items, tail, .. } => {
                let prefix = if items.is_empty() {
                    (Types(0), None)
                } else {
                    (Types::BYTES, Some(Encoding::Utf8))
                };
                if *tail == Value::Nil {
                    Some(prefix)
                } else {
                    Some(join_element_types(prefix, self.element(tail)?))
                }
            }
            Expr::ReadBacktrace { value } => self.element(value),
            Expr::ArrayConcat { left, right } | Expr::BacktraceConcat { left, right } => Some(join_element_types(
                self.element(left)?,
                self.element(right)?,
            )),
            Expr::ArrayEdit { array, edit } => match edit.as_ref() {
                ArrayEdit::Clear => Some((Types(0), None)),
                ArrayEdit::Pop | ArrayEdit::Reverse | ArrayEdit::UniqueIntegers | ArrayEdit::Rotate(_) => self.element(array),
                ArrayEdit::Append(values) => Some(join_element_types(self.element(array)?, self.element(values)?)),
                ArrayEdit::Replace(value) => self.element(value),
                ArrayEdit::Set { may_gap, item, .. } => {
                    let (mut ty, encoding) = join_element_types(
                        self.element(array)?, (types(item)?, self.encoding(item)),
                    );
                    if *may_gap {
                        ty = ty.union(Types::NIL);
                    }
                    Some((ty, encoding))
                }
                ArrayEdit::Splice { replacement, may_gap, .. } => {
                    let (mut types, encoding) = match replacement {
                        Some(value) => join_element_types(self.element(array)?, self.element(value)?),
                        None => self.element(array)?,
                    };
                    if *may_gap {
                        types = types.union(Types::NIL);
                    }
                    Some((types, encoding))
                }
            },
            Expr::ArrayWithPrefix { original, prefix } => Some(join_element_types(
                self.element(original)?,
                self.element(prefix)?,
            )),
            Expr::CaptureList { subject, .. } => {
                Some((Types::OPTIONAL_BYTES, self.encoding(subject)))
            }
            Expr::StackEmpty { encoding } | Expr::StackParameter { encoding } => {
                Some((Types::BYTES, Some(*encoding)))
            }
            Expr::StackPush { stack, .. } | Expr::StackPop { stack } => self.element(stack),
            Expr::Fold { initial, .. } => self.element(initial),
            Expr::Split { value, .. } => Some((Types::BYTES, self.encoding(value))),
            Expr::SplitFields { encoding, .. } => Some((Types::BYTES, Some(*encoding))),
            Expr::TextLoop { program, .. } => Some((Types::BYTES, program.binary.then_some(Encoding::Binary))),
            Expr::Iterate {
                array, body, mode, ..
            } => match mode {
                Iteration::Map | Iteration::MapPrefix | Iteration::MapLive(_) => {
                    Some((types(body)?, self.encoding(body)))
                }
                Iteration::Select | Iteration::Reject => self.element(array),
                Iteration::Compact => {
                    let (ty, encoding) = self.element(array)?;
                    Some((Types(ty.0 & !Types::NIL.0), encoding))
                }
                _ => None,
            },
            Expr::Select { yes, no, .. } => {
                let (left, left_encoding) = self.element(yes)?;
                let (right, right_encoding) = self.element(no)?;
                Some((
                    left.union(right),
                    (left_encoding == right_encoding)
                        .then_some(left_encoding)
                        .flatten(),
                ))
            }
            _ => None,
        }
    }

    pub fn pair(&self, value: &Value) -> Option<PairShape> {
        if let Some(source) = self.snapshot_source(value) {
            return self.pair(source);
        }
        let Value::Dynamic { id, .. } = value else {
            return None;
        };
        match self.nodes.get(id.0 as usize)? {
            Expr::Parameter { pair, .. } => *pair,
            Expr::HashShiftSlot { values, keys, .. }
            | Expr::HashSearch { kind: HashLookupKind::Assoc | HashLookupKind::Rassoc, values, keys, .. } =>
                Some([(*keys, None), (*values, None)]),
            Expr::HashPairParameter { values, ascii_keys, keys } => Some([(if ascii_keys.is_some() { Types::BYTES } else { *keys }, None), (*values, None)]),
            Expr::EachValue { pair, .. } => *pair,
            Expr::ArrayLiteral { items } => {
                let [first, second] = items.as_slice() else {
                    return None;
                };
                Some([
                    (types(first)?, self.encoding(first)),
                    (types(second)?, self.encoding(second)),
                ])
            }
            Expr::Apply {
                op: PureOp::ArrayAt,
                args,
            } => self.element_pair(&args[0]),
            _ => None,
        }
    }

    pub fn element_pair(&self, array: &Value) -> Option<PairShape> {
        if let Some(source) = self.snapshot_source(array) {
            return self.element_pair(source);
        }
        if let Some(crate::host::Scalar::List(element)) = self.wire_shape(array) {
            if let crate::host::Scalar::Tuple(fields) = element.as_ref() {
                let [first, second] = fields.as_slice() else { return None };
                let field = |kind: &crate::host::Scalar| {
                    (crate::host::value_type(kind), crate::host::string_encoding(kind))
                };
                return Some([field(first), field(second)]);
            }
        }
        let Value::Dynamic { id, .. } = array else {
            return None;
        };
        match self.nodes.get(id.0 as usize)? {
            Expr::HashPairs { values, keys, .. } => Some([(*keys, None), (*values, None)]),
            Expr::Flatten { value, depth: 0 } => self.element_pair(value),
            Expr::EachArray { pair, .. } => *pair,
            _ => None,
        }
    }

    pub(crate) fn private_pairs(&self, value: &Value) -> bool {
        if let Some(source) = self.snapshot_source(value) {
            return self.private_pairs(source);
        }
        let Value::Dynamic { id, .. } = value else {
            return false;
        };
        if let Expr::Flatten { value, depth: 0 } = &self.nodes[id.0 as usize] {
            return self.private_pairs(value);
        }
        matches!(
            self.nodes[id.0 as usize],
            Expr::HashPairs { .. } |
            Expr::EachArray {
                private_pairs: true,
                ..
            }
        )
    }

    pub(crate) fn shared_string(&self, value: &Value, budget: u8) -> bool {
        if let Some(source) = self.snapshot_source(value) {
            return self.shared_string(source, budget);
        }
        if budget == 0 {
            return true;
        }
        let Value::Dynamic { id, .. } = value else {
            return false;
        };
        match &self.nodes[id.0 as usize] {
            Expr::Field(_) | Expr::Apply { op: PureOp::RequestRead { presence: false, .. }, .. }
            | Expr::HashLookup {
                contains: false, ..
            }
            | Expr::LoadField { .. }
            | Expr::HashReadSlot { owned_string: false, .. }
            | Expr::HandlerValue { shared_heap_read: true, .. }
            | Expr::EachValue { shared: true, .. }
            | Expr::NativeValue { field: 0, .. } => true,
            Expr::Apply {
                op: PureOp::ArrayAt,
                args,
            } => self.shared_pair(&args[0], budget - 1),
            Expr::Encoded { value, .. } | Expr::KnownBytes { value, .. } =>
                self.shared_string(value, budget - 1),
            Expr::Select { yes, no, .. } => {
                self.shared_string(yes, budget - 1) || self.shared_string(no, budget - 1)
            }
            Expr::Fold { array, initial, body, .. } => {
                matches!(array, Value::Dynamic { id, .. }
                    if matches!(self.nodes[id.0 as usize], Expr::SharedArrayContents { .. }))
                    || self.shared_string(initial, budget - 1) || self.shared_string(body, budget - 1)
            }
            _ => false,
        }
    }

    fn shared_pair(&self, value: &Value, budget: u8) -> bool {
        if let Some(source) = self.snapshot_source(value) {
            return self.shared_pair(source, budget);
        }
        if budget == 0 {
            return true;
        }
        let Value::Dynamic { id, .. } = value else {
            return false;
        };
        match &self.nodes[id.0 as usize] {
            Expr::Parameter { private_pair, .. } => *private_pair,
            Expr::HashPairParameter { .. } => true,
            Expr::Apply {
                op: PureOp::ArrayAt,
                args,
            } => self.private_pairs(&args[0]),
            Expr::HashPairs { .. } | Expr::Flatten { .. } => true,
            Expr::EachArray { shared: false, private_strings: true, .. } => true,
            Expr::ArrayEdit { .. } | Expr::ArrayWindow { .. } | Expr::ArrayConcat { .. } | Expr::Split { .. }
            | Expr::SplitFields { .. } | Expr::Iterate { .. } | Expr::ArrayWithPrefix { .. }
            | Expr::ArrayParameter { .. } => true,
            Expr::ArrayCopy { value } => self.shared_pair(value, budget - 1),
            Expr::Select { yes, no, .. } => {
                self.shared_pair(yes, budget - 1) || self.shared_pair(no, budget - 1)
            }
            _ => false,
        }
    }
    pub fn encoded(&mut self, value: Value, encoding: Encoding, types: Types) -> Value {
        self.intern(Expr::Encoded { value, encoding, request_input: false }, types)
    }

    /// Recover the original pair through the ordered-read snapshot.
    pub(crate) fn hash_api_pair(&self, value: &Value) -> Option<ExprId> {
        let Value::Dynamic { id, .. } = value else { return None };
        match &self.nodes[id.0 as usize] {
            Expr::HashShiftSlot { .. }
            | Expr::HashSearch { kind: HashLookupKind::Assoc | HashLookupKind::Rassoc, .. } => Some(*id),
            Expr::Snapshot { value, .. } => self.hash_api_pair(value),
            _ => None,
        }
    }

    pub(crate) fn hash_pair_origin(&self, value: &Value, index: i64) -> Option<ExprId> {
        let Value::Dynamic { id, .. } = value else { return None };
        let Expr::Apply { op: PureOp::ArrayAt, args } = &self.nodes[id.0 as usize] else { return None };
        let [Value::Dynamic { id, .. }, at] = args.as_slice() else { return None };
        (*at == Value::int(index) && matches!(self.nodes[id.0 as usize], Expr::HashPairParameter { .. }))
            .then_some(*id)
    }

    pub(crate) fn hash_pair_field(&self, value: &Value, index: i64) -> bool {
        self.hash_pair_origin(value, index).is_some()
    }
}
pub(crate) fn join_element_types(
    (left, left_encoding): (Types, Option<Encoding>),
    (right, right_encoding): (Types, Option<Encoding>),
) -> (Types, Option<Encoding>) {
    let encoding = if !left.contains(Types::BYTES) {
        right_encoding
    } else if !right.contains(Types::BYTES) || left_encoding == right_encoding {
        left_encoding
    } else {
        None
    };
    (left.union(right), encoding)
}

impl Expressions {
    pub fn literal_content(&self, value: &Value) -> Option<(Vec<u8>, Encoding)> {
        if self.mutable_string_content(value) {
            return None;
        }
        match value {
            Value::Bytes(b) => Some((b.as_ref().clone(), Encoding::Utf8)),
            Value::Dynamic { id, .. } => match self.nodes.get(id.0 as usize)? {
                Expr::Copy { value } | Expr::Snapshot { value, frozen: true, .. } => self.literal_content(value),
                Expr::KnownBytes { bytes, encoding, .. } => Some((bytes.as_ref().clone(), *encoding)),
                // nil and booleans return frozen US-ASCII strings. Keep the
                // object itself for identity and mutation checks.
                Expr::Apply { op: PureOp::ToString, .. } =>
                    self.literal_bytes(value).map(|bytes| (bytes, Encoding::Ascii)),
                Expr::ResponseField { literal: Some(bytes), encoding: Some(encoding), .. } =>
                    Some((bytes.as_ref().clone(), *encoding)),
                Expr::ClassName { display, .. } => Some((
                    display.as_bytes().to_vec(),
                    if display.is_ascii() {
                        Encoding::Ascii
                    } else {
                        Encoding::Utf8
                    },
                )),
                Expr::Encoded { value, encoding, .. } => {
                    self.literal_content(value).map(|(b, _)| (b, *encoding))
                }
                Expr::Apply {
                    op: PureOp::Concat,
                    args,
                } => {
                    let (mut left, left_encoding) = self.literal_content(&args[0])?;
                    let (right, right_encoding) = self.literal_content(&args[1])?;
                    if left_encoding != right_encoding && !right.is_ascii() {
                        return None;
                    }
                    left.extend(right);
                    Some((left, left_encoding))
                }
                _ => None,
            },
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn immutable_string_conversions_fold_content_and_keep_their_identity() {
        let mut arena = Expressions::default();
        for (operand, expected) in [(Value::Nil, ""), (Value::Bool(true), "true"), (Value::Bool(false), "false")] {
            let string = arena.intern(Expr::Apply { op: PureOp::ToString, args: vec![operand] }, Types::BYTES);
            assert_eq!(arena.literal_content(&string), Some((expected.as_bytes().to_vec(), Encoding::Ascii)));
            assert_eq!(arena.apply(PureOp::Empty, vec![string], Types::BOOL), Value::Bool(expected.is_empty()));
        }
    }

    #[test]
    fn host_text_requires_valid_bytes_even_after_retagging() {
        let mut arena = Expressions::default();
        let field = arena.intern(Expr::Field(b"X".to_vec()), Types::BYTES);
        assert!(!arena.known_utf8_bytes(&field));
        arena.request_fields_utf8 = true;
        let binary = arena.encoded(field.clone(), Encoding::Binary, Types::BYTES);
        let joined = arena.intern(Expr::Apply {
            op: PureOp::Concat, args: vec![binary.clone(), Value::Bytes(Rc::new("沖縄".as_bytes().to_vec()))],
        }, Types::BYTES);
        assert!(arena.known_utf8_bytes(&joined));
        for (value, bytes, valid) in [(field.clone(), false, true), (field, true, false), (binary, false, false)] {
            let slice = arena.intern(Expr::StringRange {
                value, start: Value::int(0), end: Rc::new(Value::int(1)), inclusive: false, bytes,
            }, Types::BYTES);
            assert_eq!(arena.known_utf8_bytes(&slice), valid);
        }
        let invalid = arena.encoded(Value::Bytes(Rc::new(vec![0xff])), Encoding::Binary, Types::BYTES);
        assert!(arena.known_valid(&invalid));
        assert!(!arena.known_utf8_bytes(&invalid));
        let retagged = arena.encoded(invalid, Encoding::Utf8, Types::BYTES);
        assert!(!arena.known_utf8_bytes(&retagged));
        let altered = arena.intern(Expr::StringSetByte {
            value: joined.clone(), index: Value::int(0), byte: Value::int(255),
        }, Types::BYTES);
        assert!(!arena.known_utf8_bytes(&altered));
        arena.shared_string_writes = true;
        assert!(!arena.known_utf8_bytes(&joined));
    }

    #[test]
    fn integer_choices_preserve_overflow_and_string_identity() {
        let mut arena = Expressions::default();
        let test = arena.intern(Expr::Field(b"X".to_vec()), Types::OPTIONAL_BYTES);
        let choice = arena.select(test.clone(), Value::int(7), Value::int(-2)).unwrap();
        let sum = arena.apply(PureOp::Add, vec![choice.clone(), Value::int(1)], Types::INT);
        assert_eq!(sum, arena.select(test.clone(), Value::int(8), Value::int(-1)).unwrap());
        let first = arena.apply(PureOp::ToString, vec![choice.clone()], Types::BYTES);
        let second = arena.apply(PureOp::ToString, vec![choice], Types::BYTES);
        assert_ne!(first, second);
        assert_eq!(arena.encoding(&first), Some(Encoding::Ascii));

        let high = Value::int(crate::integer_limits::MAXIMUM as i64);
        let near_limit = arena.select(test, high, Value::int(0)).unwrap();
        assert!(arena.fold_selected_integer(PureOp::Add, &[near_limit, Value::int(1)]).is_none());
    }

    #[test]
    fn the_tested_boolean_is_constant_on_the_selected_arm() {
        let mut arena = Expressions::default();
        let parameter = Expr::Parameter { encoding: None, valid: false, pair: None, private_pair: false };
        let optional = arena.fresh(parameter.clone(), Types::BOOL.union(Types::NIL));
        let Value::Dynamic { id, .. } = optional else { unreachable!() };
        let boolean = Value::Dynamic { id, types: Types::BOOL };
        let truth = arena.apply(PureOp::Truth, vec![optional.clone()], Types::BOOL);
        let not = arena.apply(PureOp::Not, vec![optional.clone()], Types::BOOL);
        let other = arena.fresh(parameter, Types::BOOL);

        let expected = arena.select(truth.clone(), Value::Bool(true), other.clone()).unwrap();
        assert_eq!(arena.select(truth.clone(), boolean.clone(), other.clone()).unwrap(), expected);
        let expected = arena.select(not.clone(), other.clone(), Value::Bool(true)).unwrap();
        assert_eq!(arena.select(not.clone(), other.clone(), boolean.clone()).unwrap(), expected);
        let expected = arena.select(truth.clone(), other.clone(), Value::Bool(false)).unwrap();
        assert_eq!(arena.select(truth, other.clone(), boolean).unwrap(), expected);
        // The falsy arm can be nil as well as false.
        let joined = arena.select(not, optional.clone(), other).unwrap();
        let Value::Dynamic { id, .. } = joined else { unreachable!() };
        assert!(matches!(&arena.nodes[id.0 as usize], Expr::Select { yes, .. } if *yes == optional));
    }

    #[test]
    fn truncating_an_attempt_keeps_preexisting_interned_expressions() {
        let mut arena = Expressions::default();
        let first = arena.intern(Expr::Body, Types::BYTES);
        arena.fresh(Expr::Body, Types::BYTES);
        let before = arena.clone();
        let trial = Expr::Copy { value: first.clone() };
        arena.intern(trial.clone(), Types::BYTES);
        arena.fresh(trial.clone(), Types::BYTES);
        arena.truncate(before.nodes.len());
        assert_eq!(arena, before);
        assert_eq!(arena.intern(Expr::Body, Types::BYTES), first);
        assert_eq!(
            arena.intern(trial, Types::BYTES),
            Value::Dynamic { id: ExprId(2), types: Types::BYTES },
        );
    }

    #[test]
    fn nested_retries_only_depend_on_escapes_the_child_read() {
        let mut arena = Expressions::default();
        arena.shared_string_writes = true;
        let read = arena.fresh_copy(Value::Bytes(Rc::new(b"body".to_vec())));
        let unrelated = arena.intern(Expr::Field(b"other".to_vec()), Types::BYTES);
        arena.begin_escape_reads(ExprId(2));
        arena.begin_escape_reads(ExprId(3));
        assert!(!arena.mutable_string_content(&read));
        let inner = arena.end_escape_reads();
        let outer = arena.end_escape_reads();
        assert_eq!(inner, outer);
        arena.note_string_escape(&unrelated);
        assert!(arena.matches_escapes(&inner));
        arena.begin_escape_reads(ExprId(2));
        arena.forward_escape_reads(&inner);
        let replay = arena.end_escape_reads();
        arena.note_string_escape(&read);
        assert!(!arena.matches_escapes(&replay));
    }

    #[test]
    fn isolating_a_retry_does_not_unescape_earlier_strings_or_reuse_its_expressions() {
        let mut arena = Expressions::default();
        arena.shared_string_writes = true;
        let old = arena.fresh_copy(Value::Bytes(Rc::new(b"body".to_vec())));
        let field = Expr::Copy { value: Value::Bytes(Rc::new(b"key".to_vec())) };
        let local = arena.intern(field.clone(), Types::BYTES);
        let facts = arena.retry_facts(ExprId(1), ExprId(2));
        arena.note_string_escape(&old);
        arena.note_string_escape(&local);
        arena.isolate_retry(ExprId(1), ExprId(2), &facts);
        assert!(arena.mutable_string_content(&old));
        assert!(!arena.mutable_string_content(&local));
        assert_ne!(arena.intern(field, Types::BYTES), local);
        assert_eq!(arena.retry_facts(ExprId(1), ExprId(2)), facts);
    }

    #[test]
    fn checkpoints_share_immutable_domains_and_detect_replacement() {
        use crate::heap_regions::Regions;
        let mut arena = Expressions::default();
        let value = arena.fresh(Expr::SharedEmptyArray, Types::ARRAY);
        arena.set_heap_regions(&value, Regions::writable_array(Types::INT));
        let first = arena.checkpoint();
        let second = arena.checkpoint();
        assert!(Rc::ptr_eq(&first.facts.regions[0].1, &second.facts.regions[0].1));
        arena.set_heap_regions(&value, Regions::writable_array(Types::BYTES));
        assert!(!arena.matches_checkpoint(&arena, &first));
        assert_eq!(*first.facts.regions[0].1, Regions::writable_array(Types::INT));
    }

    #[test]
    fn native_replay_restores_expression_ids_and_requires_the_same_input_facts() {
        let mut first = Expressions::default();
        let original = first.intern(Expr::Body, Types::BYTES);
        let initial = first.checkpoint();
        let mut second = first.clone();
        let field = Expr::Field(b"X".to_vec());
        let cached = first.intern(field.clone(), Types::BYTES);
        first.frozen_strings.insert(ExprId(0));
        let end = first.checkpoint();

        second.escaped_strings.insert(ExprId(0));
        assert!(!second.matches_checkpoint(&first, &initial));
        second.escaped_strings.clear();
        assert!(second.matches_checkpoint(&first, &initial));
        assert!(first.replayable_since(&initial));

        let expected = first.clone();
        first.intern(Expr::Field(b"discarded".to_vec()), Types::BYTES);
        first.retain_replay_prefix(end.len);
        assert_eq!(first.nodes.len(), end.len);
        assert!(second.matches_checkpoint(&first, &initial));
        second.replay_tail(&first, &end);
        assert_eq!(second, expected);
        assert_eq!(second.intern(field, Types::BYTES), cached);
        assert_eq!(second.intern(Expr::Body, Types::BYTES), original);
    }

    #[test]
    fn narrowing_a_physical_row_tag_preserves_ruby_instance_types() {
        let values = Types::INSTANCE.union(Types::OPTIONAL_BYTES).union(Types::SYMBOL);
        let tag = Types::INSTANCE.tag_mask();
        assert_eq!(values.with_tags(tag), Types::INSTANCE);
        assert_eq!(values.with_tags(!tag), Types::OPTIONAL_BYTES.union(Types::SYMBOL));
        let ambiguous = Types::INSTANCE.union(Types::ARRAY);
        assert_eq!(ambiguous.with_tags(tag), ambiguous);
        assert_eq!(values.with_tags(values.tag_mask()), values);
    }

    #[test]
    fn optional_string_conversion_preserves_only_the_non_ascii_alternative() {
        for tag in [Encoding::Utf8, Encoding::Binary] {
            let mut arena = Expressions::default();
            let source = arena.fresh(Expr::Parameter {
                encoding: Some(tag), valid: false, pair: None, private_pair: false,
            }, Types::OPTIONAL_BYTES);
            let suffix = arena.apply(PureOp::ToString, vec![source.clone()], Types::BYTES);
            assert_eq!(arena.encoding(&suffix), None);
            assert_eq!(arena.non_ascii_encoding(&suffix), Some(tag));
            let result = arena.apply(PureOp::Concat, vec![Value::text(""), suffix.clone()], Types::BYTES);
            assert_eq!(arena.encoding(&result), (tag == Encoding::Utf8).then_some(tag));
            arena.shared_string_retags = true;
            arena.note_string_escape(&source);
            assert_eq!(arena.non_ascii_encoding(&suffix), None);
        }
    }

    #[test]
    fn array_join_retains_element_encoding_for_non_ascii_content() {
        let mut arena = Expressions::default();
        let array = arena.fresh(
            Expr::StackEmpty {
                encoding: Encoding::Binary,
            },
            Types::ARRAY,
        );
        let text = arena.apply(
            PureOp::ArrayJoin,
            vec![array, Value::text("/")],
            Types::BYTES,
        );
        assert_eq!(arena.non_ascii_encoding(&text), Some(Encoding::Binary));
        assert_eq!(arena.encoding(&text), None);
    }
}

#[cfg(test)]
mod detached_expression_tests {
    use super::*;

    #[test]
    fn a_discarded_callers_slots_cannot_be_reused_by_new_code() {
        let mut arena = Expressions::default();
        let before = arena.intern(Expr::Body, Types::BYTES);
        let at = arena.nodes.len();
        let node = Expr::Field(b"X".to_vec());
        let kept = arena.intern(node.clone(), Types::BYTES);
        arena.detach_after(at);
        let new = arena.intern(node.clone(), Types::BYTES);
        assert_ne!(new, kept);
        assert_eq!(arena.intern(Expr::Body, Types::BYTES), before);
        assert_eq!(arena.nodes[at], node);
        arena.truncate(at);
        assert_eq!(arena.intern(node, Types::BYTES), kept);
    }
}
