//! Local reflective constant lookup from a proved finite identifier alphabet.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, Expressions, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Alphabet {
    pub head: Vec<char>,
    pub tail: Vec<char>,
}

impl Alphabet {
    pub(crate) fn mapped(&self, mut map: impl FnMut(char) -> Option<char>) -> Option<Self> {
        let mut change = |values: &[char]| {
            let mut result = values.iter().map(|c| map(*c)).collect::<Option<Vec<_>>>()?;
            result.sort_unstable();
            result.dedup();
            Some(result)
        };
        Some(Self {
            head: change(&self.head)?,
            tail: change(&self.tail)?,
        })
    }

    fn valid_name(&self) -> bool {
        // Ruby's UTF-8 identifier admits multibyte suffix characters,
        // including those outside Unicode's identifier categories.
        !self.head.is_empty()
            && self.head.iter().all(|c| c.is_uppercase())
            && self.tail.iter().all(|c| c.is_ascii_alphanumeric() || *c == '_' || !c.is_ascii())
    }
}

pub(crate) fn alphabet(arena: &Expressions, value: &Value, depth: usize) -> Option<Alphabet> {
    if depth >= 64 {
        return None;
    }
    // ASCII spelling is independent of the tag, including when a slice
    // or a case conversion is known by its bytes alone.
    if let Some((bytes, mode)) = arena.literal_content(value).or_else(||
        arena.literal_bytes(value).filter(|bytes| bytes.is_ascii()).map(|bytes| (bytes, Encoding::Ascii))
    ) {
        if mode != Encoding::Utf8 && !bytes.is_ascii() {
            return None;
        }
        let mut chars = std::str::from_utf8(&bytes).ok()?.chars();
        return Some(Alphabet {
            head: vec![chars.next()?],
            tail: chars.collect(),
        });
    }
    let Value::Dynamic { id, .. } = value else {
        return None;
    };
    match arena.nodes.get(id.0 as usize)? {
        Expr::MatchCapture { alphabet, .. } | Expr::TranslateAscii { alphabet, .. }
        | Expr::RegionValue { alphabet, .. } => {
            alphabet.as_deref().cloned()
        }
        Expr::Copy { value } | Expr::KnownBytes { value, .. } | Expr::Snapshot { value, .. } =>
            alphabet(arena, value, depth + 1),
        Expr::Select { yes, no, .. } if *no == Value::Nil && expr::types(value) == Some(Types::BYTES) => alphabet(arena, yes, depth + 1),
        Expr::Select { yes, no, .. } if *yes == Value::Nil && expr::types(value) == Some(Types::BYTES) => alphabet(arena, no, depth + 1),
        Expr::Encoded { value, encoding, .. } => {
            let alphabet = alphabet(arena, value, depth + 1)?;
            (*encoding == Encoding::Utf8
                || alphabet
                    .head
                    .iter()
                    .chain(&alphabet.tail)
                    .all(char::is_ascii))
            .then_some(alphabet)
        }
        Expr::Apply {
            op: PureOp::Upcase,
            args,
        } => alphabet(arena, &args[0], depth + 1)?
            .mapped(|c| c.is_ascii().then(|| c.to_ascii_uppercase())),
        Expr::Apply {
            op: PureOp::Downcase,
            args,
        } => alphabet(arena, &args[0], depth + 1)?
            .mapped(|c| c.is_ascii().then(|| c.to_ascii_lowercase())),
        _ => None,
    }
}

pub(crate) fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if matches!(name, "const_defined?" | "const_get") && m.contracts.is_some() {
        if let (Value::Class(namespace), [key] | [key, Value::Bool(true)]) = (receiver, args) {
            let key = match key {
                Value::Symbol(value) => Value::text(value),
                _ => key.clone(),
            };
            let literal = {
                let arena = m.expressions.borrow();
                alphabet(&arena, &key, 0).filter(Alphabet::valid_name)
                    .and_then(|_| arena.literal_bytes(&key))
            };
            if let Some(bytes) = literal {
                let identifier = std::str::from_utf8(&bytes).map_err(|_| "constant name encoding")?;
                let owner = m.world.owner(receiver, &m.state)?;
                verify(m, &owner, name, implicit)?;
                if name == "const_get" {
                    for ancestor in m.world.ancestors(namespace)? {
                        if let Some(value) = crate::namespaces::local(m, &ancestor, identifier, false)? {
                            return returning(m, value, destination);
                        }
                    }
                    return Err("unresolved constant lookup requires const_missing".into());
                }
                let exists = m.world.ancestors(namespace)?.iter().any(|class| {
                    m.world.classes[class]["constants"].get(identifier).is_some() ||
                        m.world.snapshot["constant_autoloads"].as_array().is_some_and(|entries| {
                            entries.iter().any(|entry| entry["owner"] == *class && entry["name"] == identifier)
                        })
                });
                return returning(m, Value::Bool(exists), destination);
            }
        }
    }
    let (Value::Class(namespace), [key, Value::Bool(false)]) = (receiver, args) else {
        return Ok(None);
    };
    if !matches!(name, "const_defined?" | "const_get") || m.contracts.is_none() {
        return Ok(None);
    }
    let key = match key {
        Value::Symbol(value) => Value::text(value),
        _ if expr::types(key) == Some(Types::BYTES) => key.clone(),
        _ => return Ok(None),
    };
    let arena = m.expressions.borrow();
    let Some(alphabet) = alphabet(&arena, &key, 0).filter(Alphabet::valid_name) else {
        return Ok(None);
    };
    let literal = arena.literal_bytes(&key);
    drop(arena);
    let owner = m.world.owner(receiver, &m.state)?;
    verify(m, &owner, name, implicit)?;
    let constants = &m.world.classes[namespace.as_ref()]["constants"];
    let mut names = constants
        .as_object()
        .into_iter()
        .flatten()
        .map(|(name, _)| name.clone())
        .collect::<std::collections::BTreeSet<_>>();
    names.extend(
        m.world.snapshot["constant_autoloads"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|row| row["owner"] == namespace.as_ref())
            .filter_map(|row| row["name"].as_str().map(str::to_owned)),
    );
    for candidate in names {
        let mut chars = candidate.chars();
        if !chars.next().is_some_and(|head| alphabet.head.contains(&head))
            || !chars.all(|tail| alphabet.tail.contains(&tail))
        {
            continue;
        }
        let matches = if let Some(literal) = &literal {
            literal == candidate.as_bytes()
        } else {
            let test = m.expressions.borrow_mut().apply(
                PureOp::Equal,
                vec![key.clone(), Value::text(&candidate)],
                Types::BOOL,
            );
            match m.resolve(&test).truth_known() {
                Some(matches) => matches,
                None => {
                    return Ok(Some(Step::Refine {
                        value: test,
                        nil_test: false,
                    }))
                }
            }
        };
        if !matches {
            continue;
        }
        let value = if name == "const_defined?" {
            Value::Bool(true)
        } else {
            crate::namespaces::local(m, namespace, &candidate, false)?.ok_or("unresolved constant lookup")?
        };
        return returning(m, value, destination);
    }
    if name == "const_defined?" {
        return returning(m, Value::Bool(false), destination);
    }
    if m.world.lookup(&owner, "const_missing", true, true, false, None)?
        .is_some_and(|(rid, _, entry)| m.world.snapshot["core_methods"][entry].as_u64() != Some(rid))
    {
        return Err("dynamic const_missing requires Symbol dispatch".into());
    }
    verify(m, &owner, "const_missing", true)?;
    verify(m, "String", "+", false)?;
    let prefix = if namespace.as_ref() == "Object" {
        "uninitialized constant ".to_owned()
    } else {
        format!("uninitialized constant {namespace}::")
    };
    let message = m.expressions.borrow_mut().apply(
        PureOp::Concat,
        vec![Value::text(&prefix), key],
        Types::BYTES,
    );
    Err(Failure::Ruby(Value::Error {
        class: "NameError".into(),
        message: Box::new(message),
        identity: Box::new(Value::Nil),
        backtrace: Box::new(Value::Nil),
        cause: Box::new(Value::Nil),
        cause_explicit: false,
    }))
}

fn returning(m: &mut Machine, value: Value, destination: usize) -> Result<Option<Step>, Failure> {
    m.reload()?;
    let caller = m.stack.last_mut().ok_or("constant lookup continuation")?;
    caller.registers[destination] = value;
    caller.pc += 1;
    Ok(Some(Step::Continue))
}
