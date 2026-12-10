//! Class and nil alternatives correlated with a native exception.
use crate::{
    builtins::Failure,
    dynamic,
    exception_union::{self, Alternatives, CLASS},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn make(status: Value, choices: Vec<(u32, Value)>) -> Value {
    if let Some((_, first)) = choices.first() {
        if choices.iter().all(|(_, value)| value == first) {
            return first.clone();
        }
    }
    Alternatives::make(CLASS, status, choices)
}

pub(crate) fn read(value: &Value) -> Option<Alternatives<'_>> {
    Alternatives::read(CLASS, value)
}

/// Recognize a class obtained from another argument's shared exception.
/// Its tag can be rebuilt from that argument in the native activation.
pub(crate) fn exception_argument(m: &Machine, args: &[Value], position: usize) -> Option<usize> {
    if let Value::Class(class) = &args[position] {
        return args.iter().position(|value| {
            if let Some(errors) = Alternatives::exception(value) {
                let possible = errors.possible(m);
                !possible.is_empty() && possible.iter().all(|(_, error)| error.class() == class.as_ref())
            } else {
                matches!(value, Value::Error { class: error_class, .. } if error_class == class)
            }
        });
    }
    let classes = read(&args[position])?;
    let choices = classes.possible(m);
    args.iter().enumerate().find_map(|(index, value)| {
        let errors = Alternatives::exception(value)?;
        if errors.status != classes.status {
            return None;
        }
        let variants = errors.possible(m);
        (!choices.is_empty() && choices.len() == variants.len()
            && choices.iter().zip(variants).all(|(&(tag, class), (error_tag, error))| {
                tag == error_tag && matches!(class, Value::Class(name) if name.as_ref() == error.class())
            })).then_some(index)
    })
}

pub(crate) fn exception_class(m: &Machine, error: &Value) -> Value {
    if let Some(errors) = Alternatives::exception(error) {
        make(errors.status.clone(), errors.possible(m).into_iter()
            .map(|(code, error)| (code, Value::Class(error.class().into()))).collect())
    } else {
        Value::Class(error.class().into())
    }
}

pub(crate) fn condition(m: &Machine, value: &Value, nil_test: bool) -> Option<Value> {
    let alternatives = read(value)?;
    let variants = alternatives.possible(m);
    let count = variants.len();
    let mut matched = Vec::new();
    let mut runtime = Vec::new();
    for (code, value) in variants {
        let known = if nil_test { value.nil_known() } else { value.truth_known() };
        match known {
            Some(true) => matched.push(code),
            Some(false) => {}
            None => runtime.push((code, value)),
        }
    }
    let mut result = alternatives.predicate(m, matched, count);
    for (code, value) in runtime {
        let selector = alternatives.predicate(m, vec![code], count);
        let mut arena = m.expressions.borrow_mut();
        use crate::expr::{PureOp, Types};
        let test = arena.apply(if nil_test { PureOp::IsNil } else { PureOp::Truth },
            vec![value.clone()], Types::BOOL);
        result = arena.select(selector, test, result).ok()?;
    }
    Some(result)
}

pub(crate) enum Selection {
    Value(Value),
    Refine(Step),
}

pub(crate) fn select(
    m: &Machine, alternatives: &Alternatives<'_>, choices: Vec<(u32, Value)>,
) -> Result<Selection, Failure> {
    let (_, first) = choices.first().ok_or("empty class alternatives")?;
    let matching: Vec<_> = choices.iter().filter_map(|(code, value)| (value == first).then_some(*code)).collect();
    Ok(if matching.len() == choices.len() {
        Selection::Value(first.clone())
    } else {
        Selection::Refine(alternatives.refine(m, matching))
    })
}

pub(crate) fn send(
    m: &mut Machine, alternatives: &Alternatives<'_>, name: &str, args: &[Value], implicit: bool,
) -> Result<Option<Selection>, Failure> {
    let variants = alternatives.possible(m);
    let mut owners = Vec::with_capacity(variants.len());
    for &(_, value) in &variants {
        let Ok(owner) = m.world.owner(value, &m.state) else { return Ok(None) };
        if !exception_union::intrinsic(m, &owner, name, implicit)?
            || (name == "respond_to?" && crate::reflection::response_hook(&mut m.world, &owner)?.is_some())
        {
            return Ok(None);
        }
        owners.push(owner);
    }
    let all_classes = variants.iter().all(|&(_, value)| matches!(value, Value::Class(_)));
    let mut choices = Vec::with_capacity(variants.len());
    // Source calls and operations requiring a concrete class use normal dispatch.
    match (name, args) {
        ("superclass", []) if all_classes => {
            for &(code, value) in &variants {
                let Value::Class(class) = value else { unreachable!() };
                if m.world.classes[class.as_ref()]["module"] == true {
                    return Ok(None);
                }
                let result = dynamic::send(m, value, name, args, implicit)?.ok_or("class superclass")?;
                choices.push((code, result));
            }
            return Ok(Some(Selection::Value(make(alternatives.status.clone(), choices))));
        }
        ("nil?" | "!", []) => {
            let mut accepted = Vec::new();
            for (&(code, value), owner) in variants.iter().zip(&owners) {
                dynamic::verify(m, owner, name, implicit)?;
                let outcome = if name == "nil?" { value.nil_known() } else { value.truth_known().map(|truth| !truth) };
                let Some(outcome) = outcome else { return Ok(None) };
                if outcome {
                    accepted.push(code);
                }
            }
            return Ok(Some(Selection::Value(alternatives.predicate(m, accepted, variants.len()))));
        }
        ("respond_to?", _) => {
            for (&(code, _), owner) in variants.iter().zip(&owners) {
                dynamic::verify(m, owner, name, implicit)?;
                choices.push((code, crate::reflection::static_response(m, owner, args)?));
            }
        }
        ("<" | "<=" | ">" | ">=" | "==" | "equal?", [Value::Class(_)]) if all_classes => {
            for &(code, value) in &variants {
                let Some(result) = dynamic::send(m, value, name, args, implicit)? else { return Ok(None) };
                choices.push((code, result));
            }
        }
        ("name" | "to_s", []) if all_classes =>
            return class_names(m, alternatives, &variants, &owners, name, implicit),
        _ => return Ok(None),
    }
    if choices.iter().all(|(_, value)| matches!(value, Value::Bool(_))) {
        let accepted = choices.iter().filter_map(|(code, value)| {
            (value == &Value::Bool(true)).then_some(*code)
        }).collect();
        return Ok(Some(Selection::Value(alternatives.predicate(m, accepted, choices.len()))));
    }
    select(m, alternatives, choices).map(Some)
}

fn class_names(
    m: &mut Machine, alternatives: &Alternatives<'_>, variants: &[(u32, &Value)],
    owners: &[String], name: &str, implicit: bool,
) -> Result<Option<Selection>, Failure> {
    let mut groups = Vec::<(Value, Vec<u32>)>::new();
    let mut ascii = None;
    for &(code, value) in variants {
        let Value::Class(class) = value else { unreachable!() };
        let metadata = &m.world.classes[class.as_ref()];
        let display = metadata["display_name"].as_str()
            .or_else(|| (metadata["anonymous"] != true).then_some(class.as_ref()));
        let key = if name == "name" {
            display.map_or(Value::Nil, |_| value.clone())
        } else {
            let Some(display) = display.filter(|_| !class.starts_with("SingletonClass:")) else {
                return Ok(None);
            };
            if ascii.replace(display.is_ascii()).is_some_and(|mode| mode != display.is_ascii()) {
                return Ok(None);
            }
            Value::text(display)
        };
        if let Some((_, codes)) = groups.iter_mut().find(|(value, _)| value == &key) {
            codes.push(code);
        } else {
            groups.push((key, vec![code]));
        }
    }
    for owner in owners {
        dynamic::verify(m, owner, name, implicit)?;
    }
    let cached = name == "name";
    let mut choices = Vec::new();
    for (value, codes) in groups {
        let value = if cached && value != Value::Nil {
            dynamic::send(m, &value, name, &[], implicit)?.ok_or("class name")?
        } else {
            value
        };
        choices.push((value, codes));
    }
    let (mut value, _) = choices.pop().ok_or("empty class alternatives")?;
    for (choice, codes) in choices.into_iter().rev() {
        let test = alternatives.test(m, codes);
        value = m.expressions.borrow_mut().select(test, choice, value)?;
    }
    if cached {
        // Select the existing class-specific name header, including nil.
        return Ok(Some(Selection::Value(value)));
    }
    // Class#to_s makes a fresh String on every invocation.
    use crate::expr::{Encoding, Types};
    let mut arena = m.expressions.borrow_mut();
    let text = arena.fresh_copy(value);
    let text = if ascii == Some(true) { arena.encoded(text, Encoding::Ascii, Types::BYTES) } else { text };
    Ok(Some(Selection::Value(text)))
}

pub(crate) fn hash_argument(
    m: &mut Machine, receiver: &Value, name: &str, implicit: bool, alternatives: &Alternatives<'_>,
) -> Result<Option<Selection>, Failure> {
    if !matches!(name, "[]" | "key?" | "has_key?" | "include?" | "member?") {
        return Ok(None);
    }
    let receiver = if matches!(receiver, Value::Saved(id) if m.world.objects[id]["kind"] == "Hash"
        && m.world.objects[id]["singleton_class"].is_null())
    {
        m.materialize(receiver)?
    } else {
        receiver.clone()
    };
    let Value::Local(id) = &receiver else { return Ok(None) };
    let object = m.state.object(&receiver)?;
    if object.kind != "Hash" || m.state.runtime_hashes.contains_key(id)
        || object.default != Value::Nil
        || object.pairs.iter().any(|(key, _)| read(key).is_some())
        || !exception_union::intrinsic(m, &object.class.clone(), name, implicit)?
    {
        return Ok(None);
    }
    let owner = m.world.owner(&receiver, &m.state)?;
    if name == "[]" && !exception_union::intrinsic(m, &owner, "default", false)? {
        return Ok(None);
    }
    let mut choices = Vec::new();
    for (code, key) in alternatives.possible(m) {
        let (result, _) = crate::builtins::send(&receiver, name, std::slice::from_ref(key), &m.state)?;
        choices.push((code, result));
    }
    dynamic::verify(m, &owner, name, implicit)?;
    if name == "[]" {
        dynamic::verify(m, &owner, "default", false)?;
    }
    select(m, alternatives, choices).map(Some)
}
