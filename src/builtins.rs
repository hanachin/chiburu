use crate::{
    state::State,
    value::{floor_div, Value},
};
use num_traits::ToPrimitive;
use std::rc::Rc;
#[derive(Clone, Debug, PartialEq)]
pub enum Failure {
    Refusal(String),
    Budget(String),
    DiscoveryBranches(u64),
    SharedArrayDomain,
    NeedSharedStringWrites,
    NeedSharedStringRetags,
    NeedSharedCollectionFreeze,
    NeedSharedSavedArray(u64),
    NeedSharedSavedCollections(Box<crate::saved::Headers>),
    NeedSharedSavedHash(u64, Box<crate::runtime_hashes::snapshot::Layout>),
    NeedHashCopyDomain(crate::runtime_hashes::CopySite),
    NeedHashPromotion(u64, Option<Box<crate::heap_regions::Regions>>),
    NeedHashBatch(std::collections::BTreeMap<u64, Box<crate::heap_regions::Regions>>),
    NeedArrayPromotion(u64, crate::expr::Types),
    NeedLoopInputs(Vec<crate::source_while::Input>),
    NeedTreePromotion(Value, Box<crate::arrays::objects::tree::Schema>),
    NeedNativeBoundary(u64),
    NeedProjection(crate::projection_reads::Demand),
    NeedEnvironment(crate::request_environment::Demand),
    NeedEnvironmentBatch(crate::request_environment::DemandBatch),
    Ruby(Value),
    Refine(Value),
    Control(Value),
}
impl From<String> for Failure {
    fn from(s: String) -> Self {
        Self::Refusal(s)
    }
}
impl From<&str> for Failure {
    fn from(s: &str) -> Self {
        Self::Refusal(s.into())
    }
}
pub type ResultValue = Result<(Value, State), Failure>;
fn arity(args: &[Value], count: usize) -> Result<(), Failure> {
    if args.len() == count {
        Ok(())
    } else {
        Err("argument count".into())
    }
}
fn accepts_exception_item(receiver: &Value, name: &str, state: &State) -> bool {
    state.object(receiver).is_ok_and(|object| {
        object.kind == "Array" && matches!(name, "push" | "<<")
    })
}

pub fn send(receiver: &Value, name: &str, args: &[Value], st: &State) -> ResultValue {
    if matches!(receiver, Value::Pointer { .. } | Value::Record(_, _))
        || args
            .iter()
            .any(|v| matches!(v, Value::Pointer { .. } | Value::Record(_, _))
                && !(crate::exception_union::Alternatives::exception(v).is_some()
                    && accepts_exception_item(receiver, name, st)))
    {
        return Err("symbolic intrinsic requires residual operation".into());
    }
    if name == "nil?" {
        arity(args, 0)?;
        return Ok((Value::Bool(*receiver == Value::Nil), st.clone()));
    }
    if name == "!" {
        arity(args, 0)?;
        return Ok((
            Value::Bool(
                !receiver
                    .truth_known()
                    .ok_or("symbolic predicate requires residual operation")?,
            ),
            st.clone(),
        ));
    }

    if let Value::Local(id) = receiver {
        let obj = st.object(receiver)?;
        let mutation = match obj.kind.as_str() {
            "Array" => matches!(name, "push" | "<<" | "pop" | "clear" | "[]="),
            "Hash" => matches!(
                name,
                "[]="
                    | "store"
                    | "delete"
                    | "__delete"
                    | "clear"
                    | "default="
                    | "initialize"
                    | "__merge"
            ),
            _ => false,
        };
        if mutation && st.frozen.contains(id) {
            return Err(Failure::Ruby(Value::error("FrozenError")));
        }
        if name == "freeze" {
            arity(args, 0)?;
            return Ok((receiver.clone(), st.freeze(receiver)?));
        }
        if name == "frozen?" {
            arity(args, 0)?;
            return Ok((Value::Bool(st.frozen.contains(id)), st.clone()));
        }
        if obj.kind == "Array" {
            let data = &obj.data;
            return Ok(match name {
                "length" | "size" => {
                    arity(args, 0)?;
                    (Value::int(data.len() as i64), st.clone())
                }
                "empty?" => {
                    arity(args, 0)?;
                    (Value::Bool(data.is_empty()), st.clone())
                }
                "first" | "last" if args.is_empty() => {
                    let value = if name == "first" {
                        data.first()
                    } else {
                        data.last()
                    };
                    (value.cloned().unwrap_or(Value::Nil), st.clone())
                }
                "__svalue" if args.is_empty() => (
                    match data.as_slice() {
                        [] => Value::Nil,
                        [value] => value.clone(),
                        _ => receiver.clone(),
                    },
                    st.clone(),
                ),
                "push" | "<<" => {
                    if name == "<<" {
                        arity(args, 1)?;
                    }
                    let mut d = data.clone();
                    d.extend_from_slice(args);
                    (receiver.clone(), st.replace_data(receiver, d)?)
                }
                "pop" => {
                    arity(args, 0)?;
                    let mut d = data.clone();
                    let v = d.pop().unwrap_or(Value::Nil);
                    (v, st.replace_data(receiver, d)?)
                }
                "clear" => {
                    arity(args, 0)?;
                    (receiver.clone(), st.replace_data(receiver, vec![])?)
                }
                "[]" | "at" => {
                    arity(args, 1)?;
                    let mut i = match args[0].small() {
                        Ok(n) => n,
                        Err(_) => return Err(Failure::Ruby(Value::error("TypeError"))),
                    };
                    if i < 0 {
                        i += data.len() as i64
                    };
                    (
                        if i >= 0 {
                            data.get(i as usize).cloned().unwrap_or(Value::Nil)
                        } else {
                            Value::Nil
                        },
                        st.clone(),
                    )
                }
                "[]=" => {
                    arity(args, 2)?;
                    let mut i = args[0].small()?;
                    if i < 0 {
                        i += data.len() as i64
                    };
                    if i < 0 {
                        return Err(Failure::Ruby(Value::error("IndexError")));
                    }
                    let mut d = data.clone();
                    d.resize(d.len().max(i as usize + 1), Value::Nil);
                    d[i as usize] = args[1].clone();
                    (args[1].clone(), st.replace_data(receiver, d)?)
                }
                "to_a" | "to_ary" => {
                    arity(args, 0)?;
                    (receiver.clone(), st.clone())
                }
                "+" => {
                    arity(args, 1)?;
                    let other = st.object(&args[0])?;
                    if other.kind != "Array" {
                        return Err("to_ary conversion not modeled".into());
                    }
                    let mut d = data.clone();
                    d.extend_from_slice(&other.data);
                    st.allocate("Array", "Array", Default::default(), d)
                }
                _ => return Err(format!("Array intrinsic not migrated: {name}").into()),
            });
        }
        if obj.kind == "Hash" {
            let pairs = &obj.pairs;
            let index = if args.is_empty() {
                None
            } else {
                pairs.iter().position(|(k, _)| k == &args[0])
            };
            return Ok(match name {
                "size" | "length" => {
                    arity(args, 0)?;
                    (Value::int(pairs.len() as i64), st.clone())
                }
                "empty?" => {
                    arity(args, 0)?;
                    (Value::Bool(pairs.is_empty()), st.clone())
                }
                "clear" => {
                    arity(args, 0)?;
                    (receiver.clone(), st.update(receiver, crate::hash_keys::clear)?)
                }
                "[]" | "fetch" | "key?" | "has_key?" | "include?" | "member?" => {
                    if name == "fetch" {
                        if args.is_empty() || args.len() > 2 {
                            return Err("fetch arity".into());
                        }
                    } else {
                        arity(args, 1)?
                    }
                    let v = if matches!(name, "key?" | "has_key?" | "include?" | "member?") {
                        Value::Bool(index.is_some())
                    } else if let Some(i) = index {
                        pairs[i].1.clone()
                    } else if name == "fetch" {
                        if args.len() == 2 {
                            args[1].clone()
                        } else {
                            return Err(Failure::Ruby(Value::error("KeyError")));
                        }
                    } else {
                        if crate::hash_defaults::callback(&obj.default).is_some() {
                            return Err("Hash default callback needs a Ruby call continuation".into());
                        }
                        obj.default.clone()
                    };
                    (v, st.clone())
                }
                "[]=" | "store" => {
                    arity(args, 2)?;
                    let out = st.update(receiver, |o| {
                        if let Some(i) = index {
                            o.pairs[i].1 = args[1].clone()
                        } else {
                            o.pairs.push((args[0].clone(), args[1].clone()))
                        }
                    })?;
                    (args[1].clone(), out)
                }
                "delete" | "__delete" => {
                    arity(args, 1)?;
                    let v = index.map(|i| pairs[i].1.clone()).unwrap_or(Value::Nil);
                    (
                        v,
                        st.update(receiver, |o| {
                            if let Some(i) = index {
                                o.pairs.remove(i);
                            }
                        })?,
                    )
                }
                "default" => {
                    if args.len() > 1 {
                        return Err("default arity".into());
                    }
                    if crate::hash_defaults::callback(&obj.default).is_some() {
                        return Err("Hash default callback needs a Ruby call continuation".into());
                    }
                    (obj.default.clone(), st.clone())
                }
                "default=" => {
                    arity(args, 1)?;
                    (
                        args[0].clone(),
                        st.update(receiver, |o| o.default = args[0].clone())?,
                    )
                }
                "initialize" => {
                    if args.len() > 1 {
                        return Err("initialize arity".into());
                    }
                    (
                        receiver.clone(),
                        st.update(receiver, |o| {
                            o.pairs.clear();
                            o.default = args.first().cloned().unwrap_or(Value::Nil)
                        })?,
                    )
                }
                "keys" | "values" => {
                    arity(args, 0)?;
                    st.allocate(
                        "Array",
                        "Array",
                        Default::default(),
                        pairs
                            .iter()
                            .map(|(k, v)| if name == "keys" { k.clone() } else { v.clone() })
                            .collect(),
                    )
                }
                "to_h" if obj.class != "Hash" => {
                    arity(args, 0)?;
                    let (copy, state) = st.allocate("Hash", "Hash", Default::default(), vec![]);
                    let state = state.update(&copy, |out| {
                        out.pairs = obj.pairs.clone();
                        out.default = obj.default.clone();
                        crate::hash_keys::copy_layout(out, obj);
                    })?;
                    (copy, state)
                }
                "to_h" | "to_hash" => {
                    arity(args, 0)?;
                    (receiver.clone(), st.clone())
                }
                _ => return Err(format!("Hash intrinsic not migrated: {name}").into()),
            });
        }
    }
    if let Value::Integer(left) = receiver {
        if matches!(name, "to_s" | "inspect") {
            arity(args, 0)?;
            return Ok((Value::text(&left.to_string()), st.clone()));
        }
        if matches!(name, "to_i" | "to_int" | "__to_int") {
            arity(args, 0)?;
            return Ok((receiver.clone(), st.clone()));
        }
        arity(args, 1)?;
        if name == "==" && !matches!(args[0], Value::Integer(_))
            || name == "===" && matches!(args[0], Value::Nil | Value::Bool(_))
        {
            return Ok((Value::Bool(false), st.clone()));
        }
        let right = args[0].integer()?;
        let v = match name {
            "+" => Value::Integer(left + right),
            "-" => Value::Integer(left - right),
            "*" => Value::Integer(left * right),
            "/" => Value::Integer(floor_div(left, right).map_err(Failure::Ruby)?),
            "%" => {
                let q = floor_div(left, right).map_err(Failure::Ruby)?;
                Value::Integer(left - q * right)
            }
            "==" | "===" => Value::Bool(left == right),
            "<" => Value::Bool(left < right),
            "<=" => Value::Bool(left <= right),
            ">" => Value::Bool(left > right),
            ">=" => Value::Bool(left >= right),
            "&" => Value::Integer(left & right),
            "|" => Value::Integer(left | right),
            "<<" => Value::Integer(left << right.to_usize().ok_or("shift count")?),
            ">>" => Value::Integer(left >> right.to_usize().ok_or("shift count")?),
            _ => return Err(format!("Integer intrinsic not migrated: {name}").into()),
        };
        return Ok((v, st.clone()));
    }
    if let Value::Bytes(left) = receiver {
        match name {
            "+" => {
                arity(args, 1)?;
                if let Value::Bytes(right) = &args[0] {
                    let mut b = left.as_ref().clone();
                    b.extend_from_slice(right);
                    return Ok((Value::Bytes(Rc::new(b)), st.clone()));
                }
            }
            "to_s" | "to_str" => {
                arity(args, 0)?;
                return Ok((receiver.clone(), st.clone()));
            }
            "bytesize" => {
                arity(args, 0)?;
                return Ok((Value::int(left.len() as i64), st.clone()));
            }
            "==" => {
                arity(args, 1)?;
                return Ok((Value::Bool(receiver == &args[0]), st.clone()));
            }
            _ => {}
        }
    }
    if name == "==" || name == "equal?" || (name == "===" && matches!(receiver, Value::Symbol(_))) {
        arity(args, 1)?;
        return Ok((Value::Bool(*receiver == args[0]), st.clone()));
    }
    Err(format!("intrinsic not migrated: {}#{name}", receiver.class()).into())
}
