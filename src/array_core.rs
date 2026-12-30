//! Connect the captured Array and Enumerable bodies to known Array storage.
use crate::{
    arrays::returning,
    builtins::Failure,
    collection_equality::known_kind,
    dynamic::verify,
    machine::{Call, Machine, ReturnTo, Step},
    value::Value,
};
use num_traits::ToPrimitive;

pub(crate) fn class_send(
    m: &mut Machine, target: &str, owner: &str, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if !matches!(name, "[]" | "include?") || !m.world.ancestors(target)?.iter().any(|name| name == "Array") {
        return Ok(None);
    }
    if name == "include?" {
        let [Value::Class(module)] = args else { return Ok(None) };
        if m.world.classes[module.as_ref()]["module"] != true { return Ok(None); }
        verify(m, owner, name, implicit)?;
        let included = m.world.ancestors(target)?.iter().any(|name| name == module.as_ref());
        return returning(m, Value::Bool(included), destination);
    }
    verify(m, owner, name, implicit)?;
    crate::saved_instance::plain_layout(&m.world, target, "Array")?;
    let (array, state) = m.state.allocate(target, "Array", Default::default(), args.to_vec());
    m.state = state;
    returning(m, array, destination)
}

pub(crate) fn initialize(
    m: &mut Machine, array: &Value, owner: &str, args: &[Value], block: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    if let [source] | [source, Value::Nil] = args {
        if *block == Value::Nil && known_kind(m, source)? == Some("Array") {
            verify(m, owner, "initialize", true)?;
            let items = m.state.object(source)?.data.clone();
            crate::array_edits::mutable(m, array)?;
            m.state = m.state.replace_data(array, items)?;
            return returning(m, array.clone(), destination);
        }
    }
    let count = match args {
        [] => 0,
        [Value::Integer(size)] | [Value::Integer(size), _] if size.sign() == num_bigint::Sign::Minus => 0,
        [Value::Integer(size)] | [Value::Integer(size), _] => size.to_usize().filter(|n| *n <= 4096)
            .ok_or("Array initialization exceeds static budget")?,
        [_, _, _, ..] => {
            verify(m, owner, "initialize", true)?;
            return Err(error("ArgumentError", "wrong number of arguments"));
        }
        _ => return Ok(None),
    };
    verify(m, owner, "initialize", true)?;
    if count == 0 { return returning(m, array.clone(), destination); }
    if *block == Value::Nil {
        crate::array_edits::mutable(m, array)?;
        let mut items = m.state.object(array)?.data.clone();
        items.resize(items.len().max(count), Value::Nil);
        items[..count].fill(args.get(1).cloned().unwrap_or(Value::Nil));
        m.state = m.state.replace_data(array, items)?;
    } else {
        let Value::Block { rid, frame, .. } = block else { return Ok(None); };
        if count > 256 { return Ok(None); }
        // A forwarded block breaks out of the call that originally received it.
        let owns_break = m.stack.last().is_some_and(|caller| {
            caller.frame == Value::Local(*frame) && caller.pc.checked_sub(1)
                .and_then(|pc| caller.record.instructions.get(pc))
                .is_some_and(|ins| ins.op == crate::opcode::Opcode::Block
                    && ins.args.get(1).and_then(|n| caller.record.children.get(*n as usize)) == Some(rid))
        });
        let iteration = Initialization { array: array.clone(), block: block.clone(), index: 0, count, owns_break };
        return Ok(Some(Step::ArrayInitialize(Box::new(iteration), destination)));
    }
    returning(m, array.clone(), destination)
}

/// Suspend the native initializer while Ruby executes a yield. The block may
/// mutate the receiver or transfer control before the element is stored.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Initialization {
    pub(crate) array: Value,
    pub(crate) block: Value,
    index: usize,
    count: usize,
    owns_break: bool,
}

impl Initialization {
    pub(crate) fn accepts_break(&self, target: &Value) -> bool {
        self.owns_break && self.block == *target
    }

    pub(crate) fn enter(self: Box<Self>, m: &mut Machine, destination: usize) -> Result<(), Failure> {
        let Value::Block { rid, receiver, incoming, .. } = &self.block else {
            return Err("Array initialization needs a lexical block".into());
        };
        let call = Call {
            rid: *rid, receiver: receiver.as_ref().clone(), args: vec![Value::int(self.index as i64)],
            closure: self.block.clone(), block: incoming.as_ref().clone(), entry: None, keywords: vec![],
            destination,
        };
        m.enter_with(call, ReturnTo::ArrayInitialize(self))
    }

    pub(crate) fn resume(mut self: Box<Self>, m: &mut Machine, value: Value, destination: usize)
        -> Result<Option<Value>, Failure>
    {
        crate::array_edits::mutable(m, &self.array)?;
        if known_kind(m, &self.array)? != Some("Array") {
            return Err("Array initializer needs indexed storage after the block returns".into());
        }
        let mut items = m.state.object(&self.array)?.data.clone();
        if items.len() <= self.index { items.resize(self.index + 1, Value::Nil); }
        items[self.index] = value;
        m.state = m.state.replace_data(&self.array, items)?;
        self.index += 1;
        if self.index == self.count { return Ok(Some(self.array)); }
        self.enter(m, destination)?;
        Ok(None)
    }
}

/// The regular send to a local Array with an immediate index or no
/// arguments must return directly. Keep its ordinary dispatch and value path.
pub(crate) fn local_read_ready(
    m: &mut Machine, receiver: &Value, name: &str, index: Option<&Value>, implicit: bool,
) -> bool {
    let Value::Local(id) = receiver else { return false };
    if m.contracts.is_none() || m.native_frame.is_some() || m.projection_capture.is_some()
        || !m.world.dispatch_unchanged() || m.iterator_append_target == Some(*id)
        || m.state.escaped_arrays.contains(id) || m.state.runtime_arrays.contains_key(id)
        || !m.state.object(receiver).is_ok_and(|object| object.kind == "Array" && object.class == "Array")
    {
        return false;
    }
    match (name, index) {
        ("length" | "size" | "empty?", None) => {},
        ("[]" | "at", Some(Value::Integer(position))) if position.to_i64().is_some() => {},
        _ => return false,
    }
    m.world.owner(receiver, &m.state).is_ok_and(|owner| owner == "Array")
        && matches!(m.world.lookup("Array", name, implicit, true, false, None), Ok(None))
        && verify(m, "Array", name, implicit).is_ok()
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    block: &Value, implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if known_kind(m, receiver)? != Some("Array") {
        return Ok(None);
    }
    // The canonical Enumerable#first immediately returns the first yield
    // of Array#each. Its block packs one element and applies Array#__svalue.
    // Use the exact stored element when every send on that path is canonical.
    if owner == "Array" && args.is_empty() && *block == Value::Nil
        && m.contracts.is_some() && m.world.dispatch_unchanged()
    {
        if name == "__svalue" && m.world.snapshot["core_methods"]["Array#__svalue"].is_u64()
            && [(owner, name, implicit), ("Array", "length", true), ("Integer", "==", false),
                ("Array", "[]", true)].into_iter().all(|(owner, selector, implicit)| verify(m, owner, selector, implicit).is_ok()) {
            let value = match m.state.object(receiver)?.data.as_slice() {
                [only] => only.clone(),
                _ => receiver.clone(),
            };
            return returning(m, value, destination);
        }
        if name == "first" && m.world.snapshot["core_methods"]["Enumerable#first"].is_u64()
            && m.world.snapshot["core_methods"]["Array#first"].is_null()
            && [(owner, name, implicit), ("Array", "each", true), ("Array", "length", false),
                ("Integer", "===", false), ("Array", "block_given?", true),
                ("Array", "length", true), ("Array", "[]", true), ("Array", "[]", false),
                ("Integer", "<", false), ("Integer", "==", false), ("Array", "__svalue", false)]
                .into_iter().all(|(owner, selector, implicit)| verify(m, owner, selector, implicit).is_ok()) {
            let value = m.state.object(receiver)?.data.first().cloned().unwrap_or(Value::Nil);
            return returning(m, value, destination);
        }
    }
    if matches!(name, "__combination_init" | "__combination_next")
        && m.stack.last().is_some_and(|frame| m.iteration_records.get("Array#__repeated_combination") == Some(&frame.record.id))
    {
        verify(m, owner, name, implicit)?;
        let result = repeated_indices(m, receiver, name, args)?;
        return returning(m, result, destination);
    }
    if name == "values_at" {
        verify(m, owner, name, implicit)?;
        let data = m.state.object(receiver)?.data.clone();
        let mut result = Vec::new();
        for selector in args {
            if matches!(selector, Value::Integer(_)) {
                let offset = selector.small()?;
                let index = i128::from(offset) + if offset < 0 { data.len() as i128 } else { 0 };
                result.push(element(&data, index));
            } else if let Some(indices) = crate::ranges::selection(m, selector, data.len())? {
                if indices.len().saturating_add(result.len()) > 8192 {
                    return Err("Array values_at exceeds static budget".into());
                }
                result.extend(indices.map(|offset| element(&data, offset)));
            } else {
                let Some(bytes) = crate::collection_text::known_scalar_display(m, selector)? else {
                    return Err("Array values_at needs a known selector".into());
                };
                return Err(error("TypeError", &format!("invalid values selector: {bytes}")));
            }
        }
        let (array, state) = m.state.allocate("Array", "Array", Default::default(), result);
        m.state = state;
        return returning(m, array, destination);
    }
    if let ("insert", [index @ Value::Integer(_), values @ ..]) = (name, args) {
        verify(m, owner, name, implicit)?;
        verify(m, "Integer", "__to_int", false)?;
        crate::array_edits::mutable(m, receiver)?;
        if !values.is_empty() {
            let mut data = m.state.object(receiver)?.data.clone();
            let index = i128::from(index.small()?);
            let position = if index < 0 { index + data.len() as i128 + 1 } else { index };
            if position < 0 { return Err(error("IndexError", "index too small for array")); }
            if position.max(data.len() as i128) + values.len() as i128 > 4096 {
                return Err(Failure::Budget("Array insert exceeds static budget".into()));
            }
            let position = position as usize;
            if position > data.len() { data.resize(position, Value::Nil); }
            data.splice(position..position, values.iter().cloned());
            m.state = m.state.replace_data(receiver, data)?;
        }
        return returning(m, receiver.clone(), destination);
    }
    if let Some(step) = crate::array_sets::send(m, receiver, owner, name, args, implicit, destination)? {
        return Ok(Some(step));
    }
    match (name, args) {
        ("[]" | "slice", [] | [_, _, _, ..]) | ("[]=", [] | [_] | [_, _, _, _, ..])
        | ("first" | "last", [_, _, ..]) => {
            verify(m, owner, name, implicit)?;
            return Err(error("ArgumentError", "wrong number of arguments"));
        }
        ("initialize", _) if implicit => {
            if let Some(step) = initialize(m, receiver, owner, args, block, destination)? {
                return Ok(Some(step));
            }
        }
        ("replace", [source]) if known_kind(m, source)? == Some("Array") => {
            verify(m, owner, name, implicit)?;
            crate::array_edits::mutable(m, receiver)?;
            let items = m.state.object(source)?.data.clone();
            m.state = m.state.replace_data(receiver, items)?;
            return returning(m, receiver.clone(), destination);
        }
        ("delete", [query]) if *block == Value::Nil => {
            verify(m, owner, name, implicit)?;
            let mut entries = m.state.object(receiver)?.data.clone();
            let mut kept = 0;
            let mut result = Value::Nil;
            for position in 0..entries.len() {
                let item = entries[position].clone();
                let equal = crate::collection_equality::known(m, &item, query, "==")?;
                if m.state.object(receiver)?.data != entries {
                    return Err("Array comparison changed the active array".into());
                }
                match m.resolve(&equal).truth_known() {
                    Some(true) => result = item,
                    Some(false) => {
                        if kept != position {
                            crate::array_edits::mutable(m, receiver)?;
                            entries[kept] = item.clone();
                            m.state = m.state.update(receiver, |array| array.data[kept] = item)?;
                        }
                        kept += 1;
                    }
                    None => return Err("Array deletion needs a source-known comparison".into()),
                }
            }
            if kept != entries.len() {
                crate::array_edits::mutable(m, receiver)?;
                m.state = m.state.update(receiver, |array| array.data.truncate(kept))?;
            }
            return returning(m, result, destination);
        }
        _ => {}
    }
    if *block == Value::Nil {
        if let Some(step) = crate::array_slices::local(m, receiver, owner, name, args, implicit, destination)? {
            return Ok(Some(step));
        }
    }

    // Early native paths already cover residual arrays and backed aliases.
    // Run the original bodies for the local layout and normal block analysis.
    if owner != "Array" || !(crate::iteration::enumerable(name) || matches!((name, args),
        ("*" | "initialize_copy" | "<=>" | "grep" | "delete" | "member?", [_]) |
        ("each_index" | "index" | "rindex" | "all?" | "any?" | "each_with_index"
            | "entries" | "find_all" | "max" | "min" | "partition" | "sort" | "sort!"
            | "delete_if" | "keep_if" | "reject!" | "select!" | "filter!" | "count"
            | "uniq" | "uniq!" | "minmax" | "reverse_each" | "flatten", []) |
        ("fetch" | "fetch_values" | "fill" | "dig" | "__repeated_combination", _)
        | ("assoc" | "rassoc", [_]) | ("find" | "detect", [] | [_]) | ("reduce" | "inject", [] | [_] | [_, _]) |
        ("__svalue" | "deconstruct" | "transpose", []) | ("insert" | "rfind"
            | "combination" | "repeated_combination" | "permutation" | "repeated_permutation" | "product"
            | "bsearch" | "bsearch_index", _)))
    {
        return Ok(None);
    }
    let entry = m.world.ancestors(owner)?.into_iter().find_map(|class| {
        let entry = format!("{class}#{name}");
        m.world.snapshot["core_methods"][&entry].as_u64().map(|rid| (entry, rid))
    });
    let entry = entry.or_else(|| (name == "__repeated_combination" && m.stack.last().is_some_and(|frame|
        ["Array#repeated_combination", "Array#repeated_permutation"].iter().any(|key|
            m.iteration_records.get(*key) == Some(&frame.record.id))))
        .then(|| ("Array#__repeated_combination".to_owned(), 0)));
    let Some((entry, rid)) = entry else { return Ok(None) };
    verify(m, owner, name, implicit)?;
    let rid = crate::iteration::selected_body(m, owner, &entry, rid)?;
    Ok(Some(Step::Call(Call {
        rid, receiver: receiver.clone(), args: args.to_vec(), closure: Value::Nil,
        block: block.clone(), entry: Some(entry), keywords: vec![], destination,
    })))
}

// The legacy repeated iterator advances an odometer, keeping the leftmost
// indices fixed for the longest. mruby 4.0 also checks length on each advance.
fn repeated_indices(m: &mut Machine, array: &Value, name: &str, args: &[Value]) -> Result<Value, Failure> {
    let len = m.state.object(array)?.data.len();
    if name == "__combination_init" {
        let [count, Value::Bool(permutation)] = args else { return Err("invalid repetition initializer".into()); };
        let count = usize::try_from(count.small()?).ok().filter(|n| *n <= 256)
            .ok_or("Array repetition width exceeds static budget")?;
        let (cursor, state) = m.state.allocate("Object", "RepeatedIndices", Default::default(), vec![Value::int(0); count]);
        m.state = state.update(&cursor, |state| {
            state.site.insert("length".into(), Value::int(len as i64));
            state.site.insert("permutation".into(), Value::Bool(*permutation));
        })?;
        return Ok(cursor);
    }
    let [cursor] = args else { return Err("missing repetition cursor".into()); };
    let state = m.state.object(cursor)?;
    if state.kind != "RepeatedIndices" { return Err("invalid repetition cursor".into()); }
    if state.data.is_empty() { return Ok(Value::Nil); }
    if state.site["length"].small()? != len as i64 {
        return Err(error("RuntimeError", "array modified during iteration"));
    }
    if len == 0 { return Ok(Value::Nil); }
    let current = state.data.clone();
    let permutation = state.site["permutation"] == Value::Bool(true);
    let mut next = current.clone();
    if let Some(slot) = current.iter().rposition(|index| index.small().is_ok_and(|index| index < len as i64 - 1)) {
        let advanced = current[slot].small()? + 1;
        next[slot] = Value::int(advanced);
        next[slot + 1..].fill(Value::int(if permutation { 0 } else { advanced }));
    } else {
        next.clear();
    }
    m.state = m.state.replace_data(cursor, next)?;
    let (result, state) = m.state.allocate("Array", "Array", Default::default(), current);
    m.state = state;
    Ok(result)
}

fn element(data: &[Value], index: i128) -> Value {
    usize::try_from(index).ok().and_then(|i| data.get(i)).cloned().unwrap_or(Value::Nil)
}

pub(crate) fn error(class: &str, message: &str) -> Failure {
    Failure::Ruby(Value::error_with_message(class, Value::text(message)))
}

pub(crate) fn splat(m: &mut Machine, value: &Value, accepts_mutable_saved: bool) -> Result<Vec<Value>, Failure> {
    let value = &m.resolve(value);
    if let Some(items) = crate::runtime_hashes::snapshot::splat(m, value) { return Ok(items); }
    let represented_array = match value {
        Value::Local(id) if m.state.runtime_arrays.contains_key(id) =>
            return Err("splat needs known array elements".into()),
        Value::Local(_) => m.state.object(value)?.kind == "Array",
        Value::Saved(id) => m.world.objects.get(id).is_some_and(|object| object["kind"] == "Array"),
        _ => false,
    };
    if represented_array {
        let array = crate::saved::activation_collection(&m.state, &m.world, value, "Array", accepts_mutable_saved)?;
        return Ok(array.data.clone());
    }
    if matches!(value, Value::Dynamic { types, .. } if types.0 == 0) {
        return Err("splat needs a known nil or scalar conversion".into());
    }
    if let Some(items) = crate::ranges::splat(m, value)? { return Ok(items); }
    if crate::expr::types(value) == Some(crate::expr::Types::NIL) {
        verify(m, "NilClass", "to_a", false)?;
        return Ok(vec![]);
    }
    let owner = m.world.owner(value, &m.state)?;
    if let Some(call) = crate::hash_keys::comparison_call(m, value, "to_a", vec![])? {
        let result = m.known_callback(call)?;
        if result == Value::Nil { return Ok(vec![value.clone()]); }
        if super::collection_equality::known_kind(m, &result)? == Some("Array") {
            return Ok(m.state.object(&result)?.data.clone());
        }
        if crate::expr::types(&result).is_some_and(|types| types.contains(crate::expr::Types::ARRAY.union(crate::expr::Types::NIL)))
            || matches!(result, Value::Pointer { .. } | Value::Record(..))
        {
            return Err("splat conversion needs a represented Array or nil".into());
        }
        return Err(crate::conversions::type_error(m, &result, "Array")?);
    }
    if crate::reflection::presence(&m.world, &owner, "to_a")?.0
        || matches!(value, Value::Pointer { .. } | Value::Record(..))
        || crate::expr::types(value).is_some_and(|types| types.contains(crate::expr::Types::ARRAY))
    {
        return Err("splat needs a represented Array conversion".into());
    }
    Ok(vec![value.clone()])
}
