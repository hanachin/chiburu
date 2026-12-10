//! Typed projections for the pinned WIT application result record.
use crate::{ids::NodeId, value::Value};

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Response {
    pub status: Value,
    pub headers: ResponseHeaders,
    pub body: ResponseBody,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ResponseHeaders {
    Fields(Vec<(Value, HeaderValue)>),
    Hash { hash: Value, joins: bool },
    RepeatedHash(Value),
    Snapshot(NodeId),
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum HeaderValue {
    String(Value),
    Repeated(Value),
    JoinArray(Value),
    StringOrArray(Value),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) enum HeaderKind {
    String,
    Repeated,
    JoinArray,
    StringOrArray,
}

impl HeaderValue {
    pub(crate) fn value(&self) -> &Value {
        match self {
            Self::String(value) | Self::Repeated(value) | Self::JoinArray(value) | Self::StringOrArray(value) => value,
        }
    }

    pub(crate) fn kind(&self) -> HeaderKind {
        match self {
            Self::String(_) => HeaderKind::String,
            Self::Repeated(_) => HeaderKind::Repeated,
            Self::JoinArray(_) => HeaderKind::JoinArray,
            Self::StringOrArray(_) => HeaderKind::StringOrArray,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ResponseBody {
    Chunks(Vec<Value>),
    Array(Value),
    EmptyHash(Value),
}
