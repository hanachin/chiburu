//! Lower the guarded assignments in the source LDAP query parser.
use crate::{
    arrays::{returning, split_literal},
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};
use serde_json::Value as Json;
use std::sync::OnceLock;

const FIELDS: [&str; 4] = ["@attributes", "@scope", "@filter", "@extensions"];

pub(crate) fn query(
    m: &mut Machine,
    rid: u64,
    receiver: &Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let Value::Local(local) = receiver else {
        return Ok(None);
    };
    if m.state.frozen.contains(local) {
        return Ok(None);
    }
    static CONTRACT: OnceLock<Json> = OnceLock::new();
    let expected = CONTRACT.get_or_init(|| {
        serde_json::from_str(include_str!("contracts/uri_ldap_query.json"))
            .expect("LDAP query contract")
    });
    let record = &m.world.records[&rid];
    if expected
        .as_object()
        .unwrap()
        .iter()
        .any(|(key, want)| record[key] != *want)
    {
        return Ok(None);
    }
    let query = m.read_ivar(receiver, "@query")?;
    let query = m.materialize(&query)?;
    if query == Value::Nil {
        return store(
            m,
            receiver,
            [Value::Nil, Value::Nil, Value::Nil, Value::Nil],
            destination,
        );
    }
    match expr::types(&query) {
        Some(Types::OPTIONAL_BYTES) => {
            return Ok(Some(Step::Refine {
                value: query,
                nil_test: true,
            }))
        }
        Some(Types::BYTES) => {}
        _ => return Ok(None),
    }
    for (owner, selector) in [("String", "size"), ("Integer", ">")] {
        if verify(m, owner, selector, false).is_err() {
            return Ok(None);
        }
    }
    let (parts, valid) = match split_literal(m, &query, &[Value::text("?")], false) {
        Ok(parts) => parts,
        Err(Failure::Refusal(_)) => return Ok(None),
        Err(error) => return Err(error),
    };
    if let Some(test) = valid {
        match crate::branch_facts::known(m, &test) {
            Some(true) => {}
            // The original method initializes the fields before raising.
            Some(false) => return Ok(None),
            None => {
                return Ok(Some(Step::Refine {
                    value: test,
                    nil_test: false,
                }))
            }
        }
    }
    let values = {
        let mut expressions = m.expressions.borrow_mut();
        let mut parts_at = |index: usize| -> Result<Value, Failure> {
            let piece = if matches!(parts, Value::Local(_)) {
                m.state
                    .object(&parts)?
                    .data
                    .get(index)
                    .cloned()
                    .unwrap_or(Value::Nil)
            } else {
                expressions.apply(
                    PureOp::ArrayAt,
                    vec![parts.clone(), Value::int(index as i64)],
                    Types::OPTIONAL_BYTES,
                )
            };
            if piece == Value::Nil {
                return Ok(Value::Nil);
            }
            if let Some(bytes) = expressions.literal_bytes(&piece) {
                return Ok(if bytes.is_empty() { Value::Nil } else { piece });
            }
            let absent = expressions.apply(PureOp::IsNil, vec![piece.clone()], Types::BOOL);
            let empty = expressions.apply(PureOp::Empty, vec![piece.clone()], Types::BOOL);
            let present = expressions.select(empty, Value::Nil, piece)?;
            Ok(expressions.select(absent, Value::Nil, present)?)
        };
        [parts_at(0)?, parts_at(1)?, parts_at(2)?, parts_at(3)?]
    };
    store(m, receiver, values, destination)
}

fn store(
    m: &mut Machine,
    receiver: &Value,
    values: [Value; 4],
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let result = values[3].clone();
    m.state = m.state.update(receiver, |object| {
        for (field, value) in FIELDS.into_iter().zip(values) {
            object.ivars.insert(field.into(), value);
        }
    })?;
    returning(m, result, destination)
}
