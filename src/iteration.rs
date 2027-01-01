//! A method Enumerator records a closed receiver, selector and positional arguments.
//! The producer runs only when iteration is requested.
use num_traits::ToPrimitive;
use std::{cell::RefCell, rc::Rc};
use crate::{arrays::returning, builtins::Failure, dynamic::verify,
    machine::{Activation, Call, Completion, Machine, SourceRun, Step}, value::Value};

pub(crate) const YIELD_RECORD: u64 = u64::MAX;
const RESUME_BUDGET: usize = 8192;

#[derive(Clone, Debug)]
struct Resume {
    frames: Vec<Activation>,
    destination: usize,
}

/// Shared tickets are unique across analysis branches. The live ticket and
/// its heap roots belong to the Enumerator's branch-local state.
#[derive(Clone, Debug, Default)]
pub(crate) struct Resumes(Rc<RefCell<Vec<Rc<Resume>>>>);

pub(crate) fn enumerable(name: &str) -> bool {
    matches!(name, "find" | "detect" | "each_with_index" | "entries" | "to_a" | "map" | "collect"
        | "find_all" | "select" | "reject" | "drop" | "drop_while" | "take" | "take_while"
        | "flat_map" | "each_cons" | "each_slice" | "group_by" | "sort_by" | "first" | "count"
         | "max_by" | "min_by" | "minmax_by" | "none?" | "one?" | "all?"
        | "any?" | "each_with_object" | "reverse_each"
        | "to_h" | "cycle" | "find_index" | "zip" | "filter_map" | "grep_v" | "tally" | "each_entry"
        | "chunk" | "chunk_while")
}

pub(crate) fn hash_method(name: &str) -> bool {
    matches!(name, "select!" | "reject!" | "merge!" | "update" | "delete_if" | "keep_if" | "dig"
        | "transform_keys" | "transform_keys!" | "transform_values" | "transform_values!")
}

pub(crate) fn scalar_method(value: &Value, name: &str) -> bool {
    match value {
        Value::Integer(_) | Value::Float(_) => matches!(name, "nonzero?" | "step" | "ceildiv" | "div"
            | "even?" | "odd?" | "gcd" | "lcm" | "gcdlcm" | "digits" | "pow"),
        Value::Symbol(_) => matches!(name, "empty?" | "upcase" | "downcase" | "capitalize" | "casecmp" | "casecmp?"),
        Value::Nil => matches!(name, "to_a" | "to_h" | "to_f"),
        Value::Class(c) => c.as_ref() == "Integer" && name == "sqrt",
        _ => false,
    }
}

pub(crate) fn wrap(m: &mut Machine, target: Value, method: &str, args: Vec<Value>, dest: usize) -> Result<Option<Step>, Failure> {
    let value = allocate(m, vec![target, Value::Symbol(method.into()), Value::Sequence(args.into())]);
    returning(m, value, dest)
}

fn allocate(m: &mut Machine, fields: Vec<Value>) -> Value {
    let (value, state) = m.state.allocate("Enumerator", "MethodEnumerator", Default::default(), fields);
    m.state = state;
    value
}

fn active(site: &indexmap::IndexMap<String, Value>) -> bool {
    !site.contains_key("stopped") && (site.contains_key("position") || site.contains_key("resume"))
}

pub(crate) fn send(m: &mut Machine, receiver: &Value, owner: &str, name: &str,
    args: &[Value], block: &Value, implicit: bool, dest: usize) -> Result<Option<Step>, Failure> {
    if name == "chr" && crate::expr::types(receiver) == Some(crate::expr::Types::INT) {
        verify(m, owner, name, implicit)?;
        let unicode = match args {
            [] => false,
            [encoding] => {
                if crate::expr::types(encoding) != Some(crate::expr::Types::BYTES) {
                    return Err(Failure::Ruby(Value::error("TypeError")));
                }
                let encoding = m.expressions.borrow().literal_bytes(encoding).ok_or("Integer#chr needs a known encoding")?;
                if encoding.eq_ignore_ascii_case(b"UTF-8") { true }
                else if encoding.eq_ignore_ascii_case(b"ASCII-8BIT") || encoding.eq_ignore_ascii_case(b"BINARY") { false }
                else { return Err(Failure::Ruby(Value::error("ArgumentError"))); }
            }
            _ => return Err(crate::exceptions::wrong_arguments(args.len(), "0..1")),
        };
        let Value::Integer(code) = receiver else {
            return match crate::binary_codecs::runtime_character(m, receiver.clone(), unicode, "out of char range")? {
                std::ops::ControlFlow::Break(step) => Ok(Some(step)),
                std::ops::ControlFlow::Continue(value) => returning(m, value, dest),
            };
        };
        let limit = if unicode { 0x10ffff } else { 255 };
        let number = code.to_i64().filter(|number| (0..=limit).contains(number)).ok_or_else(|| {
            crate::binary_literals::error("RangeError", &format!("{code} out of char range"))
        })?;
        let bytes = if unicode { crate::binary_literals::encode_unicode(number)? } else { vec![number as u8] };
        let value = m.expressions.borrow_mut().fresh_copy(Value::Bytes(bytes.into()));
        return returning(m, value, dest);
    }
    if name == "__coerce_step_counter" && m.stack.last().is_some_and(|f| m.iteration_records.get("Integer#step") == Some(&f.record.id)) {
        if let (Value::Integer(n), [step]) = (receiver, args) {
            let value = match step {
                Value::Integer(_) => receiver.clone(),
                Value::Float(_) => Value::Float(n.to_f64().ok_or("step counter exceeds Float")?.to_bits()),
                _ => return Err("step needs a known numeric increment".into()),
            };
            return returning(m, value, dest);
        }
    }
    if owner == "Integer" && name == "infinite?" && args.is_empty() {
        verify(m, owner, name, implicit)?;
        return returning(m, Value::Nil, dest);
    }
    if let Value::Symbol(symbol) = receiver {
        if matches!(name, "upcase" | "downcase" | "capitalize" | "casecmp" | "casecmp?") &&
            (!symbol.is_ascii() || args.iter().any(|v| matches!(v, Value::Symbol(s) if !s.is_ascii()))) {
            return Err("Symbol case conversion needs known ASCII names".into());
        }
        let value = match (name, args) {
            ("<=>", [Value::Symbol(right)]) => Some(Value::int(symbol.as_bytes().cmp(right.as_bytes()) as i64)),
            ("<=>", [right]) if !matches!(right, Value::Dynamic { .. } | Value::Pointer { .. }) => Some(Value::Nil),
            ("to_sym" | "intern", []) => Some(receiver.clone()),
            ("size" | "length", []) => Some(Value::int(symbol.chars().count() as i64)),
            _ => None,
        };
        if let Some(value) = value {
            verify(m, owner, name, implicit)?;
            return returning(m, value, dest);
        }
    }
    if matches!(receiver, Value::Class(c) if c.as_ref() == "Enumerator") && name == "new" && *block == Value::Nil {
        verify(m, owner, name, implicit)?;
        verify(m, "Enumerator", "initialize", true)?;
        let Some((target, tail)) = args.split_first() else {
            return Err(Failure::Ruby(Value::error_with_message("ArgumentError",
                Value::text("wrong number of arguments (given 0, expected 1+)"))));
        };
        let (method, rest) = match tail.split_first() {
            None => ("each", tail),
            Some((Value::Symbol(method), rest)) => (method.as_ref(), rest),
            _ => return Err("bound Enumerator needs a known Symbol selector".into()),
        };
        return wrap(m, target.clone(), method, rest.to_vec(), dest);
    }
    if matches!(receiver, Value::Class(c) if c.as_ref() == "Enumerator") {
        if matches!(name, "new" | "produce") {
            verify(m, owner, name, implicit)?;
            let entry = format!("SingletonClass:Enumerator#{name}");
            return source_call(m, &entry, receiver, args, block, dest);
        }
        if name == "allocate" {
            return Err("Enumerator.allocate needs its native uninitialized state".into());
        }
    }
    if name == "loop" && args.is_empty() && *block == Value::Nil {
        verify(m, owner, name, implicit)?;
        return wrap(m, receiver.clone(), "loop", vec![], dest);
    }
    if matches!(name, "to_enum" | "enum_for") {
        verify(m, owner, name, implicit)?;
        verify(m, "SingletonClass:Enumerator", "new", false)?;
        verify(m, "Enumerator", "initialize", true)?;
        let (method, rest) = if let Some((first, rest)) = args.split_first() {
            if !matches!(first, Value::Symbol(_)) { return Err("bound Enumerator needs a known Symbol selector".into()); }
            (crate::class_objects::selector(m, first)?, rest)
        } else { ("each".into(), args) };
        return wrap(m, receiver.clone(), &method, rest.to_vec(), dest);
    }
    let object = m.state.object(receiver).ok();
    if let Some(object) = object.filter(|o| o.kind == "MethodEnumerator") {
        if matches!(name, "map" | "collect") && args.is_empty() && matches!(block, Value::Block { .. }) {
            if let [target, Value::Symbol(selector), Value::Sequence(stored)] = object.data.as_slice() {
                if selector.as_ref() == "each_with_index" && stored.is_empty() {
                    if let Some(array) = crate::runtime_hashes::shared_array(m, target) {
                        verify(m, owner, name, implicit)?;
                        verify(m, owner, "each", false)?;
                        return crate::host_each::indexed(m, array, Value::Nil, block, true, dest).map(Some);
                    }
                }
            }
        }
        if name.starts_with("__enum_") && m.stack.last().is_some_and(|frame| {
            frame.entry.as_deref().is_some_and(|entry| entry.starts_with("Enumerator#")
                && m.world.snapshot["core_methods"][entry].as_u64() == Some(frame.record.id))
        }) {
            if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
            let value = match name {
                "__enum_target" => object.data[0].clone(),
                "__enum_method" => object.data[1].clone(),
                "__enum_arguments" => {
                    let Value::Sequence(args) = &object.data[2] else {
                        return Err("malformed method Enumerator".into());
                    };
                    array(m, args.as_ref().clone())
                }
                _ => return Ok(None),
            };
            return returning(m, value, dest);
        }
        if matches!(name, "next" | "peek" | "next_values" | "peek_values" | "rewind") {
            verify(m, owner, name, implicit)?;
            return cursor(m, receiver, name, args, dest);
        }
        if name == "feed" {
            verify(m, owner, name, implicit)?;
            let [value] = args else { return Err(crate::exceptions::wrong_arguments(args.len(), 1)); };
            if m.state.frozen.contains(&receiver.local()?) { return Err(Failure::Ruby(Value::error("FrozenError"))); }
            if let Some(prior) = m.state.object(receiver)?.site.get("feed") {
                match m.resolve(prior).truth_known() {
                    Some(true) => return Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text("feed value already set")))),
                    Some(false) => (),
                    None => return Err(Failure::Refine(prior.clone())),
                }
            }
            m.state = m.state.update(receiver, |o| { o.site.insert("feed".into(), value.clone()); })?;
            return returning(m, Value::Nil, dest);
        }
        if name == "dup" && *block == Value::Nil {
            verify(m, owner, name, implicit)?;
            verify(m, owner, "initialize_copy", true)?;
            if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
            let object = m.state.object(receiver)?;
            if active(&object.site) { return Err(copy_error()); }
            let value = allocate(m, object.data.clone());
            return returning(m, value, dest);
        }
        if name == "with_index" && *block != Value::Nil && args.first().is_some_and(|a| !matches!(a, Value::Integer(_) | Value::Nil)) {
            let class = m.world.owner(&args[0], &m.state)?;
            if !crate::reflection::presence(&m.world, &class, "to_int")?.0 {
                verify(m, owner, name, implicit)?;
                return Err(Failure::Ruby(Value::error_with_message("TypeError",
                    Value::text(&format!("{class} cannot be converted to Integer")))));
            }
        }
        if matches!(name, "clone" | "initialize_copy" | "instance_variables" | "instance_variable_get" | "instance_variable_defined?" | "instance_variable_set" | "remove_instance_variable") {
            return Err("Enumerator operation needs represented native fields".into());
        }
    }
    if name == "each" && object.is_some_and(|o| o.kind == "MethodEnumerator") {
        verify(m, owner, name, implicit)?;
        if *block == Value::Nil && args.is_empty() { return returning(m, receiver.clone(), dest); }
        if !args.is_empty() && m.state.object(receiver).ok().is_some_and(|o| active(&o.site)) {
            return Err(copy_error());
        }
        let [target, Value::Symbol(selector), Value::Sequence(stored)] = m.state.object(receiver)?.data.as_slice()
            else { return Err("malformed method Enumerator".into()); };
        let target = target.clone();
        let selector = selector.to_string();
        let mut values = stored.as_ref().clone();
        if !args.is_empty() {
            verify(m, owner, "dup", false)?;
            verify(m, owner, "initialize_copy", true)?;
        }
        if *block == Value::Nil {
            values.extend_from_slice(args);
            return wrap(m, target, &selector, values, dest);
        }
        // mruby 4.0 invokes the block on the original Enumerator. Extra
        // arguments are stored only on the Enumerator returned without a block.
        verify(m, owner, "__enumerator_block_call", true)?;
        let target_owner = m.world.owner(&target, &m.state)?;
        verify(m, &target_owner, "__send__", false)?;
        return m.call(target, &selector, values, block.clone(), true, vec![], dest).map(Some);
    }
    if *block == Value::Nil && args.is_empty() && match owner {
        "Array" => matches!(name, "each" | "each_index" | "map" | "map!" | "collect" | "collect!" |
            "select" | "find_all" | "reject" | "delete_if" | "keep_if" | "reverse_each" | "index" | "rindex"),
        "Hash" => matches!(name, "each" | "each_pair" | "each_key" | "each_value" | "select" | "reject" | "select!" | "reject!" | "delete_if" | "keep_if"),
        "Integer" => name == "times",
        _ => false,
    } {
        verify(m, owner, name, implicit)?;
        return wrap(m, receiver.clone(), name, vec![], dest);
    }
    Ok(None)
}

fn copy_error() -> Failure {
    Failure::Ruby(Value::error_with_message("TypeError", Value::text("can't copy execution context")))
}

fn source_call(m: &Machine, entry: &str, receiver: &Value, args: &[Value], block: &Value,
    destination: usize) -> Result<Option<Step>, Failure> {
    let rid = m.world.snapshot["core_methods"][entry].as_u64().ok_or("missing Enumerator source body")?;
    Ok(Some(Step::Call(Call {
        rid, receiver: receiver.clone(), args: args.to_vec(), closure: Value::Nil, block: block.clone(),
        entry: Some(entry.into()), keywords: vec![], destination,
    })))
}

fn array(m: &mut Machine, values: Vec<Value>) -> Value {
    let (array, state) = m.state.allocate("Array", "Array", Default::default(), values);
    m.state = state;
    array
}

// Built-in loops can advance an index. Ruby producers save their source
// activations at the yield, including the destination for a future feed.
fn cursor(m: &mut Machine, receiver: &Value, name: &str, args: &[Value], dest: usize) -> Result<Option<Step>, Failure> {
    if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
    if m.active_enumerators.contains(receiver) {
        return Err("cannot re-enter a running source Enumerator".into());
    }
    let object = m.state.object(receiver)?;
    let [target, Value::Symbol(method), Value::Sequence(stored)] = object.data.as_slice()
        else { return Err("malformed method Enumerator".into()); };
    let target = target.clone();
    let owner = m.world.owner(&target, &m.state)?;
    let array = method.as_ref() == "each" && owner == "Array" && m.state.object(&target).is_ok_and(|o| o.kind == "Array");
    let range = method.as_ref() == "each" && owner == "Range"
        && m.state.object(&target).is_ok_and(|o| o.kind == "Range" && o.class == "Range");
    let times = method.as_ref() == "times" && matches!(target, Value::Integer(_));
    let method = method.to_string();
    let has_arguments = !stored.is_empty();
    let cached = object.site.get("lookahead").cloned();
    let stopped = object.site.get("stopped").cloned();
    let index = object.site.get("position").map(Value::small).transpose()?.unwrap_or(0);
    if m.state.frozen.contains(&receiver.local()?) {
        return Err("external iteration on a frozen Enumerator needs its native write checks".into());
    }
    if name == "rewind" {
        verify(m, &owner, "respond_to?", false)?;
        verify(m, &owner, "respond_to_missing?", true)?;
        if crate::reflection::presence(&m.world, &owner, "rewind")?.0 {
            let mut child = m.clone();
            match child.call(target, "rewind", vec![], Value::Nil, false, vec![], dest)? {
                Step::Call(call) => { child.known_callback(call)?; }
                Step::Continue if child.effects.len() == m.effects.len() => {
                    child.stack = m.stack.clone();
                    child.reload()?;
                }
                _ => return Err("Enumerator rewind needs a source-known target callback".into()),
            }
            *m = child;
        }
        m.state = m.state.update(receiver, |o| o.site.clear())?;
        return returning(m, receiver.clone(), dest);
    }
    if let Some(error) = stopped { return Err(Failure::Ruby(error)); }
    let values = if let Some(Value::Sequence(values)) = cached {
        if name.starts_with("next") { m.state = m.state.update(receiver, |o| { o.site.shift_remove("lookahead"); })?; }
        values
    } else if !has_arguments && (array || range || times)
        && original_method(m, &m.world.owner(receiver, &m.state)?, "each")?
        && original_method(m, &owner, &method)? {
        verify(m, "Enumerator", "each", false)?;
        verify(m, &owner, &method, true)?;
        let next = if array {
            m.state.object(&target)?.data.get(index as usize).cloned()
        } else if range {
            crate::ranges::cursor_value(m, &target, index)?
        } else {
            (num_bigint::BigInt::from(index) < *target.integer()?).then(|| Value::int(index))
        };
        let Some(value) = next else { return stopped_with(m, receiver, target); };
        let position = Value::int(index.checked_add(1).ok_or("Enumerator position exceeds static range")?);
        m.state = m.state.update(receiver, |o| {
            o.site.insert("position".into(), position);
            if index != 0 { o.site.shift_remove("feed"); }
        })?;
        Rc::new(vec![value])
    } else {
        match resume(m, receiver, dest)? {
            SourceRun::Yield(values, _) => Rc::new(values),
            SourceRun::Complete(Completion::Return(value)) => return stopped_with(m, receiver, value),
            SourceRun::Complete(Completion::Raise(error)) => return Err(Failure::Ruby(error)),
            SourceRun::Complete(Completion::Control(_)) => {
                return Err("Enumerator producer control transfer crossed its boundary".into());
            }
        }
    };
    if name.starts_with("peek") {
        m.state = m.state.update(receiver, |o| {
            o.site.insert("lookahead".into(), Value::Sequence(values.clone()));
        })?;
    }
    let value = match (name.ends_with("_values"), values.as_slice()) {
        (false, []) => Value::Nil,
        (false, [single]) => single.clone(),
        _ => self::array(m, values.as_ref().clone()),
    };
    returning(m, value, dest)
}

fn original_method(m: &mut Machine, owner: &str, selector: &str) -> Result<bool, Failure> {
    Ok(m.world.lookup(owner, selector, true, true, false, None)?
        .is_none_or(|(id, _, key)| m.world.snapshot["core_methods"][&key].as_u64() == Some(id)))
}

fn stopped_with(m: &mut Machine, receiver: &Value, value: Value) -> Result<Option<Step>, Failure> {
    let fields = indexmap::IndexMap::from([
        ("message".into(), Value::text("iteration reached an end")), ("result".into(), value),
    ]);
    let error = crate::exceptions::new_error(m, "StopIteration", fields);
    m.state = m.state.update(receiver, |o| {
        o.site.shift_remove("feed");
        o.site.insert("stopped".into(), error.clone());
    })?;
    Err(Failure::Ruby(error))
}

fn resume(m: &mut Machine, receiver: &Value, destination: usize) -> Result<SourceRun, Failure> {
    let boundary = m.stack.len();
    if boundary >= 64 || m.records.contains_key(&YIELD_RECORD) {
        return Err("source Enumerator exceeds its producer limits".into());
    }
    let mut child = m.clone();
    child.flush()?;
    child.active_enumerators.push(receiver.clone());
    let object = child.state.object(receiver)?;
    let started = if let Some(Value::Sequence(ticket)) = object.site.get("resume") {
        let id = ticket.first().ok_or("missing source Enumerator ticket")?.small()? as usize;
        let saved = child.enumerator_resumes.0.borrow().get(id).cloned().ok_or("missing source Enumerator continuation")?;
        let value = object.site.get("feed").cloned().unwrap_or(Value::Nil);
        let value = match child.resolve(&value).truth_known() {
            Some(true) => value,
            Some(false) => Value::Nil,
            None => return Err(Failure::Refine(value)),
        };
        child.stack.extend(saved.frames.iter().cloned());
        child.reload()?;
        let next = child.stack.last().ok_or("missing source Enumerator frame")?.pc + 1;
        child.resume_value(value, saved.destination, next)?;
        child.state = child.state.update(receiver, |o| {
            o.site.shift_remove("feed");
            o.site.shift_remove("resume");
        })?;
        None
    } else {
        let frame = child.stack.last().ok_or("missing source Enumerator caller")?.frame.local()?;
        let block = Value::Block {
            rid: YIELD_RECORD, receiver: Box::new(receiver.clone()), frame,
            incoming: Box::new(Value::Nil), strict: true, copy: None,
        };
        match child.call(receiver.clone(), "each", vec![], block, false, vec![], destination) {
            Ok(Step::Call(call)) => { child.enter(call)?; None }
            Ok(Step::Continue) => Some(SourceRun::Complete(Completion::Return(
                child.stack.last().ok_or("missing source Enumerator caller")?.registers[destination].clone()
            ))),
            Err(Failure::Ruby(error)) => Some(SourceRun::Complete(Completion::Raise(error))),
            Err(error) => return Err(error),
            _ => return Err("external iteration needs a source-known producer".into()),
        }
    };
    let outcome = match started {
        Some(outcome) => outcome,
        None => child.run_until_yield(boundary, Some(receiver))?,
    };
    if child.effects.len() != m.effects.len() {
        return Err("source Enumerator producer needs an ordered runtime effect".into());
    }
    if let SourceRun::Yield(_, destination) = &outcome {
        let frames = child.stack.split_off(boundary);
        let mut roots = vec![Value::Nil];
        for frame in &frames {
            roots.extend([&frame.frame, &frame.receiver, &frame.closure, &frame.block].into_iter().cloned());
            roots.extend(frame.args.iter().cloned());
            roots.extend(frame.keywords.iter().flat_map(|(key, value)| [key.clone(), value.clone()]));
            frame.continuation_values(&mut |value| { roots.push(value.clone()); true });
        }
        let mut resumes = child.enumerator_resumes.0.borrow_mut();
        if resumes.len() >= RESUME_BUDGET {
            return Err(Failure::Budget("source Enumerator suspension budget exhausted".into()));
        }
        roots[0] = Value::int(resumes.len() as i64);
        resumes.push(Rc::new(Resume { frames, destination: *destination }));
        drop(resumes);
        child.state = child.state.update(receiver, |o| {
            o.site.insert("resume".into(), Value::Sequence(roots.into()));
        })?;
    }
    child.active_enumerators.pop();
    child.stack = m.stack.clone();
    child.reload()?;
    *m = child;
    Ok(outcome)
}

// These mruby 4.0 methods differ from the previous runtime in return values,
// infinity handling or case conversion. Link their original method and block
// records into the same analyzer that evaluates the selected legacy bodies.
pub(crate) fn selected_body(m: &mut Machine, owner: &str, entry: &str, saved: u64) -> Result<u64, Failure> {
    let key = match entry {
        "Numeric#step" => match owner {
            "Integer" => "Integer#step", "Float" => "Float#step",
            _ => return Err("Numeric step needs a known Integer or Float".into()),
        },
        "Array#dig" | "Array#repeated_combination" | "Array#repeated_permutation" | "Array#__repeated_combination"
        | "Enumerable#zip" | "Enumerable#cycle" | "Enumerable#to_h" => entry,
        "Method#to_proc" | "Method#<<" | "Method#>>" | "Proc#<<" | "Proc#>>" | "Proc#curry" => entry,
        "Hash#merge" => entry,
        "Hash#update" => "Hash#merge!",
        entry if entry.strip_prefix("Hash#").is_some_and(hash_method) => entry,
        "Struct#each" | "Struct#each_pair" | "Struct#dig" | "Struct#select" => entry,
        "Enumerable#each_slice" | "Enumerable#each_cons" | "Enumerable#flat_map" |
        "Symbol#capitalize" | "Symbol#casecmp" | "Symbol#casecmp?" | "Symbol#downcase" | "Symbol#upcase" => entry,
        _ => return Ok(saved),
    };
    if let Some(id) = m.iteration_records.get(key) { return Ok(*id); }
    type Bodies = std::sync::OnceLock<std::collections::BTreeMap<String, Vec<serde_json::Value>>>;
    static ITERATION: Bodies = Bodies::new();
    static STRUCT: Bodies = Bodies::new();
    static HASH: Bodies = Bodies::new();
    static METHOD: Bodies = Bodies::new();
    static SEQUENCE: Bodies = Bodies::new();
    let (cache, json) = match key.split_once('#').map(|(class, _)| class) {
        Some("Struct") => (&STRUCT, include_str!("contracts/struct_methods.json")),
        Some("Method" | "Proc") => (&METHOD, include_str!("contracts/method_bodies.json")),
        Some("Hash") => (&HASH, include_str!("contracts/hash_methods.json")),
        _ if matches!(key, "Array#dig" | "Array#repeated_combination" | "Array#repeated_permutation" | "Array#__repeated_combination"
            | "Enumerable#zip" | "Enumerable#cycle" | "Enumerable#to_h") =>
            (&SEQUENCE, include_str!("contracts/sequence_methods.json")),
        _ => (&ITERATION, include_str!("contracts/iteration_methods.json")),
    };
    let bodies = cache.get_or_init(|| serde_json::from_str(json).expect("pinned mruby method bodies"));
    let rows = bodies.get(key).ok_or("missing pinned iteration method")?;
    let scope = key.split_once('#').ok_or("missing iteration method owner")?.0;
    let identity = crate::generated_code::Synthetic::Library(key.into());
    let base = m.generated_code.borrow_mut().synthetic(m, identity, rows.len())?;
    for (offset, source) in rows.iter().enumerate() {
        let mut row = source.clone();
        let id = base + offset as u64;
        row["id"] = id.into();
        for child in row["children"].as_array_mut().ok_or("missing iteration child list")? {
            let index = child.as_u64().filter(|i| *i < rows.len() as u64).ok_or("invalid iteration child record")?;
            *child = (base + index).into();
        }
        let record = serde_json::from_value(row.clone()).map_err(|e| e.to_string())?;
        m.world.records.insert(id, std::rc::Rc::new(row));
        m.records.insert(id, std::rc::Rc::new(record));
        m.world.request_lexical.insert(id, vec![scope.to_owned()]);
    }
    m.iteration_records.insert(key.to_owned(), base);
    Ok(base)
}
