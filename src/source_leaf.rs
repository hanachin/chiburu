//! Parameterized results for complete, straight-line Ruby bodies. Only the
//! decoded instructions are shared. Actual values and allocations belong to the call.
use crate::{
    builtins::Failure,
    flow::Record,
    machine::{Call, Machine},
    opcode::Opcode::*,
    value::Value,
};
use std::rc::Rc;

#[derive(Clone, Debug)]
pub(crate) enum Leaf {
    Hash {
        arity: usize,
        pairs: Vec<(Rc<Vec<u8>>, usize)>,
    },
    Writer(String),
}

impl Leaf {
    pub(crate) fn decode(r: &Record) -> Option<Self> {
        let (enter, rows) = r.instructions.split_first()?;
        let [spec] = enter.args.as_ref() else {
            return None;
        };
        if enter.op != Enter
            || !r.children.is_empty()
            || !r.catch_handlers.is_empty()
            || !matches!(rows.last()?.op, Return)
            || r.instructions.iter().any(|i| {
                i.core_operation.is_some() || i.core_fixed.is_some() || i.aot_jump_target.is_some()
            })
        {
            return None;
        }
        let arity = usize::try_from(*spec >> 18).ok()?;
        if arity > 31 || *spec != (arity as i64) << 18 || r.nregs <= arity {
            return None;
        }
        // attr_writer can use the argument directly. A source setter
        // usually copies it to a temporary for its assignment expression.
        if let [prefix @ .., write, ret] = rows {
            if write.op == SetIvar {
                let [src, field] = write.args.as_ref() else { return None };
                let copied = match prefix {
                    [] => *src == 1,
                    [ins] => ins.op == Move && ins.args.as_ref() == [*src, 1],
                    _ => false,
                };
                let name = r.symbols.get(usize::try_from(*field).ok()?)?;
                return (arity == 1 && copied && *src > 0 && (*src as usize) < r.nregs
                    && ret.args.as_ref() == [*src]
                    && name.starts_with('@') && name != "@__set_hash")
                    .then(|| Self::Writer(name.clone()));
            }
        }
        let [loads @ .., hash, ret] = rows else {
            return None;
        };
        let [base, count] = hash.args.as_ref() else {
            return None;
        };
        let count = usize::try_from(*count).ok()?;
        if hash.op != Hash
            || count == 0
            || count > crate::hash_keys::INLINE_CAPACITY
            || loads.len() != count * 2
            || ret.args.as_ref() != [*base]
        {
            return None;
        }
        let base = usize::try_from(*base).ok()?;
        if base <= arity || base.checked_add(loads.len())? > r.nregs {
            return None;
        }
        let mut pairs = Vec::new();
        for (i, pair) in loads.chunks_exact(2).enumerate() {
            let [key, value] = pair else { return None };
            let [dst, pool] = key.args.as_ref() else {
                return None;
            };
            let [out, arg] = value.args.as_ref() else {
                return None;
            };
            if key.op != StringLiteral
                || value.op != Move
                || *dst != (base + i * 2) as i64
                || *out != *dst + 1
                || !(1..=arity as i64).contains(arg)
            {
                return None;
            }
            let bytes =
                crate::value::unhex(r.pool.get(usize::try_from(*pool).ok()?)?["bytes"].as_str()?)
                    .ok()?;
            pairs.push((Rc::new(bytes), (*arg - 1) as usize));
        }
        Some(Self::Hash { arity, pairs })
    }

    fn apply(&self, m: &mut Machine, call: &Call) -> Result<Option<Value>, Failure> {
        match self {
            Self::Hash { arity, pairs } if call.args.len() == *arity => {
                let values: Vec<_> = call.args.iter().map(|v| m.resolve(v)).collect();
                if !values
                    .iter()
                    .all(|v| crate::decimal_integer::already_exact(&m.expressions.borrow(), v))
                {
                    return Ok(None);
                }
                let inputs = pairs
                    .iter()
                    .map(|(bytes, arg)| {
                        let key = crate::block_reuse::string_literal(m, bytes);
                        (key, values[*arg].clone())
                    })
                    .collect();
                crate::hash_keys::build_scalar_literal(m, inputs).map(Some)
            }
            Self::Writer(field) => {
                let (Value::Local(id), [arg]) = (&call.receiver, call.args.as_slice()) else {
                    return Ok(None);
                };
                let value = m.resolve(arg);
                if m.state.frozen.contains(id)
                    || !m.state.object(&call.receiver).is_ok_and(|o| {
                        o.kind == "Instance"
                            && o.ivars
                                .get(field)
                                .and_then(crate::request_environment::shared)
                                .is_none()
                    })
                    || !crate::decimal_integer::already_exact(&m.expressions.borrow(), &value)
                    || crate::request_environment::shared(&value).is_some()
                {
                    return Ok(None);
                }
                m.state = m.state.write(&call.receiver, field, value.clone())?;
                m.counts.heap_writes += 1;
                Ok(Some(value))
            }
            _ => Ok(None),
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Enabled {
    hash: bool,
    writer: bool,
    pub(crate) effects: bool,
}

impl Enabled {
    pub(crate) fn configured() -> Self {
        let setting =
            std::env::var("CHIBURU_SOURCE_LEAF_RESULTS").unwrap_or_else(|_| "all".to_owned());
        let allows = |name| setting == "all" || setting.split(',').any(|item| item == name);
        Self {
            hash: allows("hash"),
            writer: allows("writer"),
            effects: allows("effects"),
        }
    }
}

pub(crate) fn result(
    m: &mut Machine,
    call: &Call,
    enabled: Enabled,
) -> Result<Option<Value>, Failure> {
    if (!enabled.hash && !enabled.writer)
        || !m.rack_resources
        || !m.source_transfers_enabled
        || m.native_frame.is_some()
        || m.projection_capture.is_some()
        || call.closure != Value::Nil
        || call.block != Value::Nil
        || !call.keywords.is_empty()
    {
        return Ok(None);
    }
    let Some(record) = m.records.get(&call.rid) else {
        return Ok(None);
    };
    let flow = m.flow_for(record);
    if !flow.valid {
        return Ok(None);
    }
    let Some(leaf) = flow.source_leaf.get_or_init(|| Leaf::decode(record)) else {
        return Ok(None);
    };
    let kind = match leaf {
        Leaf::Hash { .. } if enabled.hash => "fresh Hash result",
        Leaf::Writer(_) if enabled.writer => "instance writer result",
        _ => return Ok(None),
    };
    let value = leaf.apply(m, call)?;
    if value.is_some() {
        m.profile_shortcut(call.rid, kind);
    }
    Ok(value)
}
