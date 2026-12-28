use indexmap::IndexMap;
use num_bigint::BigInt;
use num_traits::{ToPrimitive, Zero};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value as Json};
use std::{borrow::Borrow, cell::RefCell, collections::HashSet, rc::Rc};

// A symbolic byte literal compares by content and has no Ruby object identity.
// Reuse short literals while one application is under analysis.
#[derive(PartialEq, Eq, Hash)]
struct InternedText(Rc<Vec<u8>>);

impl Borrow<[u8]> for InternedText {
    fn borrow(&self) -> &[u8] { self.0.as_slice() }
}

#[derive(Default)]
struct TextPool {
    entries: HashSet<InternedText>,
    bytes: usize,
}

thread_local! {
    static TEXTS: RefCell<Option<TextPool>> = const { RefCell::new(None) };
}

pub(crate) struct TextScope(Option<TextPool>);

impl TextScope {
    pub(crate) fn new() -> Self {
        Self(TEXTS.with(|texts| texts.replace(Some(TextPool::default()))))
    }
}

impl Drop for TextScope {
    fn drop(&mut self) {
        TEXTS.with(|texts| texts.replace(self.0.take()));
    }
}

/// Ruby values and symbolic values are distinct from compiler JSON metadata.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Value {
    Environment,
    Dynamic {
        id: crate::ids::ExprId,
        types: crate::expr::Types,
    },
    Nil,
    Bool(bool),
    Integer(BigInt),
    Float(u64),
    Bytes(Rc<Vec<u8>>),
    Symbol(Rc<str>),
    Local(u64),
    Saved(u64),
    Class(Rc<str>),
    Pointer {
        id: Box<Value>,
        domain: Option<Rc<str>>,
    },
    Sequence(Rc<Vec<Value>>),
    Record(Rc<str>, Rc<Vec<Value>>),
    Block {
        rid: u64,
        receiver: Box<Value>,
        frame: u64,
        incoming: Box<Value>,
        strict: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        copy: Option<u64>,
    },
    Error {
        class: Rc<str>,
        message: Box<Value>,
        identity: Box<Value>,
        backtrace: Box<Value>,
        cause: Box<Value>,
        #[serde(default)]
        cause_explicit: bool,
    },
    Transfer {
        kind: Rc<str>,
        value: Box<Value>,
        target: Box<Value>,
    },
}
impl Value {
    pub fn int(n: i64) -> Self {
        Self::Integer(n.into())
    }
    pub fn text(s: &str) -> Self {
        let bytes = s.as_bytes();
        if bytes.len() <= 512 {
            return TEXTS.with(|texts| {
                let mut texts = texts.borrow_mut();
                if let Some(texts) = texts.as_mut() {
                    if let Some(existing) = texts.entries.get(bytes) {
                        return Self::Bytes(existing.0.clone());
                    }
                    if texts.entries.len() < 4096 && texts.bytes + bytes.len() <= 384 * 1024 {
                        let value = Rc::new(bytes.to_vec());
                        texts.bytes += bytes.len();
                        texts.entries.insert(InternedText(value.clone()));
                        return Self::Bytes(value);
                    }
                }
                Self::Bytes(Rc::new(bytes.to_vec()))
            });
        }
        Self::Bytes(Rc::new(bytes.to_vec()))
    }
    pub fn error(class: &str) -> Self {
        Self::error_with_message(class, Self::Nil)
    }
    pub(crate) fn error_with_message(class: &str, message: Self) -> Self {
        Self::Error {
            class: class.into(),
            message: Box::new(message),
            identity: Box::new(Self::Nil),
            backtrace: Box::new(Self::Nil),
            cause: Box::new(Self::Nil),
            cause_explicit: false,
        }
    }
    pub fn from_json(x: &Json) -> Result<Self, String> {
        Ok(match x {
            Json::Null => Self::Nil,
            Json::Bool(b) => Self::Bool(*b),
            Json::Number(n) => {
                Self::Integer(n.to_string().parse().map_err(|_| "noninteger Ruby value")?)
            }
            Json::Object(o) if o.len() == 1 && o.contains_key("bytes") => {
                Self::Bytes(Rc::new(unhex(o["bytes"].as_str().ok_or("byte literal")?)?))
            }
            Json::Object(o) if o.len() == 1 && o.contains_key("symbol") => {
                Self::Symbol(o["symbol"].as_str().ok_or("symbol literal")?.into())
            }
            Json::Array(v) => Self::Sequence(Rc::new(
                v.iter().map(Self::from_json).collect::<Result<_, _>>()?,
            )),
            _ => return Err(format!("unsupported value literal: {x}")),
        })
    }
    pub fn observable(&self, names: &IndexMap<u64, String>) -> Result<Json, String> {
        Ok(match self {
            Self::Nil => Json::Null,
            Self::Bool(b) => json!(b),
            Self::Integer(n) => serde_json::from_str(&n.to_string()).map_err(|e| e.to_string())?,
            Self::Bytes(b) => json!({"bytes":hex(b)}),
            Self::Symbol(s) => json!({"symbol":s}),
            Self::Class(s) => json!({"class":s}),
            Self::Local(n) => json!({"ref":names.get(n).ok_or("unmapped observable local")?}),
            Self::Sequence(v) => Json::Array(
                v.iter()
                    .map(|x| x.observable(names))
                    .collect::<Result<_, _>>()?,
            ),
            Self::Error { class, .. } => json!(class),
            _ => return Err(format!("unmapped observable: {self:?}")),
        })
    }
    pub fn truth_known(&self) -> Option<bool> {
        match self {
            Self::Dynamic { types, .. } => {
                if *types == crate::expr::Types::NIL {
                    return Some(false);
                }
                if types.contains(crate::expr::Types::NIL)
                    || types.contains(crate::expr::Types::BOOL)
                {
                    None
                } else {
                    Some(true)
                }
            }
            Self::Pointer { domain, .. } => match domain.as_deref() {
                Some("class:NilClass" | "class:FalseClass") => Some(false),
                Some(s) if s.starts_with("class:") => Some(true),
                _ => None,
            },
            value if crate::exception_union::Alternatives::exception(value).is_some() => Some(true),
            Self::Record(_, _) => None,
            _ => Some(!matches!(self, Self::Nil | Self::Bool(false))),
        }
    }
    pub fn nil_known(&self) -> Option<bool> {
        match self {
            Self::Nil => Some(true),
            Self::Dynamic { types, .. } => {
                if *types == crate::expr::Types::NIL {
                    return Some(true);
                }
                if types.contains(crate::expr::Types::NIL) {
                    None
                } else {
                    Some(false)
                }
            }
            Self::Pointer { domain, .. } => match domain.as_deref() {
                Some("class:NilClass") => Some(true),
                Some(s) if s.starts_with("class:") => Some(false),
                _ => None,
            },
            value if crate::exception_union::Alternatives::exception(value).is_some() => Some(false),
            Self::Record(_, _) => None,
            _ => Some(false),
        }
    }
    pub fn truth(&self) -> bool {
        self.truth_known()
            .expect("symbolic truth must be split before concrete execution")
    }
    pub fn integer(&self) -> Result<&BigInt, String> {
        if let Self::Integer(n) = self {
            Ok(n)
        } else {
            Err("expected Integer".into())
        }
    }
    pub fn small(&self) -> Result<i64, String> {
        self.integer()?
            .to_i64()
            .ok_or("integer out of machine range".into())
    }
    pub fn local(&self) -> Result<u64, String> {
        if let Self::Local(n) = self {
            Ok(*n)
        } else {
            Err("expected local reference".into())
        }
    }
    pub fn class(&self) -> &str {
        match self {
            Self::Environment => "Hash",
            Self::Dynamic { types, .. } => match *types {
                crate::expr::Types::NIL => "NilClass",
                crate::expr::Types::INT => "Integer",
                crate::expr::Types::BYTES => "String",
                crate::expr::Types::SYMBOL => "Symbol",
                crate::expr::Types::ARRAY => "Array",
                crate::expr::Types::HASH => "Hash",
                crate::expr::Types::QUERY_PARAMS => "<nested Hash subclass>",
                crate::expr::Types::INDIFFERENT_HASH => "<Hash subclass>",
                _ => "Object",
            },
            Self::Nil => "NilClass",
            Self::Bool(true) => "TrueClass",
            Self::Bool(false) => "FalseClass",
            Self::Record(kind, _) if kind.as_ref() == crate::opaque_identity::KIND => "Integer",
            Self::Record(kind, _) if kind.as_ref() == crate::process_clock::BINARY64 => "Float",
            Self::Record(kind, _) if kind.as_ref() == crate::current_fiber::IDENTITY => "Fiber",
            Self::Integer(_) => "Integer",
            Self::Float(_) => "Float",
            Self::Bytes(_) => "String",
            Self::Symbol(_) => "Symbol",
            Self::Block { .. } => "Proc",
            Self::Error { class, .. } => class,
            _ => "Object",
        }
    }
    pub fn references(&self, out: &mut Vec<u64>) {
        match self {
            Self::Local(n) => out.push(*n),
            Self::Block {
                receiver,
                frame,
                incoming,
                copy,
                ..
            } => {
                out.push(*frame);
                out.extend(copy);
                receiver.references(out);
                incoming.references(out)
            }
            Self::Sequence(v) | Self::Record(_, v) => {
                for x in v.iter() {
                    x.references(out)
                }
            }
            Self::Pointer { id, .. } => id.references(out),
            Self::Error {
                message,
                identity,
                backtrace,
                cause,
                ..
            } => {
                for x in [message, identity, backtrace, cause] {
                    x.references(out)
                }
            }
            Self::Transfer { value, target, .. } => {
                value.references(out);
                target.references(out)
            }
            _ => {}
        }
    }
}
pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
pub fn unhex(s: &str) -> Result<Vec<u8>, String> {
    if s.len() % 2 != 0 {
        return Err("odd byte literal".into());
    };
    s.as_bytes()
        .chunks(2)
        .map(|c| {
            u8::from_str_radix(std::str::from_utf8(c).map_err(|e| e.to_string())?, 16)
                .map_err(|e| e.to_string())
        })
        .collect()
}
pub fn floor_div(a: &BigInt, b: &BigInt) -> Result<BigInt, Value> {
    if b.is_zero() {
        return Err(Value::error("ZeroDivisionError"));
    };
    let q = a / b;
    let r = a % b;
    Ok(if !r.is_zero() && (a.sign() != b.sign()) {
        q - 1
    } else {
        q
    })
}
