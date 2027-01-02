//! Typed runtime collections. Total callbacks can form expressions and
//! pipelines. Ordered loops preserve observable writes and exceptional exits.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, Iteration, PairShape, PureOp, Types},
    ids::{ExprId, NodeId},
    machine::{Call, Completion, Machine, Step},
    opcode::Opcode,
    plan::{Node, Plan},
    state::State,
    value::Value,
};
use num_traits::ToPrimitive;
use std::collections::BTreeSet;

pub(crate) mod objects;
pub(crate) mod scan;
mod results;
pub(crate) use results::retain_result;
type R<T> = Result<T, Failure>;

fn operation(m: &Machine, op: PureOp, args: Vec<Value>, types: Types) -> Value {
    m.expressions.borrow_mut().apply(op, args, types)
}

pub(crate) fn returning(m: &mut Machine, result: Value, destination: usize) -> R<Option<Step>> {
    if matches!(result, Value::Dynamic { types: Types::BOOL, .. }) && !m.state.assumptions.is_empty() {
        let known = crate::branch_facts::field_implication(m, &m.expressions.borrow(), &result);
        if let Some(truth) = known {
            return returning_with_action(m, Value::Bool(truth), destination, None);
        }
    }
    if let Some((saved, action)) = crate::predicate_values::capture(m, &result)? {
        if let (Value::Dynamic { id, .. }, Value::Dynamic { id: saved, .. }, Some(frame)) =
            (&result, &saved, m.stack.last_mut())
        {
            if let Some((split, pc)) = frame.fresh_split {
                if split == *id {
                    frame.fresh_split = Some((*saved, pc));
                }
            }
        }
        return returning_with_action(m, saved, destination, Some(action));
    }
    returning_with_action(m, result, destination, None)
}

pub(crate) fn returning_with_action(
    m: &mut Machine, result: Value, destination: usize, action: Option<crate::runtime_hashes::Action>,
) -> R<Option<Step>> {
    m.reload()?;
    let frame = m.stack.last_mut().ok_or("missing Array continuation")?;
    frame.registers[destination] = result;
    frame.pc += 1;
    Ok(Some(action.map_or(Step::Continue, Step::IteratorHash)))
}

pub(crate) const VALID_FIELDS: &str = "valid-split-elements";

fn valid_fields(arena: &expr::Expressions, array: &Value) -> Value {
    let mut value = array;
    while let Value::Dynamic { id, .. } = value {
        let Expr::Snapshot { value: source, .. } = &arena.nodes[id.0 as usize] else { break };
        value = source;
    }
    Value::Record(VALID_FIELDS.into(), std::rc::Rc::new(vec![value.clone()]))
}

pub(crate) fn mark_fresh_split(m: &mut Machine, result: &Value, destination: usize) {
    let (Value::Dynamic { id, .. }, Some(caller)) = (result, m.stack.last_mut()) else {
        return;
    };
    let arena = m.expressions.borrow();
    let Some(source) = arena.split_result(result) else { return };
    // A successful split checks its input and cuts on character
    // boundaries. Track this on the path, so a later shared write or
    // retag through an element alias can invalidate the proof.
    if arena.mutates_strings() && matches!(source, Expr::Split { .. }) {
        m.state.assumptions.insert(valid_fields(&arena, result), Value::Bool(true));
    }
    let first_pc = caller.pc + 1;
    if caller.record.instructions.get(first_pc).is_some_and(|send| {
        let selector = match (&send.op, send.args.as_ref()) {
            (Opcode::SendZero, [reg, selector]) | (Opcode::Send, [reg, selector, 0])
                if *reg == destination as i64 => *selector,
            _ => return false,
        };
        caller.record.symbols.get(selector as usize).is_some_and(|name| name == "first")
    }) {
        // The only reference is overwritten by this immediate read.
        caller.fresh_split = Some((*id, first_pc));
        return;
    }
    // Only a block load separates a small split from a mutating map!.
    if !matches!(source, Expr::Split { limit: 1..=2, .. }) {
        return;
    }
    let map_pc = caller.pc + 2;
    let Some([load, send]) = caller.record.instructions.get(caller.pc + 1..=map_pc) else {
        return;
    };
    if matches!(load.op, Opcode::Block | Opcode::GetUpvar)
        && load.args.first() == Some(&(destination as i64 + 1))
        && send.op == Opcode::SendBlock
        && matches!(send.args.as_ref(), [reg, sym, 0] if *reg == destination as i64
            && caller.record.symbols.get(*sym as usize).is_some_and(|name| name == "map!"))
    {
        caller.fresh_split = Some((*id, map_pc));
    }
}

fn map_fresh_split(
    m: &mut Machine,
    receiver: &Value,
    block: &Value,
    implicit: bool,
    destination: usize,
) -> R<Option<Step>> {
    let Value::Dynamic { id, .. } = receiver else {
        return Ok(None);
    };
    let caller = m.stack.last().ok_or("split map continuation")?;
    if caller.fresh_split != Some((*id, caller.pc)) {
        return Ok(None);
    }
    let (limit, capture) = {
        let arena = m.expressions.borrow();
        match &arena.nodes[id.0 as usize] {
            Expr::Split { limit, .. } =>
                (*limit, arena.scopes.contains_key(id) && !m.pure_array_callback),
            Expr::Snapshot { value: Value::Dynamic { id, .. }, .. } => {
                let Expr::Split { limit, .. } = arena.nodes[id.0 as usize] else {
                    return Ok(None);
                };
                (limit, false)
            }
            _ => return Ok(None),
        }
    };
    verify(m, "Array", "map!", implicit)?;
    if capture {
        // The interval since the split only loaded the block. Save the
        // array before refining its length and projecting each element.
        let (value, action) = crate::predicate_values::snapshot(m, receiver.clone())?;
        let Value::Dynamic { id, .. } = &value else { unreachable!() };
        let caller = m.stack.last_mut().ok_or("split map continuation")?;
        caller.fresh_split = Some((*id, caller.pc));
        caller.registers[destination] = value;
        m.flush()?;
        return Ok(Some(Step::IteratorHash(action)));
    }
    let length = operation(m, PureOp::ByteSize, vec![receiver.clone()], Types::INT);
    let mut items = Vec::new();
    for index in 0..i64::from(limit) {
        let index = Value::int(index);
        let test = operation(
            m,
            PureOp::Greater,
            vec![length.clone(), index.clone()],
            Types::BOOL,
        );
        match crate::branch_facts::known(m, &test) {
            Some(false) => break,
            Some(true) => items.push(operation(
                m,
                PureOp::ArrayAt,
                vec![receiver.clone(), index],
                Types::BYTES,
            )),
            None => {
                return Ok(Some(Step::Refine {
                    value: test,
                    nil_test: false,
                }))
            }
        }
    }
    let key = "Array#map!";
    let rid = m.world.snapshot["core_methods"][key]
        .as_u64()
        .ok_or("missing canonical Array map! body")?;
    let (array, state) = m
        .state
        .allocate("Array", "Array", Default::default(), items);
    m.state = state;
    let caller = m.stack.last_mut().unwrap();
    caller.fresh_split = None;
    // The caller must see the same array, including on exceptional return.
    caller.registers[destination] = array.clone();
    m.flush()?;
    Ok(Some(Step::Call(Call {
        rid,
        receiver: array,
        args: Vec::new(),
        closure: Value::Nil,
        block: block.clone(),
        entry: Some(key.into()),
        keywords: Vec::new(),
        destination,
    })))
}

/// Lower a source-known String separator and return its encoding guard.
pub(crate) fn split_literal(
    m: &mut Machine,
    receiver: &Value,
    args: &[Value],
    implicit: bool,
) -> R<(Value, Option<Value>)> {
    if args.len() > 2 {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    let (separator, limit, valid) = {
        let arena = m.expressions.borrow();
        let (separator, encoding) = match args.first() {
            None | Some(Value::Nil) => (vec![b' '], Encoding::Ascii),
            Some(value) => {
                arena
                    .literal_content(value)
                    .ok_or("split separator needs a source-known String")?
            }
        };
        let limit = match args.get(1) {
            None => Some(0),
            Some(Value::Integer(n)) => n.to_i32(),
            Some(_) => None,
        };
        if !separator.is_ascii()
            && (encoding != Encoding::Utf8 || arena.encoding(receiver) != Some(Encoding::Utf8)
                || std::str::from_utf8(&separator).is_err())
        {
            return Err(
                "non-ASCII split separator requires encoding compatibility analysis".into(),
            );
        }
        if limit.is_none() && (separator.is_empty() || separator == b" "
            || !args.get(1).and_then(|limit| arena.integer_interval(limit, 64))
                .is_some_and(|(low, high)| low >= i128::from(i64::MIN) && high <= i128::from(i64::MAX)))
        {
            return Err("split needs a represented Integer and a nonempty literal separator".into());
        }
        (
            Value::Bytes(separator.into()),
            limit,
            arena.known_valid(receiver),
        )
    };
    verify(m, "String", "split", implicit)?;
    for (owner, methods) in [
        (
            "String",
            &[
                "__core_ruby_string_split",
                "__core_ruby_string_space",
                "empty?",
                "dup",
                "__to_str",
                "index",
                "valid_encoding?",
                "length",
                "__core_string_char_slice",
                "__core_string_codepoint",
            ][..],
        ),
        ("Array", &["length", "<<", "pop", "empty?", "[]"]),
        ("Integer", &["__to_int", "==", ">", "-", "+", "<="]),
    ] {
        for method in methods {
            verify(m, owner, method, method.starts_with("__"))?;
        }
    }
    let check = (!valid).then(|| {
        operation(
            m,
            PureOp::ValidEncoding,
            vec![receiver.clone()],
            Types::BOOL,
        )
    });
    let Some(limit) = limit else {
        let array = operation(m, PureOp::StringSplitLimit,
            vec![receiver.clone(), separator, args[1].clone()], Types::ARRAY);
        return Ok((array, check));
    };
    let literal = m.expressions.borrow().literal_content(receiver);
    if matches!(&separator, Value::Bytes(delimiter) if delimiter.is_empty()) && limit == 0 && valid {
        if let Some((bytes, encoding)) = &literal {
            if bytes.len() <= 256 {
                return Ok((crate::string_units::literal_characters(m, bytes, *encoding), None));
            }
        }
    }
    if let (Value::Bytes(delimiter), Some((bytes, encoding))) = (&separator, literal) {
        if let [delimiter] = delimiter.as_slice() {
            if *delimiter != b' ' && !bytes.is_empty() && bytes.is_ascii() && bytes.len() <= 16384 {
                if limit == 1 {
                    verify(m, "String", "initialize_dup", true)?;
                    verify(m, "String", "initialize_copy", true)?;
                }
                let mut pieces: Vec<&[u8]> = if limit > 0 {
                    bytes
                        .splitn(limit as usize, |byte| byte == delimiter)
                        .collect()
                } else {
                    bytes.split(|byte| byte == delimiter).collect()
                };
                if limit == 0 {
                    while pieces.last().is_some_and(|part| part.is_empty()) {
                        pieces.pop();
                    }
                }
                let mut arena = m.expressions.borrow_mut();
                let items = pieces
                    .into_iter()
                    .map(|piece| {
                        let copy = arena.fresh_copy(Value::Bytes(piece.to_vec().into()));
                        arena.encoded(copy, encoding, Types::BYTES)
                    })
                    .collect();
                drop(arena);
                let (result, state) = m
                    .state
                    .allocate("Array", "Array", Default::default(), items);
                m.state = state;
                return Ok((result, None));
            }
        }
    }
    let result = m.expressions.borrow_mut().fresh(
        Expr::Split {
            value: receiver.clone(),
            separator,
            limit,
            delimiter: 0,
        },
        Types::ARRAY,
    );
    Ok((result, check))
}

pub fn send(
    m: &mut Machine,
    receiver: &Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> R<Option<Step>> {
    if matches!((name, args, block), ("equal?", [other], Value::Nil) if receiver == other)
        && (expr::types(receiver) == Some(Types::ARRAY)
            || matches!(receiver, Value::Local(id) if m.state.runtime_arrays.contains_key(id)))
    {
        verify(m, "Array", name, implicit)?;
        return returning(m, Value::Bool(true), destination);
    }
    // Total nested predicates can consume a field without materializing
    // its header in a separate action. Use the live row schema to bind
    // their elements, including the case where the field is empty.
    if m.pure_array_callback && matches!(name, "all?" | "any?") && args.is_empty()
        && matches!(receiver, Value::Dynamic { id, types: Types::ARRAY }
            if matches!(m.expressions.borrow().nodes[id.0 as usize], Expr::LoadField { .. }))
        && m.expressions.borrow().heap_regions(receiver).is_some()
    {
        return scan_shared(m, receiver.clone(), name, args, block, implicit, destination);
    }
    if let Some(step) =
        crate::runtime_hashes::array_send(m, receiver, name, args, block, implicit, destination)?
    {
        return Ok(Some(step));
    }
    if let Some(step) =
        crate::runtime_hashes::send(m, receiver, name, args, block, implicit, destination)?
    {
        return Ok(Some(step));
    }
    if let Value::Local(id) = receiver {
        if let Some(array) = m.state.runtime_arrays.get(id).cloned() {
            return overlay_send(
                m,
                receiver,
                *id,
                array,
                name,
                args,
                block,
                implicit,
                destination,
            );
        }
    }
    if *block == Value::Nil {
        if let Some(step) = finite_methods(m, receiver, name, args, implicit, destination)? {
            return Ok(Some(step));
        }
    }
    if let ("+", [right], Value::Nil) = (name, args, block) {
        if let Some(value) = concat(m, receiver, right, implicit)? {
            return returning(m, value, destination);
        }
    }
    if let ("join", [] | [_], Value::Nil) = (name, args, block) {
        if let Value::Local(_) = receiver {
            let object = m.state.object(receiver)?;
            if object.kind == "Array" && !m.state.runtime_arrays.contains_key(&receiver.local()?) {
                let class = object.class.clone();
                let values = object.data.clone();
                let default = Value::text("");
                let separator = args.first().unwrap_or(&default);
                if expr::types(separator) == Some(Types::BYTES) {
                    // join copies the contents of plain String elements.
                    // A read-only view must not install the temporary as
                    // the saved object's identity in the caller.
                    let mut view = None;
                    let values = values.iter().map(|value| {
                        if m.native_frame.is_some() && matches!(value, Value::Saved(id) if
                            m.world.objects[id]["kind"] == "String" && m.world.objects[id]["frozen"] != true
                            && m.world.objects[id]["singleton_class"].is_null()
                            && m.world.objects[id].get("class").is_none_or(|c| c == "String"))
                        {
                            view.get_or_insert_with(|| m.clone()).materialize_readonly_string(value)
                        } else {
                            m.materialize(value)
                        }
                    }).collect::<Result<Vec<_>, _>>()?;
                    if values
                        .iter()
                        .all(|value| expr::types(value) == Some(Types::BYTES))
                    {
                        verify(m, &class, "join", implicit)?;
                        verify(m, "String", "+", false)?;
                        return crate::string_join::checked(m, values, separator, destination);
                    }
                }
            }
        }
    }

    if let ("[]", [index], Value::Nil) = (name, args, block) {
        if let Some(step) =
            crate::finite_array_index::lookup(m, receiver, index, implicit, destination)?
        {
            return Ok(Some(step));
        }
    }
    if let Some(value) = crate::regexp::finite_match(m, receiver, name, args, block, implicit)? {
        return returning(m, value, destination);
    }
    if let Some(step) =
        crate::regexp::substitute_first(m, receiver, name, args, block, implicit, destination)?
    {
        return Ok(Some(step));
    }
    if let Some(step) =
        crate::regexp::table_substitute(m, receiver, name, args, block, implicit, destination)?
    {
        return Ok(Some(step));
    }
    if let Some(step) = crate::regexp::replace_text(m, receiver, name, args, block, implicit, destination)? {
        return Ok(Some(step));
    }
    if let Some(value) = crate::regexp::substitute(m, receiver, name, args, block, implicit)? {
        return returning(m, value, destination);
    }
    if let Some(step) = crate::string_substitution::send(
        m, receiver, name, args, block, implicit, destination,
    )? {
        return Ok(Some(step));
    }
    if let Some(step) =
        crate::hex_substitution::send(m, receiver, name, args, block, implicit, destination)?
    {
        return Ok(Some(step));
    }
    if let Some(step) =
        crate::byte_format::send(m, receiver, name, args, block, implicit, destination)?
    {
        return Ok(Some(step));
    }
    if let Some(step) =
        crate::regexp::named_captures(m, receiver, name, args, block, implicit, destination)?
    {
        return Ok(Some(step));
    }
    if name == "split" && expr::types(receiver) == Some(Types::BYTES) {
        if let Some(step) = crate::regexp_split::send(m, receiver, args, block, implicit, destination)? {
            return Ok(Some(step));
        }
    }
    if name == "split" && expr::types(receiver) == Some(Types::BYTES) && *block == Value::Nil {
        let (result, valid) = split_literal(m, receiver, args, implicit)?;
        mark_fresh_split(m, &result, destination);
        if let Some(test) = valid {
            return Ok(Some(Step::Checked {
                success_alias: None,
                test,
                result,
                failure: Completion::Raise(Value::error("ArgumentError")),
                destination,
            }));
        }
        return returning(m, result, destination);
    }
    if name == "map!" && args.is_empty() && matches!(block, Value::Block { .. }) {
        if let Some(step) = map_fresh_split(m, receiver, block, implicit, destination)? {
            return Ok(Some(step));
        }
    }
    if expr::types(receiver) == Some(Types::HASH) && *block == Value::Nil {
        if let [key] = args {
            if matches!(name, "[]" | "key?" | "has_key?" | "include?") {
                verify(m, "Hash", name, implicit)?;
                let arena = m.expressions.borrow();
                let key = arena
                    .literal_bytes(key)
                    .ok_or("Host record key must be source-known")?;
                let Some(crate::host::Scalar::Record(fields)) = arena.wire_shape(receiver) else {
                    return Err("Host record shape unknown".into());
                };
                let found = fields
                    .iter()
                    .enumerate()
                    .find(|(_, (name, _))| name.as_bytes() == key);
                let field = found.map(|(index, (_, kind))| (index, kind.clone()));
                drop(arena);
                let result = if name != "[]" {
                    Value::Bool(field.is_some())
                } else if let Some((index, kind)) = field {
                    let ty = crate::host::value_type(&kind);
                    m.expressions.borrow_mut().intern(
                        Expr::WireField {
                            value: receiver.clone(),
                            index,
                            kind,
                        },
                        ty,
                    )
                } else {
                    Value::Nil
                };
                return returning(m, result, destination);
            }
        }
    }
    if let Value::Local(_) = receiver {
        let object = m.state.object(receiver)?;
        if object.kind == "Hash" && name == "[]" && *block == Value::Nil {
            if let [key] = args {
                let literal = m.expressions.borrow().literal_content(key);
                if let Some(types) = expr::types(key).filter(|types| {
                    types.subset(Types::OPTIONAL_BYTES)
                        && (literal.is_some() || matches!(key, Value::Dynamic { .. }))
                }) {
                    let pairs = object.pairs.clone();
                    let default = object.default.clone();
                    let class = object.class.clone();
                    verify(m, &class, name, implicit)?;
                    verify(m, "String", "hash", false)?;
                    verify(m, "String", "eql?", false)?;
                    if types.contains(Types::NIL) {
                        verify(m, "NilClass", "hash", false)?;
                        verify(m, "NilClass", "eql?", false)?;
                    }
                    if literal.is_none() && class == "Hash" && default == Value::Nil
                        && !m.state.runtime_hashes.contains_key(&receiver.local()?)
                    {
                        if let Some(value) = crate::saved::finite_string_lookup(m, key, &pairs) {
                            return returning(m, value, destination);
                        }
                    }
                    for (candidate, value) in pairs {
                        let candidate = m.materialize(&candidate)?;
                        match &candidate {
                            Value::Nil if types.contains(Types::NIL) => {}
                            Value::Nil | Value::Integer(_) | Value::Bool(_) | Value::Symbol(_) => {
                                continue
                            }
                            _ if m.expressions.borrow().literal_content(&candidate).is_some() => {}
                            _ => {
                                return Err(
                                    "symbolic Hash lookup requires source-known String keys".into(),
                                )
                            }
                        }
                        if let Some((bytes, mode)) = &literal {
                            let other = m.expressions.borrow().literal_content(&candidate);
                            if other.is_some_and(|(raw, encoding)| {
                                raw == *bytes && (raw.is_ascii() || encoding == *mode)
                            }) {
                                return returning(m, value, destination);
                            }
                            continue;
                        }
                        let test =
                            operation(m, PureOp::Equal, vec![key.clone(), candidate], Types::BOOL);
                        match m.resolve(&test).truth_known() {
                            Some(true) => return returning(m, value, destination),
                            Some(false) => {}
                            None => {
                                return Ok(Some(Step::Refine {
                                    value: test,
                                    nil_test: false,
                                }))
                            }
                        }
                    }
                    if crate::hash_defaults::callback(&default).is_some() {
                        return m.call(receiver.clone(), "default", vec![key.clone()], Value::Nil,
                                      false, vec![], destination).map(Some);
                    }
                    return returning(m, default, destination);
                }
            }
        }
        if args.is_empty()
            && *block != Value::Nil
            && ((name == "each" && object.kind == "Array" && object.data.is_empty())
                || (matches!(name, "each" | "each_pair" | "each_key" | "each_value")
                    && object.kind == "Hash"
                    && object.pairs.is_empty()))
        {
            let class = object.class.clone();
            verify(m, &class, name, implicit)?;
            return returning(m, receiver.clone(), destination);
        }
    }
    if expr::types(receiver) != Some(Types::ARRAY) {
        return Ok(None);
    }
    if matches!(
        name,
        "class" | "is_a?" | "kind_of?" | "instance_of?" | "respond_to?" | "equal?"
    ) {
        return Ok(None);
    }
    verify(m, "Array", name, implicit)?;
    let r = receiver.clone();
    let no_block = *block == Value::Nil;
    if let ("reduce" | "inject", [initial, Value::Symbol(selector)], Value::Nil) = (name, args, block) {
        if selector.as_ref() == "+" {
            if let Some(result) = sum_mapped_integers(m, r.clone(), initial, name)? {
                return returning(m, result, destination);
            }
        }
    }
    if no_block {
        if let Some(step) = crate::array_slices::send(m, receiver, name, args, destination)? {
            return Ok(Some(step));
        }
        if let Some(step) = crate::array_edits::send(m, receiver, name, args, destination)? {
            return Ok(Some(step));
        }
    }
    if let (true, [], "size" | "length" | "empty?") = (no_block, args, name) {
        let (op, types) = if name == "empty?" {
            (PureOp::Empty, Types::BOOL)
        } else {
            (PureOp::ByteSize, Types::INT)
        };
        return returning(m, operation(m, op, vec![r], types), destination);
    }
    let (element, encoding) = m
        .expressions
        .borrow()
        .element(receiver)
        .ok_or("Array element domain is unknown")?;
    if matches!(name, "map!" | "collect!") && args.is_empty() && !no_block {
        return map_runtime(m, r, block, name, (element, encoding), destination);
    }
    if name == "each_with_index" && args.is_empty() && matches!(block, Value::Block { strict: false, .. })
        && m.building_graph() && !m.pure_array_callback && crate::array_edits::private_scalar(m, receiver)
    {
        let valid = m.expressions.borrow().element_valid(receiver);
        return crate::host_each::indexed_local(m, r, block, element, encoding, valid, destination).map(Some);
    }
    if name == "each_index" && args.is_empty() && matches!(block, Value::Block { strict: false, .. })
        && !m.pure_array_callback && crate::array_edits::private_scalar(m, receiver)
    {
        return scan::each_index(m, receiver, receiver, None, block, destination);
    }
    let result = match (name, args, no_block) {
        ("dup", [], true) => {
            verify(m, "Array", "initialize_dup", true)?;
            verify(m, "Array", "initialize_copy", true)?;
            m.expressions
                .borrow_mut()
                .fresh(Expr::ArrayCopy { value: r }, Types::ARRAY)
        }
        ("to_a" | "to_ary", [], true) => r,
        ("nil?" | "!", [], true) => Value::Bool(false),
        ("any?" | "all?", [], true) if element == Types::BYTES => {
            if name == "all?" {
                Value::Bool(true)
            } else {
                let empty = operation(m, PureOp::Empty, vec![r], Types::BOOL);
                operation(m, PureOp::Not, vec![empty], Types::BOOL)
            }
        }
        ("first" | "last", [], true) => {
            let index = Value::int(if name == "first" { 0 } else { -1 });
            let types = m.expressions.borrow().span_element(&r, &index).unwrap_or(element.union(Types::NIL));
            let item = operation(m, PureOp::ArrayAt, vec![r.clone(), index], types);
            if let (Value::Dynamic { id, .. }, Some(frame)) = (&r, m.stack.last_mut()) {
                if name == "first" && element == Types::BYTES && frame.fresh_split == Some((*id, frame.pc)) {
                    frame.fresh_split = None;
                    let copy = m.expressions.borrow_mut().fresh(Expr::Copy { value: item }, Types::OPTIONAL_BYTES);
                    return returning(m, copy, destination);
                }
            }
            item
        }
        ("[]" | "at" | "slice", [index], true) if expr::types(index) == Some(Types::INT) => {
            if matches!(index, Value::Integer(n) if n.to_i64().is_none()) {
                Value::Nil
            } else {
                let arena = m.expressions.borrow();
                let in_bounds = arena.array_position(&r, index).is_some();
                let types = if in_bounds { element } else {
                    arena.span_element(&r, index).unwrap_or(element.union(Types::NIL))
                };
                drop(arena);
                operation(m, PureOp::ArrayAt, vec![r, index.clone()], types)
            }
        }
        ("include?", [needle], true)
            if element == Types::BYTES
                && expr::types(needle).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES)) =>
        {
            verify(m, "String", "==", false)?;
            operation(
                m,
                PureOp::ArrayInclude,
                vec![r, needle.clone()],
                Types::BOOL,
            )
        }
        ("compact" | "compact!", [], true) => {
            if name == "compact!" {
                if !crate::array_edits::private_scalar(m, &r) {
                    return Err("runtime compact! needs a private scalar Array".into());
                }
                crate::array_edits::mutable(m, &r)?;
                let has_nil = if element.contains(Types::NIL) {
                    operation(m, PureOp::ArrayInclude, vec![r.clone(), Value::Nil], Types::BOOL)
                } else {
                    Value::Bool(false)
                };
                match crate::branch_facts::known(m, &has_nil) {
                    Some(false) => return returning(m, Value::Nil, destination),
                    Some(true) => {}
                    None => return Ok(Some(Step::Refine { value: has_nil, nil_test: false })),
                }
            }
            let mut arena = m.expressions.borrow_mut();
            let parameter = arena.fresh(
                Expr::Parameter { encoding, valid: false, pair: None, private_pair: false },
                element,
            );
            let Value::Dynamic { id: parameter, .. } = parameter else { unreachable!("array formal") };
            let filtered = arena.fresh(
                Expr::Iterate { array: r.clone(), parameter, body: Value::Nil, guard: None, mode: Iteration::Compact },
                Types::ARRAY,
            );
            if name == "compact!" {
                m.state = m.state.put_alias(r, filtered.clone())?;
            }
            filtered
        }
        ("join", [separator], true) if element == Types(0) && expr::types(separator) == Some(Types::BYTES) => {
            m.expressions.borrow_mut().encoded(Value::text(""), Encoding::Ascii, Types::BYTES)
        }
        ("join", [separator], true) if element == Types::BYTES && expr::types(separator) == Some(Types::BYTES) => {
            let arena = m.expressions.borrow();
            let ascii = arena
                .literal_content(separator)
                .is_some_and(|(b, _)| b.is_ascii());
            let compatible = encoding.is_some() && (ascii || encoding == arena.encoding(separator));
            drop(arena);
            if !compatible {
                return crate::string_join::checked_dense(m, r, separator, destination);
            }
            operation(
                m,
                PureOp::ArrayJoin,
                vec![r, separator.clone()],
                Types::BYTES,
            )
        }
        ("join", [] | [_], true) if element.subset(Types(15)) => {
            let separator = match args {
                [] | [Value::Nil] => Value::text(""),
                [value] if expr::types(value) == Some(Types::BYTES) => value.clone(),
                _ => return Ok(None),
            };
            for (domain, _, owner) in m.world.runtime_classes.clone().iter() {
                if !element.contains(domain) || domain == Types::BYTES { continue; }
                for conversion in ["to_str", "to_ary"] {
                    if crate::reflection::presence(&m.world, owner, conversion)?.0 {
                        return Err("Array join needs analyzed element conversion".into());
                    }
                }
                verify(m, owner, "to_s", false)?;
            }
            let strings = if element == Types::BYTES || element == Types(0) {
                r
            } else {
                let mut arena = m.expressions.borrow_mut();
                let argument = arena.fresh(
                    Expr::Parameter { encoding, valid: false, pair: None, private_pair: false }, element,
                );
                let Value::Dynamic { id: parameter, .. } = argument else { unreachable!("array formal") };
                let body = arena.apply(PureOp::ToString, vec![argument], Types::BYTES);
                arena.fresh(
                    Expr::Iterate { array: r, parameter, body, guard: None, mode: Iteration::Map }, Types::ARRAY,
                )
            };
            return crate::string_join::checked_dense(m, strings, &separator, destination);
        }
        ("reduce" | "inject", [initial], false) if matches!(block, Value::Block { .. }) => {
            verify(m, "Array", "each", false)?;
            let (result, early_return) = fold(m, r, initial, block, element, encoding, None)?;
            if let Some(home) = early_return {
                let stopped = operation(
                    m,
                    PureOp::Equal,
                    vec![result.clone(), Value::Bool(false)],
                    Types::BOOL,
                );
                let test = operation(m, PureOp::Not, vec![stopped], Types::BOOL);
                let Value::Dynamic { id, types } = result else {
                    return Err("checked reduce result is missing".into());
                };
                return Ok(Some(Step::Checked {
                    success_alias: None,
                    test,
                    result: Value::Dynamic {
                        id,
                        types: Types(types.0 & !Types::BOOL.0),
                    },
                    destination,
                    failure: Completion::Control(Value::Transfer {
                        kind: "nonlocal_return".into(),
                        target: Box::new(home),
                        value: Box::new(Value::Bool(false)),
                    }),
                }));
            }
            result
        }
        ("reduce" | "inject", [initial, operation @ Value::Symbol(_)], true)
            if element.subset(Types::BYTES) && expr::types(initial) == Some(Types::BYTES)
                && matches!(operation, Value::Symbol(name) if name.as_ref() == "+") =>
        {
            crate::array_symbol::verify_reduce(m, name, "String")?;
            if element == Types(0) {
                initial.clone()
            } else {
                let result = string_fold(m, r, initial, encoding, false)?;
                if m.building_graph() && !m.pure_array_callback {
                    return ordered_fold(m, result, destination);
                }
                result
            }
        }
        ("reverse_each", [], false) if m.building_graph()
            && matches!(block, Value::Block { rid, strict: false, .. }
                if m.records.get(rid).is_some_and(|r| r.instructions.iter().any(|row| row.op == Opcode::ReturnBlock))) =>
        {
            return reverse_return(m, r, block, element, encoding, destination);
        }
        (
            "map" | "collect" | "select" | "filter" | "reject" | "any?" | "all?" | "each",
            [],
            false,
        ) => {
            let mode = match name {
                "map" | "collect" => Iteration::Map,
                "select" | "filter" => Iteration::Select,
                "reject" => Iteration::Reject,
                "any?" => Iteration::Any,
                "all?" => Iteration::All,
                _ => Iteration::Map,
            };
            for helper in ["each", "length", "[]"] {
                verify(m, "Array", helper, false)?;
            }
            let valid = m.expressions.borrow().element_valid(receiver);
            if matches!(name, "map" | "collect")
                && m.building_graph()
                && (m.array_callback_depth == 0 || crate::return_region::native_body(m))
                && indexes_call_result(m, block)
            {
                return crate::host_each::analyze_block_map(
                    m, r, block, name, (element, encoding), destination,
                ).map(Some);
            }
            if name == "each" && m.building_graph() {
                if writes_collection(m, block) {
                    // An existing Symbol record is not a String dictionary.
                    // Discover its modified slots from the actual stores.
                    let target = captured_collection(m, block, "Hash")?
                        .filter(|id| !crate::symbolic::join::field_table(&m.state.heap[id]));
                    return crate::host_each::analyze(
                        m, r, block, target, element, encoding, valid, destination,
                    ).map(Some);
                }
                // An outer Hash passed to a Ruby helper can be mutated by
                // the callee. Preserve the collector across iterations.
                if let Some(target) = captured_collection_where(m, block, "Hash", passes_capture)? {
                    return crate::host_each::analyze(
                        m, r, block, Some(target), element, encoding, valid, destination,
                    ).map(Some);
                }
                if let Some(target) = captured_merge_target(m, block)? {
                    return crate::host_each::analyze(
                        m, r, block, Some(target), element, encoding, valid, destination,
                    ).map(Some);
                }
                if let Some(target) = forwarded_hash_target(m, block)? {
                    return crate::host_each::analyze(
                        m, r, block, Some(target), element, encoding, valid, destination,
                    ).map(Some);
                }
                if element == Types::BYTES {
                    if let Some(target) = crate::host_each::target(m, block)? {
                        return crate::host_each::analyze(
                            m, r, block, Some(target), element, encoding, valid, destination,
                        ).map(Some);
                    }
                }
            }
            if name == "each" && element == Types::BYTES {
                if let (Some(encoding), Some(captured)) = (encoding, captured_array(m, block)?) {
                    match carry_array(m, r.clone(), block, captured, encoding, valid) {
                        Ok(()) => return returning(m, r, destination),
                        Err(Failure::Refusal(_)) if m.building_graph() && !m.pure_array_callback => {}
                        Err(error) => return Err(error),
                    }
                }
            }
            if name == "each" && m.array_callback_depth == 0 && m.expressions.borrow().element_pair(&r).is_none() {
                if let Some(slot) = CaptureSlot::single_write(m, block)? {
                    verify(m, "Array", "block_given?", true)?;
                    verify(m, "Integer", "<", false)?;
                    verify(m, "Integer", "+", false)?;
                    let initial = slot.read(&m.state)?;
                    match fold(m, r.clone(), &initial, block, element, encoding, Some(slot)) {
                        Ok((result, _)) => {
                            // Snapshot once even when the caller uses the result twice.
                            let (saved, action) = crate::predicate_values::snapshot(m, result)?;
                            slot.write(&mut m.state, saved)?;
                            return returning_with_action(m, r, destination, Some(action));
                        }
                        Err(Failure::Refusal(_)) if m.building_graph() && !m.pure_array_callback => {}
                        Err(error) => return Err(error),
                    }
                }
            }
            let checked_map = (name == "map" || name == "collect"
                && matches!(block, Value::Symbol(name) if matches!(name.as_ref(), "bytesize" | "to_i")))
                && m.array_callback_depth == 0 && m.building_graph();
            if checked_map {
                verify(m, "Array", "<<", false)?;
                verify(m, "Array", "block_given?", true)?;
                verify(m, "Integer", "<", false)?;
                verify(m, "Integer", "+", false)?;
            }
            let (parameter, argument) = iteration_formal(m, receiver, element, encoding, valid);
            let callback_mode = if matches!(name, "map" | "collect") {
                CallbackMode::Map { checked: checked_map }
            } else {
                CallbackMode::Total
            };
            let retain = mode == Iteration::Map && m.building_graph() && !m.pure_array_callback
                && m.array_callback_depth == 0 && !crate::runtime_hashes::collection_origin(m, &r);
            // A nested map can raise even when none of its writes escape.
            // Keep the exception in the ordered callback if it cannot be
            // summarized as a value with one static failure.
            let nested_map = m.array_callback_depth != 0 && mode == Iteration::Map
                && crate::array_edits::private_scalar(m, &r);
            let ordered = m.building_graph() && !m.pure_array_callback
                && matches!(name, "map" | "collect" | "each")
                && matches!(block, Value::Block { strict: false, .. })
                && (name == "each" || nested_map || m.array_callback_depth == 0 || crate::return_region::native_body(m));
            let mut changes = crate::host_each::Changes::default();
            let summary = summarize_result(m, block, vec![argument], parameter, None, callback_mode,
                retain, ordered.then_some(&mut changes));
            if let Some(work) = changes.visits {
                m.nested_analysis_visits += work;
                return crate::host_each::ordered(m, r, block, name, element, encoding, valid,
                    destination, changes).map(Some);
            }
            // A write to the yielded object can require an ordered
            // operation before a pure callback has even reached its exit.
            // Only a refused analysis can retry here. Propagate effects
            // asking the enclosing analysis to widen its inputs.
            if ordered && (name == "each" || nested_map) && matches!(summary, Err(Failure::Refusal(_))) {
                return crate::host_each::ordered(m, r, block, name, element, encoding, valid,
                    destination, changes).map(Some);
            }
            let (body, graph) = summary?;
            if let Some(state) = graph {
                let (value, action) = objects::pack(m, r, parameter, state, body.value)?;
                return returning_with_action(m, value, destination, Some(action));
            }
            if name == "each" {
                // This body is total and cannot modify state or emit an effect.
                return returning(m, r, destination);
            }
            let result_type = if matches!(mode, Iteration::Any | Iteration::All) {
                Types::BOOL
            } else {
                Types::ARRAY
            };
            let lowered_type = if body.failure.is_some() {
                result_type.union(Types::NIL)
            } else {
                result_type
            };
            let result = m.expressions.borrow_mut().fresh(
                Expr::Iterate {
                    array: r,
                    parameter,
                    body: body.value,
                    guard: body.failure.as_ref().map(|_| body.valid.into()),
                    mode,
                },
                lowered_type,
            );
            if let Some(failure) = body.failure {
                return checked_map_result(m, result, failure, name, destination, !m.pure_array_callback);
            }
            if mode == Iteration::Map && m.building_graph() && !m.pure_array_callback
                && matches!(block, Value::Symbol(name) if matches!(name.as_ref(), "bytesize" | "to_i"))
            {
                return ordered_fold(m, result, destination);
            }
            result
        }
        _ => return Ok(None),
    };
    returning(m, result, destination)
}

/// Evaluate a total callback over the shared Array's current items at the send.
pub(crate) fn scan_shared(
    m: &mut Machine, array: Value, name: &str, args: &[Value], block: &Value,
    implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if matches!((name, args, block), ("max" | "min", [], Value::Nil)) {
        let element = crate::runtime_hashes::array_domain(m, &array);
        if matches!(element, Types::BYTES | Types::INT) {
            verify(m, "Array", name, implicit)?;
            let order = if name == "max" { PureOp::Greater } else { PureOp::Less };
            for (owner, selector, implicit) in [
                ("Array", "each", false), ("Array", "__core_block_given", true),
                ("Array", "__core_array_length", true), ("Array", "__core_array_get", false),
                ("Array", "__svalue", false), ("Integer", "==", false),
                ("Integer", "+", false), ("Integer", "<", false),
                (if element == Types::INT { "Integer" } else { "String" }, "<=>", false),
                ("Integer", if name == "max" { ">" } else { "<" }, false),
            ] {
                verify(m, owner, selector, implicit)?;
            }
            // Each element is non-nil. A nil accumulator marks the first
            // trip, and is also the result for an empty input. Select is
            // lazy, so the comparison never sees that sentinel. Keep the
            // first object on ties, just like Enumerable's strict test.
            let domain = element.union(Types::NIL);
            let mode = if element == Types::BYTES {
                crate::heap_strings::element_mode(m, &array)
            } else { None };
            let (accumulator, best) = formal(m, domain, mode, false);
            let (parameter, item) = formal(m, element, mode, false);
            let mut arena = m.expressions.borrow_mut();
            let first = arena.apply(PureOp::IsNil, vec![best], Types::BOOL);
            let prior = Value::Dynamic { id: accumulator, types: element };
            let operands = vec![item.clone(), prior.clone()];
            let args = if element == Types::BYTES {
                vec![arena.apply(PureOp::StringOrder, operands, Types::INT), Value::int(0)]
            } else { operands };
            let better = arena.apply(order, args, Types::BOOL);
            let winner = arena.select(better, item.clone(), prior)?;
            let body = arena.select(first, item, winner)?;
            let contents = arena.fresh(Expr::SharedArrayContents { array: array.clone(), element }, Types::ARRAY);
            let result = arena.fresh(Expr::Fold {
                array: contents, initial: Value::Nil, parameter, accumulator,
                body: body.into(), halt_on_false: false, halt_on_nil: false,
            }, domain);
            if element == Types::BYTES {
                crate::heap_strings::annotate_element(&mut arena, &array, &result);
            }
            drop(arena);
            return ordered_fold(m, result, destination);
        }
    }
    if let ("reduce" | "inject", [initial, Value::Symbol(selector)], Value::Nil) = (name, args, block) {
        let element = crate::runtime_hashes::array_domain(m, &array);
        if selector.as_ref() == "+" && expr::types(initial) == Some(Types::BYTES)
            && element.contains(Types::BYTES) && element.subset(Types::OPTIONAL_BYTES)
        {
            verify(m, "Array", name, implicit)?;
            crate::array_symbol::verify_reduce(m, name, "String")?;
            let encoding = crate::heap_strings::element_mode(m, &array);
            let contents = m.expressions.borrow_mut().fresh(
                Expr::SharedArrayContents { array, element }, Types::ARRAY,
            );
            let failure = if element.contains(Types::NIL) {
                match crate::native_error_messages::nil_string_add::<()>(m, false) {
                    Err(Failure::Ruby(error)) => Some(Completion::Raise(error)),
                    Err(error) => return Err(error),
                    Ok(()) => unreachable!("nil String operand was accepted"),
                }
            } else {
                None
            };
            let result = string_fold(m, contents, initial, encoding, failure.is_some())?;
            if let Some(failure) = failure {
                let (value, action) = crate::predicate_values::snapshot(m, result)?;
                let is_nil = operation(m, PureOp::IsNil, vec![value.clone()], Types::BOOL);
                let test = operation(m, PureOp::Not, vec![is_nil], Types::BOOL);
                let Value::Dynamic { id, .. } = value else { unreachable!() };
                return Ok(Some(Step::CheckedHash {
                    action, test, result: Value::Dynamic { id, types: Types::BYTES }, failure, destination,
                }));
            }
            return ordered_fold(m, result, destination);
        }
    }
    let mode = match (name, args, block) {
        ("compact", [], Value::Nil) => Some(Iteration::Compact),
        ("map" | "collect", [], Value::Block { .. } | Value::Symbol(_)) => Some(Iteration::Map),
        ("select" | "filter", [], Value::Block { .. }) => Some(Iteration::Select),
        ("reject", [], Value::Block { .. }) => Some(Iteration::Reject),
        ("any?", [], Value::Block { .. } | Value::Nil) => Some(Iteration::Any),
        ("all?", [], Value::Block { .. } | Value::Nil) => Some(Iteration::All),
        ("count", [], Value::Block { .. }) | ("include?", [_], Value::Nil)
            | ("reduce" | "inject", [_], Value::Block { .. }) => None,
        _ => return Ok(None),
    };
    let element = crate::runtime_hashes::array_domain(m, &array);
    let include = name == "include?";
    if include {
        // The runtime's scalar equality compares symbol names and nil
        // directly. Verify each possible element's == below, including
        // the nil arm of a partially completed destructive walk.
        let supported = crate::runtime_hashes::type_with_symbol(&args[0]).is_some_and(|needle| {
            let both = element.union(needle);
            both.subset(Types::OPTIONAL_BYTES) || both.subset(Types::SYMBOL.union(Types::NIL))
        });
        if !supported {
            return Err("shared Array include? needs compatible String or Symbol operands, possibly nil".into());
        }
    }
    verify(m, "Array", name, implicit)?;
    for helper in ["each", "length", "[]"] {
        verify(m, "Array", helper, false)?;
    }
    if mode == Some(Iteration::Map) {
        for helper in ["__core_block_given", "__core_array_length", "__core_array_get", "__core_array_push"] {
            verify(m, "Array", helper, true)?;
        }
        for helper in ["<", "+"] {
            verify(m, "Integer", helper, false)?;
        }
    }
    if element == Types::INSTANCE && mode == Some(Iteration::Map) && matches!(block, Value::Block { .. }) {
        return crate::host_each::analyze_shared_array(m, array.clone(), block, &array, name, destination).map(Some);
    }
    if matches!(mode, Some(Iteration::Compact | Iteration::Select | Iteration::Reject)) {
        verify(m, "Array", "<<", false)?;
        // An object predicate may update captured state or observe a tag
        // written by a preceding call. Analyze it in Ruby evaluation order.
        if element == Types::INSTANCE && !m.pure_array_callback
            && matches!(mode, Some(Iteration::Select | Iteration::Reject))
        {
            return crate::host_each::analyze_shared_array(m, array.clone(), block, &array, name, destination).map(Some);
        }
    }
    if include {
        for (types, _, class) in m.world.runtime_classes.clone().iter() {
            if element.contains(types) {
                verify(m, class, "==", false)?;
            }
        }
    } else if name == "count" {
        verify(m, "Integer", "+", false)?;
        verify(m, "Proc", "call", false)?;
    } else if mode.is_none() {
        let scalar = Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT);
        if !expr::types(&args[0]).is_some_and(|types| types.subset(scalar)) {
            return Err("shared Array reduce needs a scalar accumulator".into());
        }
    }
    let contents = m.expressions.borrow_mut().fresh(
        Expr::SharedArrayContents { array: array.clone(), element }, Types::ARRAY,
    );
    let result = match mode {
        Some(mode) => {
            let (parameter, argument) = formal(m, element, None, false);
            if element == Types::INSTANCE { objects::live::root(m, &array, &argument); }
            crate::heap_strings::annotate_element(&mut m.expressions.borrow_mut(), &array, &argument);
            let callback = if *block == Value::Nil {
                CallbackBody::total(argument)
            } else {
                let checked_conversion = mode == Iteration::Map && !m.pure_array_callback
                    && matches!(block, Value::Symbol(name) if matches!(name.as_ref(), "bytesize" | "to_i"));
                let callback = if checked_conversion { CallbackMode::Map { checked: true } }
                    else { CallbackMode::Total };
                summarize(m, block, vec![argument], parameter, None, callback)?
            };
            if mode == Iteration::Map && !expr::types(&callback.value).is_some_and(|types|
                types.subset(Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT)))
            {
                return Err("shared Array map needs a scalar result".into());
            }
            let result_type = if matches!(mode, Iteration::Any | Iteration::All) {
                Types::BOOL
            } else {
                Types::ARRAY
            };
            let guard = callback.failure.as_ref().map(|_| callback.valid);
            let types = if guard.is_some() { result_type.union(Types::NIL) } else { result_type };
            let result = m.expressions.borrow_mut().fresh(Expr::Iterate {
                array: contents, parameter, body: callback.value, guard: guard.map(Into::into), mode,
            }, types);
            if let Some(failure) = callback.failure {
                return checked_map_result(m, result, failure, name, destination, true);
            }
            result
        }
        None if name == "count" => {
            // Only a total predicate can be folded without a callback
            // effect plan. Count at the send, before later mutations.
            let (parameter, item) = formal(m, element, None, false);
            if element == Types::INSTANCE { objects::live::root(m, &array, &item); }
            crate::heap_strings::annotate_element(&mut m.expressions.borrow_mut(), &array, &item);
            let predicate = summarize(m, block, vec![item], parameter, None, CallbackMode::Total)?;
            let (accumulator, carried) = formal(m, Types::INT, None, false);
            let mut arena = m.expressions.borrow_mut();
            // At most one increment per element of a u32-length array.
            let bound = PureOp::BoundedInteger { low: 0, high: i64::from(u32::MAX) };
            let carried = arena.apply(bound.clone(), vec![carried], Types::INT);
            let step = arena.select(predicate.value, Value::int(1), Value::int(0))?;
            let body = arena.apply(PureOp::Add, vec![carried, step], Types::INT);
            let result = arena.fresh(Expr::Fold {
                array: contents, initial: Value::int(0), parameter, accumulator, body: body.into(),
                halt_on_false: false, halt_on_nil: false,
            }, Types::INT);
            arena.apply(bound, vec![result], Types::INT)
        }
        None if include => operation(m, PureOp::ArrayInclude, vec![contents, args[0].clone()], Types::BOOL),
        None => {
            let (value, early_return) = fold(m, contents, &args[0], block, element, None, None)?;
            let scalar = Types::OPTIONAL_BYTES.union(Types::BOOL).union(Types::INT);
            if early_return.is_some() || !expr::types(&value).is_some_and(|types| types.subset(scalar)) {
                return Err("shared Array reduce needs a scalar accumulator".into());
            }
            value
        }
    };
    if element == Types::INSTANCE && matches!(mode, Some(Iteration::Select | Iteration::Reject | Iteration::Compact)) {
        let (value, action) = crate::predicate_values::snapshot(m, result)?;
        // Iterate returns a flat vector of row references, not a shared
        // Array header. The filtered rows still belong to the source graph.
        let Value::Dynamic { id, .. } = array else { unreachable!() };
        let shape = m.expressions.borrow().instance_refs.get(&id).copied().ok_or("missing input row shape")?;
        let value = objects::live::collection(m, value, shape)?;
        return returning_with_action(m, value, destination, Some(action));
    }
    if m.pure_array_callback && matches!(mode, Some(Iteration::All | Iteration::Any)) {
        return returning(m, result, destination);
    }
    ordered_fold(m, result, destination)
}

// Capture the accumulator at the Ruby send before a later write can change
// the array or a shared String read by the callback.
fn ordered_fold(m: &mut Machine, result: Value, destination: usize) -> R<Option<Step>> {
    let (value, action) = crate::predicate_values::snapshot(m, result)?;
    returning(m, value, destination)?;
    Ok(Some(Step::IteratorHash(action)))
}

fn map_runtime(
    m: &mut Machine,
    array: Value,
    block: &Value,
    name: &str,
    (element, encoding): (Types, Option<Encoding>),
    destination: usize,
) -> R<Option<Step>> {
    let local = || {
        let arena = m.expressions.borrow();
        crate::array_edits::allocated_in_callback(&arena, arena.scope, &array)
    };
    if !crate::array_edits::private_scalar(m, &array) || m.array_callback_depth != 0 && !local() {
        return Err("runtime map! needs a private scalar Array".into());
    }
    crate::array_edits::mutable(m, &array)?;
    let valid = m.expressions.borrow().element_valid(&array);
    for (owner, helper, implicit) in [
        ("Array", "block_given?", true), ("Array", "frozen?", true),
        ("Array", "length", false), ("Array", "[]", false), ("Array", "[]=", false),
        ("Integer", "<", false), ("Integer", "+", false),
    ] {
        verify(m, owner, helper, implicit)?;
    }
    let (parameter, item) = formal(m, element, encoding, valid);
    // A pure map receives a different field each time. Transfer the
    // owner's proof to the formal for the duration of this callback.
    let proof = (element == Types::BYTES && valid && m.state.assumptions.contains_key(&valid_fields(&m.expressions.borrow(), &array))).then(|| {
        let test = m.expressions.borrow_mut().apply(PureOp::ValidEncoding, vec![item.clone()], Types::BOOL);
        m.state.assumptions.insert(test.clone(), Value::Bool(true));
        test
    });
    let analysis = summarize_live_map(m, &array, block, item, parameter, (element, encoding), valid);
    if let Some(test) = proof { m.state.assumptions.remove(&test); }
    let (body, mode) = analysis?;
    let mut arena = m.expressions.borrow_mut();
    let mapped = arena.fresh(
        Expr::Iterate {
            array: array.clone(),
            parameter,
            body: body.value,
            guard: body.failure.as_ref().map(|_| body.valid.into()),
            mode,
        },
        Types::ARRAY,
    );
    let Some(failure) = body.failure else {
        drop(arena);
        m.state = m.state.put_alias(array, mapped.clone())?;
        return returning(m, mapped, destination);
    };
    let length = |arena: &mut expr::Expressions, value| {
        arena.apply(PureOp::ByteSize, vec![value], Types::INT)
    };
    let expected = length(&mut arena, array.clone());
    let written = length(&mut arena, mapped.clone());
    let test = arena.apply(PureOp::Equal, vec![expected, written], Types::BOOL);
    let partial = arena.fresh(
        Expr::ArrayWithPrefix { original: array.clone(), prefix: mapped.clone() },
        Types::ARRAY,
    );
    drop(arena);
    let failure = map_failure(m, failure, name)?;
    m.state = m.state.put_alias(array.clone(), partial)?;
    Ok(Some(Step::Checked {
        test,
        result: mapped,
        failure,
        destination,
        success_alias: Some(array),
    }))
}

fn summarize_live_map(
    m: &mut Machine,
    array: &Value,
    block: &Value,
    item: Value,
    parameter: ExprId,
    mut domain: (Types, Option<Encoding>),
    mut valid: bool,
) -> R<(CallbackBody, Iteration)> {
    loop {
        let live = m.expressions.borrow_mut().fresh(
            Expr::ArrayParameter { element: domain.0, encoding: domain.1, valid },
            Types::ARRAY,
        );
        let prior = m.state.aliases.insert(array.clone(), live.clone());
        let analysis = summarize(
            m, block, vec![item.clone()], parameter, None, CallbackMode::Map { checked: true },
        );
        if let Some(prior) = prior {
            m.state.aliases.insert(array.clone(), prior);
        } else {
            m.state.aliases.remove(array);
        }
        let body = analysis?;
        let arena = m.expressions.borrow();
        let mapped = expr::types(&body.value).ok_or("map! needs scalar elements")?;
        let next = expr::join_element_types(domain, (mapped, arena.encoding(&body.value)));
        let next_valid = valid && (!mapped.contains(Types::BYTES) || arena.known_valid(&body.value));
        // During a callback the alias may expose both original and converted
        // elements. Type alternatives only grow and encoding facts only weaken.
        if (next, next_valid) != (domain, valid) {
            (domain, valid) = (next, next_valid);
            continue;
        }
        let Value::Dynamic { id, .. } = live else { unreachable!("array formal") };
        let mut pending = vec![body.value.clone(), body.valid.clone()];
        let mut visited = BTreeSet::new();
        while let Some(value) = pending.pop() {
            let Value::Dynamic { id: source, .. } = value else { continue };
            if source == id {
                return Ok((body, Iteration::MapLive(id)));
            }
            if visited.insert(source) {
                arena.nodes[source.0 as usize].visit_inputs(|value| pending.push(value.clone()));
            }
        }
        return Ok((body, Iteration::MapPrefix));
    }
}

pub(crate) fn flatten(
    m: &mut Machine,
    value: &Value,
    depth: i64,
    path: &mut Vec<u64>,
    result: &mut Vec<Value>,
) -> R<bool> {
    let id = value.local()?;
    if path.len() >= 256 {
        return Err("Array flatten depth exceeds static budget".into());
    }
    if depth < 0 && path.contains(&id) {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    path.push(id);
    let items = m.state.object(value)?.data.clone();
    let mut changed = false;
    for item in items {
        if result.len() >= 4096 {
            return Err("Array flatten result exceeds static budget".into());
        }
        if depth == 0 {
            result.push(item);
            continue;
        }
        let item = m.materialize(&item)?;
        if matches!(&item, Value::Dynamic { types, .. } if types.contains(Types::ARRAY) && *types != Types::ARRAY)
            || matches!(&item, Value::Pointer { .. } | Value::Record(_, _))
        {
            return Err("Array flatten requires a known nested value type".into());
        }
        let owner = m.world.owner(&item, &m.state)?;
        if owner == "Array" {
            if !matches!(&item, Value::Local(id) if !m.state.runtime_arrays.contains_key(id)) {
                return Err("Array flatten needs a source-known nested Array".into());
            }
            changed = true;
            flatten(
                m,
                &item,
                if depth < 0 { -1 } else { depth - 1 },
                path,
                result,
            )?;
        } else {
            verify(m, &owner, "__array_try_to_ary", true)?;
            if m.world
                .ancestors(&owner)?
                .iter()
                .any(|name| name == "Array")
                || crate::reflection::presence(&m.world, &owner, "to_ary")?.0
            {
                return Err("Array flatten needs analyzed to_ary dispatch".into());
            }
            result.push(item);
        }
    }
    path.pop();
    Ok(changed)
}

/// These operations know the Array layout even when its elements come from the request.
fn finite_methods(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool,
    destination: usize,
) -> R<Option<Step>> {
    if !matches!((name, args),
        ("first" | "last" | "delete_at" | "shift" | "rotate" | "rotate!", [Value::Integer(_)])
        | ("reverse" | "reverse!" | "compact" | "compact!" | "rotate" | "rotate!" | "shift", [])
        | ("concat" | "unshift", _)
        | ("index" | "rindex", [_]))
        || crate::collection_equality::known_kind(m, receiver)? != Some("Array")
    {
        return Ok(None);
    }
    let object = m.state.object(receiver)?;
    let owner = object.class.clone();
    let mut items = object.data.clone();
    verify(m, &owner, name, implicit)?;
    let result = match (name, args) {
        ("first" | "last", [Value::Integer(count)]) => {
            if count.sign() == num_bigint::Sign::Minus {
                return Err(crate::array_edits::error("ArgumentError", Value::text("negative array size")));
            }
            let count = count.to_usize().unwrap_or(items.len()).min(items.len());
            if name == "last" { items.drain(..items.len() - count); }
            else { items.truncate(count); }
            let (array, state) = m.state.allocate("Array", "Array", Default::default(), items);
            m.state = state;
            array
        }
        ("reverse", []) => {
            items.reverse();
            let (array, state) = m.state.allocate("Array", "Array", Default::default(), items);
            m.state = state;
            array
        }
        ("reverse!", []) => {
            crate::array_edits::mutable(m, receiver)?;
            if items.len() > 1 {
                items.reverse();
                m.state = m.state.replace_data(receiver, items)?;
            }
            receiver.clone()
        }
        ("compact" | "compact!", []) => {
            if name == "compact!" {
                crate::array_edits::mutable(m, receiver)?;
            }
            let before = items.len();
            let mut kept = Vec::with_capacity(before);
            for item in items {
                let is_nil = operation(m, PureOp::IsNil, vec![item.clone()], Types::BOOL);
                match crate::branch_facts::known(m, &is_nil) {
                    Some(true) => {}
                    Some(false) => kept.push(item),
                    None => return Ok(Some(Step::Refine { value: is_nil, nil_test: false })),
                }
            }
            if name == "compact!" {
                if kept.len() == before {
                    Value::Nil
                } else {
                    m.state = m.state.replace_data(receiver, kept)?;
                    receiver.clone()
                }
            } else {
                let (array, state) = m.state.allocate("Array", "Array", Default::default(), kept);
                m.state = state;
                array
            }
        }
        ("rotate" | "rotate!", _) => {
            let count = crate::array_edits::rotation_count(m, args)?;
            let count = count.small().map_err(|_| "finite Array rotation needs a known Integer count")?;
            if name == "rotate!" {
                crate::array_edits::mutable(m, receiver)?;
            }
            if !items.is_empty() {
                let offset = count.rem_euclid(items.len() as i64) as usize;
                items.rotate_left(offset);
            }
            if name == "rotate!" {
                m.state = m.state.replace_data(receiver, items)?;
                receiver.clone()
            } else {
                let (array, state) = m.state.allocate("Array", "Array", Default::default(), items);
                m.state = state;
                array
            }
        }
        ("shift", []) => {
            crate::array_edits::mutable(m, receiver)?;
            if items.is_empty() {
                Value::Nil
            } else {
                let item = items.remove(0);
                m.state = m.state.replace_data(receiver, items)?;
                item
            }
        }
        ("shift", [Value::Integer(count)]) => {
            let count = count.to_i64().ok_or("Array shift count outside i64")?;
            crate::array_edits::mutable(m, receiver)?;
            if count < 0 && !items.is_empty() {
                return Err(crate::array_edits::error("ArgumentError", Value::text("negative array shift")));
            }
            let count = usize::try_from(count).unwrap_or(0).min(items.len());
            let taken = items.drain(..count).collect();
            let (array, state) = m.state.allocate("Array", "Array", Default::default(), taken);
            m.state = state.replace_data(receiver, items)?;
            array
        }
        ("unshift", _) => {
            crate::array_edits::mutable(m, receiver)?;
            items.splice(0..0, args.iter().cloned());
            m.state = m.state.replace_data(receiver, items)?;
            receiver.clone()
        }
        ("delete_at", [Value::Integer(index)]) => {
            let length = items.len() as i64;
            let Some(index) = index.to_i64().map(|i| if i < 0 { length + i } else { i })
                .filter(|i| (0..length).contains(i))
            else { return returning(m, Value::Nil, destination); };
            crate::array_edits::mutable(m, receiver)?;
            let item = items.remove(index as usize);
            m.state = m.state.replace_data(receiver, items)?;
            item
        }
        ("concat", [source]) => {
            let source = m.materialize(source)?;
            if crate::collection_equality::known_kind(m, &source)? != Some("Array") {
                return Err("Array concat needs a known Array operand".into());
            }
            crate::array_edits::mutable(m, receiver)?;
            items.extend_from_slice(&m.state.object(&source)?.data);
            m.state = m.state.replace_data(receiver, items)?;
            receiver.clone()
        }
        ("concat", _) => return Err(Failure::Ruby(Value::error("ArgumentError"))),
        ("index" | "rindex", [needle]) => {
            let mut tests = Vec::new();
            let mut result = Value::Nil;
            let reverse = name == "rindex";
            let mut cursor = if reverse { items.len() } else { 0 };
            let mut comparisons = 0;
            loop {
                let current = &m.state.object(receiver)?.data;
                let index = if reverse {
                    let Some(index) = cursor.min(current.len()).checked_sub(1) else { break };
                    index
                } else { cursor };
                let Some(item) = current.get(index).cloned() else { break };
                if comparisons >= 65536 { return Err("Array index comparison exceeds static budget".into()); }
                comparisons += 1;
                if !tests.is_empty() && matches!(item, Value::Local(_) | Value::Saved(_)) {
                    return Err("conditional Array index lookup needs an ordered callback".into());
                }
                let equal = crate::collection_equality::known(m, &item, needle, "==")?;
                cursor = if reverse { index } else { index + 1 };
                let index = Value::int(index as i64);
                match equal {
                    Value::Bool(false) => continue,
                    Value::Bool(true) => { result = index; break; }
                    _ => tests.push((equal, index)),
                }
            }
            let mut arena = m.expressions.borrow_mut();
            for (equal, index) in tests.into_iter().rev() {
                result = arena.select(equal, index, result)?;
            }
            result
        }
        _ => unreachable!("checked finite Array method"),
    };
    returning(m, result, destination)
}

pub(crate) fn concat(m: &mut Machine, left: &Value, right: &Value, implicit: bool) -> R<Option<Value>> {
    let dynamic = |value: &Value| expr::types(value) == Some(Types::ARRAY);
    if !dynamic(left) && !dynamic(right) {
        return Ok(None);
    }
    for array in [left, right] {
        if !dynamic(array)
            && !matches!(array, Value::Local(id) if m.state.heap[id].kind == "Array" && m.state.heap[id].class == "Array")
        {
            return Ok(None);
        }
    }
    verify(m, "Array", "+", implicit)?;
    verify(m, "Array", "to_ary", false)?;
    let left = scalar_array(m, left)?;
    let right = scalar_array(m, right)?;
    Ok(Some(
        m.expressions
            .borrow_mut()
            .fresh(Expr::ArrayConcat { left, right }, Types::ARRAY),
    ))
}

pub(crate) fn scalar_array(m: &mut Machine, array: &Value) -> R<Value> {
    if expr::types(array) == Some(Types::ARRAY) {
        return Ok(array.clone());
    }
    if let Some(value) = m.state.runtime_arrays.get(&array.local()?) {
        return Ok(value.clone());
    }
    let source = m.state.object(array)?;
    if source.kind != "Array" || source.class != "Array" {
        return Err("runtime Array operation requires an exact Array source".into());
    }
    let items = source.data.clone();
    let items = items
        .iter()
        .map(|value| m.materialize(value))
        .collect::<Result<Vec<_>, _>>()?;
    if items
        .iter()
        .any(|value| !expr::types(value).is_some_and(|types| types.subset(Types(15))))
    {
        return Err("Array requires represented scalar elements".into());
    }
    Ok(m.expressions
        .borrow_mut()
        .intern(Expr::ArrayLiteral { items }, Types::ARRAY))
}

/// Keep the local Array identity when ARYCAT appends a native exception trace.
pub(crate) fn append_backtrace(m: &mut Machine, target: &Value, tail: &Value) -> R<()> {
    let Value::Dynamic { id: tail_id, types: Types::ARRAY } = tail else {
        return Err("splat needs a native exception backtrace".into());
    };
    let arena = m.expressions.borrow();
    if !arena.backtraces.contains(tail_id)
        || !arena.element(tail).is_some_and(|(types, _)| types == Types::BYTES)
    {
        return Err("splat needs a represented exception backtrace".into());
    }
    drop(arena);
    let id = target.local()?;
    if m.state.frozen.contains(&id) {
        return Err(crate::array_edits::error("FrozenError", Value::text("can't modify frozen Array")));
    }
    if m.iterator_append_target == Some(id) || m.state.runtime_arrays.contains_key(&id) {
        return Err("splat into a carried Array needs loop state lowering".into());
    }
    let prefix = scalar_array(m, target)?;
    let arena = m.expressions.borrow();
    let Value::Dynamic { id: prefix_id, .. } = &prefix else { unreachable!("scalar Array view") };
    let Expr::ArrayLiteral { items } = &arena.nodes[prefix_id.0 as usize] else {
        return Err("splat target needs a private Array prefix".into());
    };
    let items = items.clone();
    drop(arena);
    for item in &items {
        crate::array_edits::retain(m, item)?;
    }
    let value = m.expressions.borrow_mut().fresh(
        Expr::ArrayConcat { left: prefix, right: tail.clone() }, Types::ARRAY,
    );
    m.state.runtime_arrays.insert(id, value);
    Ok(())
}

#[derive(PartialEq, Eq)]
struct CallbackFailure {
    class: std::rc::Rc<str>,
    message: Value,
    frames: Vec<String>,
    cause: Option<Value>,
}

struct CallbackBody {
    value: Value,
    captured: Option<Value>,
    valid: Value,
    failure: Option<CallbackFailure>,
    early_return: bool,
}

enum CallbackMode {
    Accumulator(u64),
    Capture(CaptureSlot),
    Indexed(CaptureSlot, Value),
    Scan(scan::Output),
    Total,
    Map { checked: bool },
    Returning(Value),
    ReverseReturn(Value),
}

impl CallbackBody {
    fn returned(arena: &expr::SharedExpressions, value: Value, mode: &CallbackMode) -> Self {
        if matches!(mode, CallbackMode::Map { .. }) {
            let converted = crate::decimal_integer::materialize(&mut arena.borrow_mut(), &value);
            if let Some((value, test)) = converted {
                let mut body = Self::total(value);
                if let Some(test) = test {
                    let Value::Error { class, message, .. } = crate::integer_limits::range_error()
                    else { unreachable!("RangeError value") };
                    body.valid = test;
                    body.failure = Some(CallbackFailure { class, message: *message, frames: vec![], cause: None });
                }
                return body;
            }
        }
        Self::total(value)
    }

    fn total(value: Value) -> Self {
        Self {
            value,
            captured: None,
            valid: Value::Bool(true),
            failure: None,
            early_return: false,
        }
    }
}

fn checked_map_result(
    m: &mut Machine,
    result: Value,
    failure: CallbackFailure,
    name: &str,
    destination: usize,
    ordered: bool,
) -> R<Option<Step>> {
    let failure = map_failure(m, failure, name)?;
    let (result, action) = if ordered {
        let (value, action) = crate::predicate_values::snapshot(m, result)?;
        (value, Some(action))
    } else {
        (result, None)
    };
    let nil = operation(m, PureOp::IsNil, vec![result.clone()], Types::BOOL);
    let test = operation(m, PureOp::Not, vec![nil], Types::BOOL);
    let Value::Dynamic { id, .. } = result else {
        return Err("checked iterator needs a runtime result".into());
    };
    let result = Value::Dynamic { id, types: Types::ARRAY };
    Ok(Some(match action {
        Some(action) => Step::CheckedHash { action, test, result, failure, destination },
        None => Step::Checked { success_alias: None, test, result, failure, destination },
    }))
}

fn map_failure(m: &mut Machine, failure: CallbackFailure, name: &str) -> R<Completion> {
    let entry = format!("Array#{name}");
    let id = m.world.snapshot["core_methods"][&entry]
        .as_u64()
        .ok_or("canonical Array#map missing")?;
    let record = m.records.get(&id).ok_or("Array#map record")?;
    let mut sites = record
        .instructions
        .iter()
        .filter(|ins| ins.op == crate::opcode::Opcode::BlockCall);
    let pc = sites
        .next()
        .filter(|_| sites.next().is_none())
        .ok_or("Array#map yield site")?
        .pc;
    let mut frames = failure.frames;
    frames.push(crate::backtrace_values::frame_text(
        m,
        id,
        pc,
        Some(&entry),
    )?);
    frames.extend(crate::backtrace_values::frames(m)?);
    let message = match failure.message {
        message @ Value::Bytes(_) => m.expressions.borrow_mut().fresh_copy(message),
        message => message,
    };
    let trace = if let Some(caller) = m.native_frame.as_ref().map(|frame| frame.trace.clone()) {
        crate::backtrace_values::prepend(m, frames, Some(caller))
    } else {
        crate::backtrace_values::allocate(m, frames)?
    };
    let error = Value::Error {
        class: failure.class,
        message: Box::new(message),
        identity: Box::new(Value::Nil),
        cause_explicit: failure.cause.is_some(),
        cause: Box::new(failure.cause.unwrap_or(Value::Nil)),
        backtrace: Box::new(trace),
    };
    Ok(Completion::Raise(error))
}

pub(crate) fn formal(
    m: &Machine,
    ty: Types,
    encoding: Option<Encoding>,
    valid: bool,
) -> (ExprId, Value) {
    formal_with_pair(m, ty, encoding, valid, None, false)
}

pub(crate) fn iteration_formal(
    m: &Machine, array: &Value, element: Types, encoding: Option<Encoding>, valid: bool,
) -> (ExprId, Value) {
    let arena = m.expressions.borrow();
    let (pair, private_pair) = (arena.element_pair(array), arena.private_pairs(array));
    let values = arena.wire_shape(array).and_then(|kind| kind.map_list()).map(|map| {
        (map.value_types(), (!map.columns.is_empty()).then(|| crate::host::Scalar::StringMap(Box::new(map.clone()))))
    });
    drop(arena);
    if let Some((values, shape)) = values {
        let argument = m.expressions.borrow_mut().fresh(Expr::HeapParameter { values }, Types::HASH);
        let Value::Dynamic { id, .. } = argument else { unreachable!("map element formal") };
        if let Some(shape) = shape { m.expressions.borrow_mut().row_shapes.insert(id, shape); }
        (id, argument)
    } else {
        let (id, value) = formal_with_pair(m, element, encoding, valid, pair, private_pair);
        if element == Types::INSTANCE {
            objects::live::root(m, array, &value);
        }
        (id, value)
    }
}

pub(crate) fn formal_with_pair(
    m: &Machine,
    ty: Types,
    encoding: Option<Encoding>,
    valid: bool,
    pair: Option<PairShape>,
    private_pair: bool,
) -> (ExprId, Value) {
    let value = m.expressions.borrow_mut().fresh(
        Expr::Parameter {
            encoding,
            valid,
            pair,
            private_pair,
        },
        ty,
    );
    let Value::Dynamic { id, .. } = &value else {
        unreachable!("formal allocation")
    };
    (*id, value)
}

/// A call followed by a subscript may have checked exits. Analyze the
/// block in order so those exits precede the next iteration. This only
/// chooses an analysis strategy: both sends still use Ruby dispatch.
fn indexes_call_result(m: &Machine, block: &Value) -> bool {
    let Value::Block { rid, strict: false, .. } = block else { return false };
    let Some(record) = m.records.get(rid) else { return false };
    record.instructions.windows(3).any(|rows| {
        let [call, index, read] = rows else { return false };
        let [slot, name, 1] = read.args.as_ref() else { return false };
        matches!(call.op, Opcode::SendSelf | Opcode::Send | Opcode::SendZero)
            && call.args.first() == Some(slot) && index.args.first() == Some(&(slot + 1))
            && matches!(index.op, Opcode::LoadI0 | Opcode::LoadI1 | Opcode::LoadI2 | Opcode::LoadI3
                | Opcode::LoadI4 | Opcode::LoadI5 | Opcode::LoadI6 | Opcode::LoadI7 | Opcode::LoadI8)
            && read.op == Opcode::Send && record.symbols.get(*name as usize).is_some_and(|name| name == "[]")
    })
}

fn reverse_return(
    m: &mut Machine, array: Value, block: &Value, element: Types,
    encoding: Option<Encoding>, destination: usize,
) -> R<Option<Step>> {
    let Value::Block { frame, .. } = block else {
        return Err("reverse_each requires a lexical block".into());
    };
    let home = m.state.object(&Value::Local(*frame))?.ivars.get("return_home")
        .filter(|home| m.stack.iter().any(|frame| &frame.frame == *home))
        .cloned().ok_or("reverse_each requires an active lexical return target")?;
    for (owner, name, implicit) in [
        ("Array", "block_given?", true), ("Array", "length", true), ("Array", "[]", true),
        ("Integer", "-", false), ("Integer", ">=", false),
    ] {
        verify(m, owner, name, implicit)?;
    }
    let valid = m.expressions.borrow().element_valid(&array);
    let (parameter, argument) = formal(m, element, encoding, valid);
    let body = summarize(m, block, vec![argument], parameter, None, CallbackMode::ReverseReturn(home.clone()))?;
    if !body.early_return {
        return returning(m, array, destination);
    }
    let found = m.expressions.borrow_mut().fresh(Expr::Iterate {
        array: array.clone(), parameter, body: body.value, guard: None, mode: Iteration::ReverseReturn,
    }, Types::OPTIONAL_BYTES);
    let test = operation(m, PureOp::IsNil, vec![found.clone()], Types::BOOL);
    let Value::Dynamic { id, .. } = found else { unreachable!() };
    Ok(Some(Step::Checked {
        success_alias: None,
        test,
        result: array,
        destination,
        failure: Completion::Control(Value::Transfer {
            kind: "nonlocal_return".into(),
            target: Box::new(home),
            value: Box::new(Value::Dynamic { id, types: Types::BYTES }),
        }),
    }))
}

/// Sum a private mapped Array when the item and every partial total fit int61.
fn sum_mapped_integers(
    m: &mut Machine, array: Value, initial: &Value, selector: &str,
) -> R<Option<Value>> {
    let bounds = {
        let arena = m.expressions.borrow();
        arena.mapped_integer_sum_bounds(&array, initial)
    };
    let Some(bounds) = bounds else { return Ok(None) };
    let (low, high) = bounds.total;
    crate::array_symbol::verify_reduce(m, selector, "Integer")?;
    let (parameter, item) = formal(m, Types::INT, None, false);
    let (accumulator, carried) = formal(m, Types::INT, None, false);
    let mut arena = m.expressions.borrow_mut();
    let carried = arena.apply(PureOp::BoundedInteger { low, high }, vec![carried], Types::INT);
    let item = arena.apply(PureOp::BoundedInteger {
        low: bounds.item.0, high: bounds.item.1,
    }, vec![item], Types::INT);
    let body = arena.apply(PureOp::Add, vec![carried, item], Types::INT);
    let value = arena.fresh(Expr::Fold {
        array, initial: initial.clone(), parameter, accumulator, body: body.into(),
        halt_on_false: false, halt_on_nil: false,
    }, Types::INT);
    Ok(Some(arena.apply(PureOp::BoundedInteger { low, high }, vec![value], Types::INT)))
}

fn string_fold(
    m: &mut Machine,
    array: Value,
    initial: &Value,
    element_encoding: Option<Encoding>,
    nullable_item: bool,
) -> R<Value> {
    let (encoding, valid) = {
        let arena = m.expressions.borrow();
        let encoding = arena.encoding(initial).filter(|mode| Some(*mode) == element_encoding)
            .ok_or("runtime String reduce with :+ needs a single common encoding")?;
        (encoding, arena.known_valid(initial) && arena.element_valid(&array))
    };
    verify(m, "String", "__to_str", false)?;
    verify(m, "String", "__core_string_add", true)?;
    let (accumulator, carried) = formal(m, Types::BYTES, Some(encoding), valid);
    let result_types = if nullable_item { Types::OPTIONAL_BYTES } else { Types::BYTES };
    let (parameter, item) = formal(m, result_types, Some(encoding), valid);
    let mut arena = m.expressions.borrow_mut();
    let joined = arena.apply(PureOp::Concat, vec![carried, item.clone()], Types::BYTES);
    let body = if nullable_item {
        let nil = arena.apply(PureOp::IsNil, vec![item], Types::BOOL);
        arena.select(nil, Value::Nil, joined)?
    } else {
        joined
    };
    Ok(arena.fresh(Expr::Fold {
        array, initial: initial.clone(), parameter, accumulator, body: body.into(), halt_on_false: false, halt_on_nil: nullable_item,
    }, result_types))
}

/// A direct lexical local, never a cell shared by restored environments.
/// The callback may write it several times. Only its value on each normal
/// exit is carried around the loop, independently of the block return value.
#[derive(Clone, Copy)]
struct CaptureSlot {
    frame: u64,
    index: usize,
}

impl CaptureSlot {
    fn single_write(m: &Machine, block: &Value) -> R<Option<Self>> {
        let Value::Block { frame, rid, .. } = block else { return Ok(None) };
        if !m.stack.last().is_some_and(|a| a.frame == Value::Local(*frame)) {
            return Ok(None);
        }
        let mut target = None;
        for row in &m.records[rid].instructions {
            if row.op != Opcode::SetUpvar {
                continue;
            }
            let [_, index, 0] = row.args.as_ref() else { return Ok(None) };
            let index = usize::try_from(*index).map_err(|_| "capture coordinates")?;
            if target.is_some_and(|previous| previous != index) {
                return Ok(None);
            }
            target = Some(index);
        }
        let Some(index) = target else { return Ok(None) };
        if !matches!(crate::capture::slot(&m.state, *frame, 0, index)?, Some((_, None))) {
            return Ok(None);
        }
        Ok(Some(Self { frame: *frame, index }))
    }

    fn read(self, state: &State) -> R<Value> {
        Ok(crate::capture::read(state, self.frame, 0, self.index)?)
    }

    fn write(self, state: &mut State, value: Value) -> R<()> {
        state.write_frame_slot(&Value::Local(self.frame), self.index, value)?;
        Ok(())
    }
}

fn fold(
    m: &mut Machine,
    array: Value,
    initial: &Value,
    block: &Value,
    element: Types,
    element_encoding: Option<Encoding>,
    capture: Option<CaptureSlot>,
) -> R<(Value, Option<Value>)> {
    let boxed = crate::runtime_hashes::typed_params(m, initial);
    let initial = boxed.as_ref().unwrap_or(initial);
    fold_with(m, array, initial, element, element_encoding, false, |m, parameter, carried, item, params| {
        let mode = if params {
            CallbackMode::Returning(m.stack.last().ok_or("reduce caller missing")?.frame.clone())
        } else {
            CallbackMode::Total
        };
        if let Some(slot) = capture {
            if params {
                return Err("captured accumulator must be scalar".into());
            }
            slot.write(&mut m.state, carried)?;
            let summary = summarize(m, block, vec![item], parameter, None, CallbackMode::Capture(slot));
            slot.write(&mut m.state, initial.clone())?;
            summary
        } else {
            summarize(m, block, vec![carried, item], parameter, None, mode)
        }
    })
}

/// Use the ordinary fold's type and encoding fixpoint for a composed body.
/// A speculative reduction must also prove a bound for integer arithmetic.
pub(crate) fn fold_pipeline(
    m: &mut Machine, array: Value, initial: &Value, element: Types, encoding: Option<Encoding>,
    mut step: impl FnMut(&mut Machine, ExprId, Value, Value) -> Option<Value>,
) -> Option<Value> {
    if !matches!(expr::types(initial)?, Types::INT | Types::BOOL | Types::BYTES | Types::NIL) {
        return None;
    }
    fold_with(m, array, initial, element, encoding, true, |m, parameter, carried, item, _| {
        let value = step(m, parameter, carried, item).ok_or("unsupported pipeline step")?;
        Ok(CallbackBody::total(value))
    }).ok().map(|(value, _)| value)
}

fn fold_with(
    m: &mut Machine, array: Value, initial: &Value, element: Types, element_encoding: Option<Encoding>,
    pipeline: bool, mut step: impl FnMut(&mut Machine, ExprId, Value, Value, bool) -> R<CallbackBody>,
) -> R<(Value, Option<Value>)> {
    let mut domain = expr::types(initial).ok_or("reduce requires a scalar accumulator")?;
    let params = domain == Types::QUERY_PARAMS && (m.iterator_append_target.is_some() || m.native_frame.is_some());
    let (mut encoding, mut valid, element_valid) = {
        let arena = m.expressions.borrow();
        (
            arena.encoding(initial),
            arena.known_valid(initial),
            arena.element_valid(&array),
        )
    };
    let item_bounds = if element == Types::INT {
        m.expressions.borrow().mapped_integer_item_bounds(&array)
    } else { None };
    loop {
        if !params && domain.contains(Types::ARRAY.union(Types::HASH)) {
            return Err("reduce requires a scalar accumulator".into());
        }
        let (accumulator, carried) = formal(m, domain, encoding, valid);
        let (parameter, item) = formal(m, element, element_encoding, element_valid);
        let item = if let Some((low, high)) = item_bounds {
            operation(m, PureOp::BoundedInteger { low, high }, vec![item], Types::INT)
        } else { item };
        if let Value::Dynamic { id, .. } = &array {
            let source = match &m.expressions.borrow().nodes[id.0 as usize] {
                Expr::SharedArrayContents { array, .. } => Some(array.clone()),
                _ => None,
            };
            if let Some(source) = source {
                if element == Types::INSTANCE { objects::live::root(m, &source, &item); }
                crate::heap_strings::annotate_element(&mut m.expressions.borrow_mut(), &source, &item);
            }
        }
        let body = step(m, parameter, carried, item, params)?;
        let types = expr::types(&body.value).ok_or("reduce result type unknown")?;
        let next = domain.union(if body.early_return {
            Types(types.0 & !Types::BOOL.0)
        } else {
            types
        });
        let (next_encoding, next_valid) = {
            let arena = m.expressions.borrow();
            (
                encoding.filter(|mode| arena.encoding(&body.value) == Some(*mode)),
                valid && arena.known_valid(&body.value),
            )
        };
        if (next, next_encoding, next_valid) == (domain, encoding, valid) {
            let mut arena = m.expressions.borrow_mut();
            let bounded = if domain == Types::INT && !body.early_return {
                arena.bounded_fold(initial, accumulator, &body.value)
            } else {
                None
            };
            if pipeline && domain.contains(Types::INT) && bounded.is_none() {
                return Err("unproven pipeline accumulator bound".into());
            }
            let (value, bound) = match bounded {
                Some((value, bound)) => (value, Some(bound)),
                None => (body.value, None),
            };
            let result = arena.fresh(
                Expr::Fold {
                    array,
                    initial: initial.clone(),
                    parameter,
                    accumulator,
                    body: value.into(),
                    halt_on_false: body.early_return,
                    halt_on_nil: false,
                },
                if body.early_return {
                    domain.union(Types::BOOL)
                } else {
                    domain
                },
            );
            let result = match bound {
                Some(op) => arena.apply(op, vec![result], Types::INT),
                None => result,
            };
            let early_return = body
                .early_return
                .then(|| m.stack.last().unwrap().frame.clone());
            return Ok((result, early_return));
        }
        // Finite ascending type union. The two ancillary proofs only weaken.
        (domain, encoding, valid) = (next, next_encoding, next_valid);
    }
}

fn summarize(
    m: &mut Machine,
    block: &Value,
    args: Vec<Value>,
    parameter: ExprId,
    carry: Option<u64>,
    mode: CallbackMode,
) -> R<CallbackBody> {
    summarize_result(m, block, args, parameter, carry, mode, false, None).map(|(body, _)| body)
}

fn summarize_result(
    m: &mut Machine, block: &Value, args: Vec<Value>, parameter: ExprId, carry: Option<u64>,
    mode: CallbackMode, retain: bool, mut changes: Option<&mut crate::host_each::Changes>,
) -> R<(CallbackBody, Option<State>)> {
    if m.array_callback_depth >= 32 {
        return Err("runtime iterator analysis depth limit".into());
    }
    let mut entry = m.state.clone();
    let mut visits = 0u64;
    loop {
        let mut retained = retain.then(|| entry.clone());
        let (body, work, widened) =
            summarize_entry(m, block, &args, Some(parameter), carry, &mode, &entry, retained.as_mut(), changes.as_deref_mut())?;
        visits = visits.saturating_add(work);
        if widened.is_empty() {
            let object = retain && matches!(body.value, Value::Local(id) if id >= entry.next_id)
                && body.failure.is_none() && !body.early_return && entry == m.state;
            if !object && carry.is_none() {
                let ty = expr::types(&body.value).ok_or("iterator returns an unsupported object")?;
                if !matches!(mode, CallbackMode::Returning(_))
                    && ty.contains(Types::ARRAY.union(Types::HASH))
                {
                    return Err("iterator returning nested Arrays needs aggregate lowering".into());
                }
            }
            m.state = entry;
            m.nested_analysis_visits = m.nested_analysis_visits.saturating_add(visits);
            return Ok((body, retained.filter(|_| object)));
        }
        // Recheck the body with an unreadable match because the next
        // iteration can see either the incoming match or an earlier write.
        for id in widened {
            entry = entry.write(&Value::Local(id), "backref", crate::loop_backref::unknown())?;
        }
    }
}

/// A fused callback must finish normally without changing even the loop's
/// backreference. It can run on actual items or on a single loop formal.
pub(crate) fn total_callback(
    m: &mut Machine, caller: &State, block: &Value, args: &[Value], parameter: Option<ExprId>,
    visits: &mut u64,
) -> Option<Value> {
    callback_result(m, caller, block, args, parameter, visits, CallbackMode::Total)
}

/// The block can change the accumulator's own fields when it returns
/// that same object. Every other caller-visible effect remains forbidden.
pub(crate) fn accumulator_callback(
    m: &mut Machine, caller: &State, block: &Value, args: &[Value], parameter: ExprId, visits: &mut u64,
) -> Option<Value> {
    let id = args.first()?.local().ok()?;
    callback_result(m, caller, block, args, Some(parameter), visits, CallbackMode::Accumulator(id))
}

fn callback_result(
    m: &mut Machine, caller: &State, block: &Value, args: &[Value], parameter: Option<ExprId>,
    visits: &mut u64, mode: CallbackMode,
) -> Option<Value> {
    let mut state = caller.clone();
    let (body, work, widened) = summarize_entry(
        m, block, args, parameter, None, &mode, caller, Some(&mut state), None,
    ).ok()?;
    *visits += work;
    if !widened.is_empty() || body.early_return || body.failure.is_some() { return None; }
    m.state = state;
    Some(body.value)
}

fn summarize_entry(
    m: &Machine,
    block: &Value,
    args: &[Value],
    parameter: Option<ExprId>,
    carry: Option<u64>,
    mode: &CallbackMode,
    entry: &State,
    mut returned: Option<&mut State>,
    changes: Option<&mut crate::host_each::Changes>,
) -> R<(CallbackBody, u64, BTreeSet<u64>)> {
    let mut child = m.clone();
    // A pipeline's input can include private objects from the preceding
    // stage. Analyze with these objects present, but compare the exit with
    // the caller before they were allocated. Other iterators may have
    // widened their entry state before resuming callback analysis.
    if returned.is_none() || matches!(mode, CallbackMode::Map { .. }) { child.state = entry.clone(); }
    child.stack.clear();
    child.effects.clear();
    // Count only instructions in this callback. The parent may have
    // already consumed more than the entire callback allowance.
    child.counts = Default::default();
    child.node_budget = 4096;
    child.nested_analysis_visits = 0;
    child.array_callback_depth += 1;
    child.pure_array_callback = true;
    child.capture_iterator_backtrace = matches!(mode, CallbackMode::Map { checked: true });
    if let CallbackMode::Returning(home) | CallbackMode::ReverseReturn(home) = mode {
        child.outer_homes.push(home.clone());
        child.iterator_append_target = None;
    }
    if matches!(mode, CallbackMode::ReverseReturn(_) | CallbackMode::Total) {
        child.region_materializations = Some(Default::default());
    }
    let outer = std::mem::replace(&mut m.expressions.borrow_mut().scope, parameter);
    let mut widened = BTreeSet::new();
    let result = (|| {
        let plan = match block {
            Value::Block { rid, receiver, .. } => {
                // Keep a break from the active iterator as a transfer. The
                // expression-only probe has no physical yielding frame.
                if matches!(mode, CallbackMode::Total) && args.len() == 1
                    && expr::types(&args[0]) == Some(Types::INSTANCE)
                {
                    if child.iterator_blocks.contains(&crate::machine::iterator_body(block, *rid)) {
                        return Err("recursive array predicate needs a native call boundary".into());
                    }
                    child.iterator_blocks.push(crate::machine::iterator_body(block, *rid));
                } else if changes.is_some() && m.stack.last().is_some_and(|caller|
                    crate::proc_support::break_target(&caller.frame, block, block))
                {
                    child.iterator_blocks.push(crate::machine::iterator_body(block, *rid));
                }
                child.enter(Call {
                    rid: *rid,
                    receiver: receiver.as_ref().clone(),
                    args: args.to_vec(),
                    closure: block.clone(),
                    block: Value::Nil,
                    entry: None,
                    keywords: vec![],
                    destination: 0,
                })?;
                let activation = child.stack.last_mut().ok_or("callback activation missing")?;
                crate::native_ambient::bind(activation, &m.stack);
                crate::symbolic::analyze(child)?
            }
            Value::Symbol(name) if args.len() == 1 => {
                // Reuse ordinary dispatch, including overrides, with a fresh
                // dummy frame for the return destination of Symbol#to_proc.
                verify(&mut child, "Symbol", "to_proc", false)?;
                // The ordered map consumes the current element before any
                // later mutation. It needs no separate per-item snapshot.
                if name.as_ref() == "to_i" && matches!(mode, CallbackMode::Map { checked: true })
                    && !m.pure_array_callback && expr::types(&args[0]) == Some(Types::BYTES)
                    && crate::exception_union::intrinsic(&mut child, "String", name, false)?
                {
                    if let Some(value) = crate::numeric::send(&mut child, &args[0], name, &[], false)? {
                        return Ok((CallbackBody::returned(&m.expressions, value, mode), 1));
                    }
                }
                // Integer#to_s and String#to_s use the same tagged operation.
                // Preserve the original String on that arm, including encoding.
                if name.as_ref() == "to_s" && expr::types(&args[0]) == Some(Types::INT.union(Types::BYTES))
                    && crate::exception_union::intrinsic(&mut child, "String", name, false)?
                    && crate::exception_union::intrinsic(&mut child, "Integer", name, false)?
                {
                    if let Some(value) = crate::dynamic::send(&mut child, &args[0], name, &[], false)? {
                        return Ok((CallbackBody::returned(&m.expressions, value, mode), 1));
                    }
                }
                if name.as_ref() == "bytesize" {
                    let types = expr::types(&args[0]);
                    let checked = matches!(mode, CallbackMode::Map { checked: true });
                    if types == Some(Types::BYTES) || checked && types.is_some_and(|ty| ty.subset(Types::OPTIONAL_BYTES)) {
                        // The iterator checks the type and reads the current
                        // String before any following effect can mutate it.
                        verify(&mut child, "String", "bytesize", false)?;
                        verify(&mut child, "String", "__core_string_bytesize", true)?;
                        let size = operation(m, PureOp::ByteSize, vec![args[0].clone()], Types::INT);
                        let mut body = CallbackBody::total(size);
                        if types != Some(Types::BYTES) {
                            let missing = crate::native_error_messages::missing::<()>(
                                &mut child, Value::Nil, "NilClass", "bytesize",
                            );
                            let error = match missing {
                                Err(Failure::Ruby(Value::Error { class, message, .. })) =>
                                    CallbackFailure { class, message: *message, frames: vec![], cause: None },
                                Err(error) => return Err(error),
                                Ok(()) => unreachable!("nil has no bytesize"),
                            };
                            let nil = operation(m, PureOp::IsNil, vec![args[0].clone()], Types::BOOL);
                            body.valid = operation(m, PureOp::Not, vec![nil], Types::BOOL);
                            body.failure = Some(error);
                        }
                        return Ok((body, 1));
                    }
                }
                let caller = m.stack.last().ok_or("symbol callback has no caller")?;
                let mut frame = caller.clone();
                frame.registers.fill(Value::Nil);
                frame.pc = 0;
                frame.handled.clear();
                frame.exception_contexts.clear();
                crate::native_ambient::bind(&mut frame, &m.stack);
                frame.visits.clear();
                // The dummy frame is never executed. A direct scalar result
                // uses its destination. A Ruby override runs in a child stack.
                let (frame_ref, state) = child.state.allocate(
                    "Object",
                    "Frame",
                    Default::default(),
                    frame.registers.clone(),
                );
                child.state = state;
                frame.frame = frame_ref;
                child.stack.push(frame);
                let step =
                    child.call(args[0].clone(), name, vec![], Value::Nil, false, vec![], 0)?;
                match step {
                    Step::Continue => {
                        let result = child.stack.pop().unwrap().registers[0].clone();
                        if !invariant(entry, &child.state, &mut Default::default()) || !child.effects.is_empty() {
                            return Err("symbol iterator changes caller state".into());
                        }
                        if let Some(state) = returned.as_deref_mut() {
                            retain_result(state, &child.state, &result)?;
                        }
                        return Ok((CallbackBody::returned(&m.expressions, result, mode), 1));
                    }
                    Step::Call(call) => {
                        child.stack.clear();
                        child.enter(call)?;
                        let activation = child.stack.last_mut().ok_or("symbol activation missing")?;
                        crate::native_ambient::bind(activation, &m.stack);
                        crate::symbolic::analyze(child)?
                    }
                    _ => return Err(format!("symbol iterator needs a total unary method: {name} on {:?}", expr::types(&args[0])).into()),
                }
            }
            _ => return Err("runtime iterator needs a source block or Symbol".into()),
        };
        let root = plan.root.ok_or("iterator root")?;
        let body = pure_result(
            &plan, root, entry, carry, mode, &crate::control_context::active(&m.stack),
            &mut widened, &mut Default::default(),
        ).inspect_err(|error| {
            if let (Failure::Refusal(_), Some(changes)) = (error, changes) {
                // Only each discards the callback result. A map can
                // expose the same buffer through every element of its result.
                let scope = if matches!(mode, CallbackMode::Total) { parameter } else { None };
                changes.observe(m, entry, &plan, scope);
            }
        })?;
        if let Some(state) = returned {
            if let CallbackMode::Accumulator(id) = mode {
                if body.value == Value::Local(*id) {
                    let Node::Exit(exit) = plan.get(root) else {
                        return Err("accumulator update needs a single normal exit".into());
                    };
                    state.heap.insert(*id, exit.state.heap[id].clone());
                }
            }
            if matches!(&body.value, Value::Local(id) if !entry.heap.contains_key(id)) {
                results::retain_exits(state, &plan, root, &body.value)?;
            }
        }
        Ok((body, plan.instruction_visits))
    })();
    m.expressions.borrow_mut().scope = outer;
    result.map(|(body, work)| (body, work, widened))
}

fn invariant(entry: &State, exit: &State, scan: &mut crate::reference_scan::Scan) -> bool {
    project_caller(entry, exit, scan) == *entry
}

pub(crate) fn project_caller(entry: &State, exit: &State, scan: &mut crate::reference_scan::Scan) -> State {
    // Branch refinement may narrow a value or record a truth observation.
    // Actual aliases to a new object and writes to an existing object are effects.
    let mut projected = exit.project_with(&[], entry, false, scan);
    projected.assumptions = entry.assumptions.clone();
    forget_refinements(entry, &mut projected);
    projected.next_id = entry.next_id;
    projected
}

pub(crate) fn forget_refinements(entry: &State, projected: &mut State) {
    projected.aliases.retain(|key, value| {
        if entry.aliases.contains_key(key) {
            return true;
        }
        let Value::Dynamic { id, .. } = key else {
            return true;
        };
        !matches!(value, Value::Nil | Value::Bool(_))
            && !matches!(value, Value::Dynamic { id: other, .. } if id == other)
    });
}

fn pure_result(
    plan: &Plan,
    id: NodeId,
    entry: &State,
    carry: Option<u64>,
    mode: &CallbackMode,
    ambient: &Value,
    widened: &mut BTreeSet<u64>,
    scan: &mut crate::reference_scan::Scan,
) -> R<CallbackBody> {
    match plan.get(id) {
        Node::Exit(exit) if exit.effects.is_empty() => {
            if let CallbackMode::ReverseReturn(home) = mode {
                let value = match &exit.completion {
                    Completion::Return(_) => Value::Nil,
                    Completion::Control(Value::Transfer { kind, target, value })
                        if kind.as_ref() == "nonlocal_return" && target.as_ref() == home
                            && expr::types(value) == Some(Types::BYTES) => value.as_ref().clone(),
                    _ => return Err("reverse_each needs an optional String return without effects".into()),
                };
                let mut state = exit.state.clone();
                let saved = plan.iterator_materializations.get(&(id.0 as usize)).cloned().unwrap_or_default();
                let public = crate::return_region::discard_materializations(entry, &mut state, &saved)
                    .ok_or("reverse_each modifies a saved object")?;
                if public.contains(&value) || !invariant(entry, &state, scan) {
                    return Err("reverse_each modifies or exposes caller state".into());
                }
                let mut result = CallbackBody::total(value);
                result.early_return = result.value != Value::Nil;
                return Ok(result);
            }
            if let Completion::Return(value) = &exit.completion {
                let mut state = exit.state.clone();
                if let CallbackMode::Accumulator(id) = mode {
                    if *value == Value::Local(*id) {
                        state.heap.insert(*id, entry.heap[id].clone());
                    }
                }
                if let CallbackMode::Indexed(_, receiver) = mode {
                    objects::discard_index_reads(&mut plan.expressions.borrow_mut(), receiver, entry, &mut state)?;
                }
                let mut captured = None;
                let value = if let CallbackMode::Scan(output) = mode {
                    let (value, next) = output.extract(entry, &mut state)?;
                    captured = next;
                    value
                } else if let CallbackMode::Capture(slot) | CallbackMode::Indexed(slot, _) = mode {
                    let result = slot.read(&state)?;
                    // All other observable state still has to match the entry.
                    slot.write(&mut state, slot.read(entry)?)?;
                    result
                } else if let Some(id) = carry {
                    let value = state
                        .runtime_arrays
                        .get(&id)
                        .ok_or("missing iterator carry")?
                        .clone();
                    state
                        .runtime_arrays
                        .insert(id, entry.runtime_arrays[&id].clone());
                    value
                } else {
                    value.clone()
                };
                let arena = plan.expressions.borrow();
                if matches!(mode, CallbackMode::Returning(_)) {
                    if expr::types(&value)
                        .is_none_or(|types| !types.subset(crate::runtime_hashes::PARAMS_VALUE))
                    {
                        return Err("Params reduce needs a represented result distinct from its early return".into());
                    }
                }
                // A predicate may read an initialized object for the first
                // time. Only a scalar result can ignore the identity of that
                // materialization. The projected state must still be equal.
                if matches!(mode, CallbackMode::Total)
                    && expr::types(&value).is_some_and(|ty| ty.subset(Types::NIL.union(Types::BOOL).union(Types::INT)))
                {
                    if let Some(saved) = plan.iterator_materializations.get(&(id.0 as usize)) {
                        crate::return_region::discard_materializations(entry, &mut state, saved)
                            .ok_or("iterator modifies a saved object")?;
                    }
                }
                // A lookup in a callback can annotate a String from the heap.
                // The expression retains that provenance without modifying caller state.
                discard_read_guards(&mut state, entry, &arena);
                let mut projected = project_caller(entry, &state, scan);
                if projected.heap != entry.heap {
                    crate::loop_backref::restore_for_projection(entry, &mut state, widened)?;
                    projected = project_caller(entry, &state, scan);
                }
                crate::symbolic::join::project_callback_freezes(entry, &mut projected, &arena, arena.scope, &value);
                let transfer = crate::symbolic::join::Transition::new(entry, &projected);
                if transfer.unchanged() {
                    drop(arena);
                    let mut body = CallbackBody::returned(&plan.expressions, value, mode);
                    body.captured = captured;
                    return Ok(body);
                }
                let fields = transfer.differences();
                return Err(format!(
                    "runtime iterator writes caller state ({})",
                    fields.join(", ")
                )
                .into());
            }
            if let Completion::Raise(Value::Error {
                class,
                message,
                identity,
                cause,
                backtrace,
                ..
            }) = &exit.completion
            {
                if matches!(mode, CallbackMode::Map { checked: true })
                    && **identity == Value::Nil
                    && (**cause == Value::Nil || cause.as_ref() == ambient)
                    && invariant(entry, &exit.state, scan)
                {
                    let trace = &exit.state.object(backtrace)?.data;
                    let arena = plan.expressions.borrow();
                    // Capturing a Ruby exception gives a literal message a fresh
                    // identity in the callback. Recreate it in the caller.
                    let message = match message.as_ref() {
                        value @ (Value::Bytes(_) | Value::Nil) => Some(value.clone()),
                        Value::Dynamic { id, .. } => match &arena.nodes[id.0 as usize] {
                            Expr::Copy { value: value @ Value::Bytes(_) } => Some(value.clone()),
                            _ => None,
                        },
                        _ => None,
                    }.ok_or("checked iterator needs a literal exception message")?;
                    let frames = trace
                        .iter()
                        .map(|frame| {
                            let bytes = arena
                                .literal_bytes(frame)
                                .ok_or("iterator backtrace must be static")?;
                            String::from_utf8(bytes).map_err(|_| "iterator backtrace must be UTF-8")
                        })
                        .collect::<Result<_, _>>()?;
                    return Ok(CallbackBody {
                        captured: None,
                        value: Value::Nil,
                        valid: Value::Bool(false),
                        failure: Some(CallbackFailure {
                            class: class.clone(),
                            message,
                            frames,
                            cause: Some(*cause.clone()),
                        }),
                        early_return: false,
                    });
                }
                return Err(format!("runtime iterator can raise {class}").into());
            }
            if let (
                CallbackMode::Returning(home),
                Completion::Control(Value::Transfer {
                    kind,
                    target,
                    value,
                }),
            ) = (mode, &exit.completion)
            {
                if kind.as_ref() == "nonlocal_return"
                    && target.as_ref() == home
                    && **value == Value::Bool(false)
                {
                    let mut state = exit.state.clone();
                    discard_read_guards(&mut state, entry, &plan.expressions.borrow());
                    if invariant(entry, &state, scan) {
                        let mut body = CallbackBody::total(Value::Bool(false));
                        body.early_return = true;
                        return Ok(body);
                    }
                }
            }
        }
        Node::Branch { test, yes, no } => {
            let yes = pure_result(plan, *yes, entry, carry, mode, ambient, widened, scan)?;
            let no = pure_result(plan, *no, entry, carry, mode, ambient, widened, scan)?;
            if yes
                .failure
                .as_ref()
                .zip(no.failure.as_ref())
                .is_some_and(|(a, b)| a != b)
            {
                return Err("runtime iterator has distinct exceptional exits".into());
            }
            let mut arena = plan.expressions.borrow_mut();
            let value = if yes.valid == Value::Bool(false) {
                no.value
            } else if no.valid == Value::Bool(false) {
                yes.value
            } else {
                arena.select(test.clone(), yes.value, no.value)?
            };
            return Ok(CallbackBody {
                value,
                captured: match (yes.captured, no.captured) {
                    (Some(a), Some(b)) => Some(arena.select(test.clone(), a, b)?),
                    (None, None) => None,
                    _ => return Err("inconsistent scan capture".into()),
                },
                valid: arena.select(test.clone(), yes.valid, no.valid)?,
                failure: yes.failure.or(no.failure),
                early_return: yes.early_return || no.early_return,
            });
        }
        _ => {}
    }
    Err("runtime iterator has a write, effect or exceptional exit".into())
}

fn discard_read_guards(state: &mut State, entry: &State, arena: &expr::Expressions) {
    state.escaped_bytes.retain(|value| entry.escaped_bytes.contains(value) ||
        !matches!(value, Value::Dynamic { id, .. } if matches!(arena.nodes[id.0 as usize], Expr::HashLookup { .. })));
}

fn overlay_send(
    m: &mut Machine,
    receiver: &Value,
    id: u64,
    array: Value,
    name: &str,
    args: &[Value],
    block: &Value,
    implicit: bool,
    destination: usize,
) -> R<Option<Step>> {
    if *block == Value::Nil {
        match (name, args) {
            ("freeze" | "frozen?" | "clear" | "[]=" | "replace" | "compact!" | "reverse!" | "rotate!" |
             "shift" | "unshift" | "prepend" | "insert" | "slice!" | "delete_at", _)
            | ("pop", [_]) => {
                return Err("mutation of a carried Array needs loop state lowering".into());
            }
            ("push" | "<<", [item]) => {
                verify(m, "Array", name, implicit)?;
                let mut arena = m.expressions.borrow_mut();
                let element = arena
                    .element(&array)
                    .ok_or("unknown carried array domain")?;
                if expr::types(item) != Some(element.0) || arena.encoding(item) != element.1 {
                    return Err("Array push widens the carried element domain".into());
                }
                let next = arena.fresh(
                    Expr::StackPush {
                        stack: array,
                        item: item.clone(),
                    },
                    Types::ARRAY,
                );
                drop(arena);
                m.state.runtime_arrays.insert(id, next);
                return returning(m, receiver.clone(), destination);
            }
            ("pop", []) => {
                verify(m, "Array", name, implicit)?;
                let (element, _) = m
                    .expressions
                    .borrow()
                    .element(&array)
                    .ok_or("unknown carried array domain")?;
                let item = operation(
                    m,
                    PureOp::ArrayAt,
                    vec![array.clone(), Value::int(-1)],
                    element.union(Types::NIL),
                );
                let next = m
                    .expressions
                    .borrow_mut()
                    .fresh(Expr::StackPop { stack: array }, Types::ARRAY);
                m.state.runtime_arrays.insert(id, next);
                return returning(m, item, destination);
            }
            ("to_a" | "to_ary", []) => {
                verify(m, "Array", name, implicit)?;
                return returning(m, receiver.clone(), destination);
            }
            _ => {}
        }
    }
    send(m, &array, name, args, block, implicit, destination)?
        .ok_or_else(|| format!("runtime captured Array operation not lowered: {name}").into())
        .map(Some)
}

fn writes_collection(m: &Machine, block: &Value) -> bool {
    matches!(block, Value::Block { rid, .. } if m.records[rid].symbols.iter()
        .any(|name| matches!(name.as_str(), "[]=" | "store" | "slice!" | "delete" | "__delete" | "clear")))
}

/// A block may append to an array inside a captured hash, so inspect
/// the hash write target before considering a bare array collector.
pub(crate) fn pair_collector(m: &Machine, block: &Value) -> R<Option<u64>> {
    if writes_collection(m, block) {
        if let Some(id) = captured_collection(m, block, "Hash")? {
            return Ok(Some(id));
        }
    }
    if matches!(block, Value::Block { rid, .. } if m.records[rid].symbols.iter().any(|name| name == "<<")) {
        return captured_array(m, block);
    }
    Ok(None)
}

pub(crate) fn captured_array(m: &Machine, block: &Value) -> R<Option<u64>> {
    captured_collection(m, block, "Array")
}

// A captured destination written with the two block arguments can be
// represented before visiting an expensive predicate. Follow moves only
// up to the first store. The ordinary store and effect checks still run.
pub(crate) fn captured_pair_target(m: &Machine, block: &Value) -> R<Option<u64>> {
    captured_collection_where(m, block, "Hash", |record, pc| {
        let load = &record.instructions[pc];
        let &[base, _, _] = load.args.as_ref() else { return false; };
        // Keep uncertain targets on demand-driven discovery. In particular
        // do not pre-bind a capture also accessed through another slot use.
        if base <= 2 || record.instructions.iter().enumerate().any(|(at, ins)| {
            if at == pc || ins.op == Opcode::Enter { return false; }
            if matches!(ins.op, Opcode::GetUpvar | Opcode::SetUpvar)
                && ins.args.get(1..) == Some(&load.args[1..]) { return true; }
            let (_, writes) = crate::frame_liveness::operands(ins, record.nregs);
            writes.bit(1) || writes.bit(2)
        }) { return false; }
        let mut key = false;
        let mut value = false;
        for next in &record.instructions[pc + 1..] {
            match (&next.op, next.args.as_ref()) {
                (Opcode::Move, [dst, src]) if *dst > 2 && *dst != base => {
                    if *dst == base + 1 { key = *src == 1; }
                    if *dst == base + 2 { value = *src == 2; }
                }
                (Opcode::SetIndex, [slot]) => return *slot == base && key && value,
                _ => break,
            }
        }
        false
    })
}

fn passes_capture(record: &crate::flow::Record, pc: usize) -> bool {
    let Some(&slot) = record.instructions[pc].args.first() else { return false };
    for next in &record.instructions[pc + 1..] {
        if let (Opcode::Send | Opcode::SendSelf, [base, _, count]) = (&next.op, next.args.as_ref()) {
            return slot > *base && slot <= *base + (*count & 15);
        }
        if !matches!(next.op, Opcode::Move | Opcode::GetUpvar) || next.args.first() == Some(&slot) { break; }
    }
    false
}

/// Recognize a collector reached through a lexically forwarded block.
fn forwarded_hash_target(m: &Machine, block: &Value) -> R<Option<u64>> {
    let Value::Block { rid, frame, .. } = block else { return Ok(None) };
    let mut result = None;
    for instruction in &m.records[rid].instructions {
        if instruction.op != crate::opcode::Opcode::BlockPush || instruction.args[1] & 15 == 0 {
            continue;
        }
        let Ok(block @ Value::Block { .. }) = Machine::outer_block(&m.state, *frame, instruction.args[1]) else {
            continue;
        };
        if let Some(target) = captured_collection(m, &block, "Hash")? {
            if result.is_some_and(|previous| previous != target) {
                return Ok(None);
            }
            result = Some(target);
        }
    }
    Ok(result)
}

// A variable trip count requires loop-carried storage for this outer Hash.
// Follow the captured receiver to the first send. A preceding branch or call
// keeps the ordinary path, as does a per-iteration allocation of the receiver.
fn captured_merge_target(m: &mut Machine, block: &Value) -> R<Option<u64>> {
    // Reuse the representation retry. A later unsupported use can still
    // replay the original program without promoting the collector.
    let Some((_, counter)) = m.native_admission.borrow().hash_merge_budget.clone() else { return Ok(None) };
    let Value::Block { rid, frame, .. } = block else { return Ok(None) };
    let record = &m.records[rid];
    let mut code = record.instructions.iter();
    if !code.next().is_some_and(|ins| ins.op == Opcode::Enter) { return Ok(None); }
    let Some(load) = code.next().filter(|ins| ins.op == Opcode::GetUpvar) else { return Ok(None) };
    let [reg, outer, 0] = load.args.as_ref() else { return Ok(None) };
    let Some(value) = m.state.object(&Value::Local(*frame))?.data.get(*outer as usize) else { return Ok(None) };
    let Value::Local(id) = m.resolve(value) else { return Ok(None) };
    let object = &m.state.heap[&id];
    if object.class != "Hash" || object.kind != "Hash" || !object.ivars.is_empty()
        || object.default != Value::Nil || m.state.frozen.contains(&id) { return Ok(None); }
    for ins in code {
        if ins.op == Opcode::Send {
            let [receiver, selector, 1] = ins.args.as_ref() else { break };
            let Some(name) = record.symbols.get(*selector as usize) else { break };
            if receiver == reg && matches!(name.as_str(), "merge!" | "update")
                && captured_collection(m, block, "Hash")? == Some(id) {
                let name = name.clone();
                if verify(m, "Hash", &name, false).is_err() { break; }
                counter.set(counter.get().saturating_add(1));
                return Ok(Some(id));
            }
            break;
        }
        if !matches!(ins.op, Opcode::Move | Opcode::StringLiteral | Opcode::LoadNil | Opcode::Hash)
            || ins.args.first().is_none_or(|dest| dest <= reg) { break; }
    }
    Ok(None)
}

fn captured_collection(m: &Machine, block: &Value, kind: &str) -> R<Option<u64>> {
    captured_collection_where(m, block, kind, |_, _| true)
}

fn captured_collection_where(
    m: &Machine, block: &Value, kind: &str, select: impl Fn(&crate::flow::Record, usize) -> bool,
) -> R<Option<u64>> {
    let Value::Block { rid, frame, .. } = block else {
        return Ok(None);
    };
    let record = m.records.get(rid).ok_or("iterator block body missing")?;
    let mut candidate = None;
    for (pc, ins) in record.instructions.iter().enumerate() {
        if ins.op != Opcode::GetUpvar || !select(record, pc) {
            continue;
        }
        let mut parent = Value::Local(*frame);
        for _ in 0..ins.args[2] {
            parent = m
                .state
                .object(&parent)?
                .ivars
                .get("parent")
                .ok_or("iterator capture parent")?
                .clone();
        }
        let Some(value) = m.state.object(&parent)?.data.get(ins.args[1] as usize) else {
            continue;
        };
        let Value::Local(id) = m.resolve(value) else {
            continue;
        };
        let object = m.state.heap.get(&id).ok_or("iterator capture object")?;
        if object.kind != kind || (kind == "Array" && object.class != kind) {
            continue;
        }
        if !object.data.is_empty()
            || (kind != "Hash" && !object.pairs.is_empty())
            || object.default != Value::Nil
            || m.state.runtime_arrays.contains_key(&id)
            || m.state.frozen.contains(&id)
            || m.state.escaped_arrays.contains(&id)
            || candidate.is_some_and(|previous| previous != id)
        {
            return Ok(None);
        }
        candidate = Some(id);
    }
    Ok(candidate)
}

fn carry_array(
    m: &mut Machine,
    array: Value,
    block: &Value,
    captured: u64,
    encoding: Encoding,
    valid: bool,
) -> R<()> {
    let accumulator = m
        .expressions
        .borrow_mut()
        .fresh(Expr::StackParameter { encoding }, Types::ARRAY);
    let Value::Dynamic {
        id: accumulator_id, ..
    } = accumulator
    else {
        unreachable!("formal allocation")
    };
    let (parameter, element) = formal(m, Types::BYTES, Some(encoding), valid);
    m.state.runtime_arrays.insert(captured, accumulator);
    let result = summarize(
        m,
        block,
        vec![element],
        parameter,
        Some(captured),
        CallbackMode::Total,
    );
    m.state.runtime_arrays.remove(&captured);
    let body = result?.value;
    let mut arena = m.expressions.borrow_mut();
    let initial = arena.fresh(Expr::StackEmpty { encoding }, Types::ARRAY);
    let value = arena.fresh(
        Expr::Fold {
            array,
            initial,
            parameter,
            accumulator: accumulator_id,
            body: body.into(),
            halt_on_false: false,
            halt_on_nil: false,
        },
        Types::ARRAY,
    );
    m.state.runtime_arrays.insert(captured, value);
    Ok(())
}
