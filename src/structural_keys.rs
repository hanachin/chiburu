//! Exact typed IDs for values in one immutable graph traversal.
use crate::{
    expr::{self, Expr, Expressions, PureOp, Types}, ids::ExprId, value::Value,
    wit_values::{HeaderKind, Response, ResponseBody, ResponseHeaders},
};
use std::{collections::HashMap, rc::Rc};

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub(crate) struct Id(usize);

#[derive(PartialEq, Eq, Hash)]
enum Key<'a> {
    Atom(&'a Value),
    Predicate(ExprId),
    IntegerOrder { left: Id, right: Id, inclusive: bool },
    Items(Vec<Id>),
    Sequence(Id),
    Record(&'a str, Id),
    Pointer(Option<&'a str>, Id),
    Block(u64, u64, bool, Option<u64>, Id, Id),
    Error(&'a str, bool, [Id; 4]),
    Transfer(&'a str, Id, Id),
}

#[derive(PartialEq, Eq, Hash)]
enum Headers {
    Fields(Vec<(Id, HeaderKind, Id)>),
    Hash(Id, bool),
    RepeatedHash(Id),
    Snapshot(crate::ids::NodeId),
}

#[derive(PartialEq, Eq, Hash)]
enum Body {
    Chunks(Vec<Id>),
    Array(Id),
    EmptyHash(Id),
}

#[derive(PartialEq, Eq, Hash)]
pub(crate) struct ResponseKey {
    status: Id,
    headers: Headers,
    body: Body,
}

#[derive(Default)]
pub(crate) struct Builder<'a> {
    keys: HashMap<Key<'a>, Id>,
    // All inputs are borrowed for the lifetime of the builder. Neither an
    // in-place write nor an address reuse can change a memoized container.
    containers: HashMap<*const Vec<Value>, Id>,
    pub(crate) visits: usize,
    pub(crate) hits: usize,
}

impl<'a> Builder<'a> {
    fn intern(&mut self, key: Key<'a>) -> Id {
        let next = Id(self.keys.len());
        *self.keys.entry(key).or_insert(next)
    }

    pub(crate) fn value(&mut self, value: &'a Value) -> Id {
        fn atom(value: &Value) -> bool {
            match value {
                Value::Environment | Value::Dynamic { .. } | Value::Nil | Value::Bool(_)
                | Value::Integer(_) | Value::Float(_) | Value::Bytes(_) | Value::Symbol(_)
                | Value::Local(_) | Value::Saved(_) | Value::Class(_) => true,
                Value::Sequence(_) | Value::Record(_, _) | Value::Pointer { .. }
                | Value::Block { .. } | Value::Error { .. } | Value::Transfer { .. } => false,
            }
        }
        if atom(value) {
            self.visits += 1;
            return self.intern(Key::Atom(value));
        }
        enum Work<'a> {
            Visit(&'a Value),
            Items(&'a Rc<Vec<Value>>, usize),
            Finish(&'a Value, usize),
        }
        let mut stack = vec![Work::Visit(value)];
        let mut keys = Vec::new();
        while let Some(item) = stack.pop() {
            match item {
                Work::Visit(value) => {
                    self.visits += 1;
                    if atom(value) {
                        keys.push(self.intern(Key::Atom(value)));
                        continue;
                    }
                    stack.push(Work::Finish(value, keys.len()));
                    match value {
                        Value::Sequence(values) | Value::Record(_, values) => {
                            if let Some(&id) = self.containers.get(&Rc::as_ptr(values)) {
                                self.hits += 1;
                                keys.push(id);
                            } else {
                                stack.push(Work::Items(values, keys.len()));
                                stack.extend(values.iter().rev().map(Work::Visit));
                            }
                        }
                        Value::Pointer { id, .. } => stack.push(Work::Visit(id)),
                        Value::Block { receiver, incoming, .. } => {
                            stack.extend([Work::Visit(incoming), Work::Visit(receiver)]);
                        }
                        Value::Error { message, identity, backtrace, cause, .. } => {
                            stack.extend([cause, backtrace, identity, message].into_iter()
                                .map(|field| Work::Visit(field)));
                        }
                        Value::Transfer { value, target, .. } => {
                            stack.extend([Work::Visit(target), Work::Visit(value)]);
                        }
                        _ => unreachable!(),
                    }
                }
                Work::Items(values, start) => {
                    let id = self.intern(Key::Items(keys.split_off(start)));
                    self.containers.insert(Rc::as_ptr(values), id);
                    keys.push(id);
                }
                Work::Finish(value, start) => {
                    let children = &keys[start..];
                    let key = match value {
                        Value::Sequence(_) => Key::Sequence(children[0]),
                        Value::Record(tag, _) => Key::Record(tag, children[0]),
                        Value::Pointer { domain, .. } => Key::Pointer(domain.as_deref(), children[0]),
                        Value::Block { rid, frame, strict, copy, .. } =>
                            Key::Block(*rid, *frame, *strict, *copy, children[0], children[1]),
                        Value::Error { class, cause_explicit, .. } =>
                            Key::Error(class, *cause_explicit, children.try_into().unwrap()),
                        Value::Transfer { kind, .. } => Key::Transfer(kind, children[0], children[1]),
                        _ => unreachable!(),
                    };
                    keys.truncate(start);
                    keys.push(self.intern(key));
                }
            }
        }
        keys[0]
    }

    /// Identify a branch by its test and the polarity of its successors.
    /// Keep operand order and use the original test when emitting the branch.
    pub(crate) fn branch(&mut self, arena: &'a Expressions, mut test: &'a Value) -> (Id, bool) {
        let mut reversed = false;
        while let Value::Dynamic { id, .. } = test {
            let Some(Expr::Apply { op, args }) = arena.nodes.get(id.0 as usize) else { break };
            match (op, args.as_slice()) {
                (PureOp::Not | PureOp::Truth, [value]) => {
                    reversed ^= *op == PureOp::Not;
                    test = value;
                }
                (PureOp::Less | PureOp::LessEqual | PureOp::Greater | PureOp::GreaterEqual, [left, right])
                    if expr::types(left) == Some(Types::INT) && expr::types(right) == Some(Types::INT) =>
                {
                    let left = self.value(left);
                    let right = self.value(right);
                    let inclusive = matches!(op, PureOp::LessEqual | PureOp::Greater);
                    reversed ^= matches!(op, PureOp::Greater | PureOp::GreaterEqual);
                    return (self.intern(Key::IntegerOrder { left, right, inclusive }), reversed);
                }
                _ => break,
            }
        }
        let key = match test {
            // Type refinements describe the same runtime value. Not and Truth
            // can drop the type annotation when interning their operand.
            Value::Dynamic { id, .. } => self.intern(Key::Predicate(*id)),
            _ => self.value(test),
        };
        (key, reversed)
    }

    pub(crate) fn response(&mut self, response: &'a Response) -> ResponseKey {
        let status = self.value(&response.status);
        let headers = match &response.headers {
            ResponseHeaders::Fields(fields) => Headers::Fields(fields.iter().map(|(name, field)| {
                (self.value(name), field.kind(), self.value(field.value()))
            }).collect()),
            ResponseHeaders::Hash { hash, joins } => Headers::Hash(self.value(hash), *joins),
            ResponseHeaders::RepeatedHash(hash) => Headers::RepeatedHash(self.value(hash)),
            ResponseHeaders::Snapshot(event) => Headers::Snapshot(*event),
        };
        let body = match &response.body {
            ResponseBody::Chunks(chunks) => Body::Chunks(chunks.iter().map(|v| self.value(v)).collect()),
            ResponseBody::Array(array) => Body::Array(self.value(array)),
            ResponseBody::EmptyHash(hash) => Body::EmptyHash(self.value(hash)),
        };
        ResponseKey { status, headers, body }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::Types, ids::{ExprId, NodeId}, wit_values::HeaderValue};

    #[test]
    fn keys_preserve_variant_order_type_and_runtime_identity() {
        let a = Value::Local(3);
        let b = Value::Saved(3);
        let values = Rc::new(vec![a.clone(), b.clone()]);
        let entries = [
            Value::Nil, Value::Bool(false), Value::int(0), Value::Float(0),
            Value::text("x"), Value::Symbol("x".into()), Value::Class("x".into()),
            a.clone(), b.clone(),
            Value::Sequence(values.clone()),
            Value::Sequence(Rc::new(values.to_vec())),
            Value::Sequence(Rc::new(vec![b.clone(), a.clone()])),
            Value::Record("r".into(), values.clone()),
            Value::Record("s".into(), values),
            Value::Pointer { id: Box::new(a.clone()), domain: None },
            Value::Pointer { id: Box::new(a.clone()), domain: Some("r".into()) },
            Value::Block { rid: 1, frame: 2, strict: false, copy: None, receiver: Box::new(a.clone()), incoming: Box::new(b.clone()) },
            Value::Block { rid: 1, frame: 2, strict: true, copy: None, receiver: Box::new(a.clone()), incoming: Box::new(b.clone()) },
            Value::Transfer { kind: "return".into(), value: Box::new(a.clone()), target: Box::new(b.clone()) },
            Value::Transfer { kind: "return".into(), value: Box::new(b.clone()), target: Box::new(a.clone()) },
            Value::error_with_message("Error", a.clone()),
            Value::error_with_message("Error", b.clone()),
            Value::Dynamic { id: ExprId(1), types: Types::BYTES },
            Value::Dynamic { id: ExprId(1), types: Types::OPTIONAL_BYTES },
            Value::Dynamic { id: ExprId(2), types: Types::BYTES },
        ];
        let mut builder = Builder::default();
        for left in &entries {
            let key = builder.value(left);
            for right in &entries {
                assert_eq!(key == builder.value(right), left == right);
            }
        }
        let base = Response {
            status: Value::int(200),
            headers: ResponseHeaders::Fields(vec![(a.clone(), HeaderValue::String(b.clone()))]),
            body: ResponseBody::Chunks(vec![a.clone(), b.clone()]),
        };
        let responses = [
            base.clone(), base.clone(),
            Response { headers: ResponseHeaders::Fields(vec![(a.clone(), HeaderValue::JoinArray(b))]), ..base.clone() },
            Response { headers: ResponseHeaders::Snapshot(NodeId(2)), ..base.clone() },
            Response { body: ResponseBody::Array(a), ..base },
        ];
        for left in &responses {
            let key = builder.response(left);
            for right in &responses {
                assert_eq!(key == builder.response(right), left == right);
            }
        }
    }

    #[test]
    fn shared_value_graph_visits_each_container_once() {
        let mut value = Value::Sequence(Rc::new(vec![Value::int(1)]));
        for _ in 0..24 {
            value = Value::Sequence(Rc::new(vec![value.clone(), value]));
        }
        let mut builder = Builder::default();
        let first = builder.value(&value);
        assert_eq!(builder.visits, 50);
        assert_eq!(builder.hits, 24);
        assert_eq!(builder.value(&value), first);
        assert_eq!(builder.visits, 51);
    }
}
