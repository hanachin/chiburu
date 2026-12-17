//! Normalize the admitted Rack response into the pinned application WIT record.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Expr, PureOp, Types},
    machine::Machine,
    reflection,
    value::Value,
    wit_values::{HeaderValue, Response, ResponseBody, ResponseHeaders},
};

fn array(m: &Machine, value: &Value) -> Option<Value> {
    match value {
        Value::Local(id) => m.state.runtime_arrays.get(id).cloned(),
        value if expr::types(value) == Some(Types::ARRAY) => Some(value.clone()),
        _ => None,
    }
}

fn hash(m: &Machine, value: &Value) -> Option<Value> {
    match value {
        Value::Local(id) => m.state.runtime_hashes.get(id).cloned(),
        value if expr::types(value).is_some_and(|types| matches!(
            types, Types::HASH | Types::QUERY_PARAMS | Types::INDIFFERENT_HASH
        )) => Some(value.clone()),
        _ => None,
    }
}

fn owner(m: &Machine, value: &Value) -> Result<String, Failure> {
    match expr::types(value) {
        Some(Types::ARRAY) => Ok("Array".into()),
        Some(Types::HASH) => Ok("Hash".into()),
        _ => Ok(m.world.owner(value, &m.state)?),
    }
}

fn guard_classes(m: &mut Machine, value: &Value, method: &str) -> Result<(), Failure> {
    if let Value::Dynamic { types, .. } = value {
        for (domain, _, class) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) {
                guard(m, class, &[method])?;
            }
        }
        Ok(())
    } else {
        let owner = owner(m, value)?;
        guard(m, &owner, &[method])
    }
}

fn guard(m: &mut Machine, owner: &str, methods: &[&str]) -> Result<(), Failure> {
    for method in methods {
        verify(m, owner, method, false)?;
    }
    Ok(())
}

fn admit_chunks(m: &mut Machine, value: &Value, joining: bool) -> Result<(), Failure> {
    let arena = m.expressions.borrow();
    let types = arena.element(value).map(|(types, _)| types)
        .or_else(|| arena.heap_regions(value)?.whole.values(Types::ARRAY))
        .ok_or("runtime response Array needs represented element types")?;
    drop(arena);
    guard_chunk_types(m, types, joining)
}

fn guard_chunk_types(m: &mut Machine, types: Types, joining: bool) -> Result<(), Failure> {
    if joining && !types.subset(Types::OPTIONAL_BYTES) {
        return Err("response header join needs source-analyzed conversions".into());
    }
    for (domain, _, class) in m.world.runtime_classes.clone().iter() {
        if types.contains(domain) {
            guard(m, class, &["is_a?"])?;
        }
    }
    guard(m, "String", &["is_a?", "bytesize", "+"])?;
    if joining && types.contains(Types::NIL) {
        guard(m, "NilClass", &["to_s"])?;
    }
    Ok(())
}

fn close_guard(m: &mut Machine, owner: &str) -> Result<(), Failure> {
    guard(m, owner, &["respond_to?"])?;
    if reflection::presence(&m.world, owner, "close")?.0
        || m.world.lookup(owner, "respond_to_missing?", true, true, false, None)?.is_some()
    {
        return Err("response body close requires effect analysis".into());
    }
    Ok(())
}

pub(crate) fn normalize(
    m: &mut Machine, value: &Value,
) -> Result<Vec<(Vec<Value>, Response)>, Failure> {
    let mut value = m.materialize(value)?;
    let mut checks = Vec::new();
    guard_classes(m, &value, "is_a?")?;
    if matches!(value, Value::Dynamic { .. }) {
        let Some(array) = checked_class(m, value, Types::ARRAY, &mut checks) else {
            return Ok(Vec::new());
        };
        value = array;
    }
    if let Some(array) = array(m, &value) {
        let Value::Dynamic { id, .. } = array else { return Ok(Vec::new()) };
        guard(m, &owner(m, &value)?, &["length", "[]"])?;
        let literal = match &m.expressions.borrow().nodes[id.0 as usize] {
            Expr::ArrayLiteral { items } => Some(items.clone()),
            _ => None,
        };
        return match literal {
            Some(items) => fields(m, &items, checks),
            None => {
                let items = runtime_tuple(m, &array, &mut checks)?;
                fields(m, &items, checks)
            }
        };
    }
    let Ok(tuple) = m.state.object(&value) else { return Ok(Vec::new()) };
    if tuple.kind != "Array" {
        return Ok(Vec::new());
    }
    let data = tuple.data.clone();
    guard(m, &owner(m, &value)?, &["length", "[]"])?;
    fields(m, &data, checks)
}

fn runtime_tuple(
    m: &Machine, array: &Value, checks: &mut Vec<Value>,
) -> Result<Vec<Value>, Failure> {
    let mut arena = m.expressions.borrow_mut();
    let whole = arena.element(array).map(|(types, _)| types)
        .or_else(|| arena.heap_regions(array)?.whole.values(Types::ARRAY))
        .ok_or("runtime response tuple needs proved element classes")?;
    let length = arena.apply(PureOp::ArrayLength, vec![array.clone()], Types::INT);
    checks.push(arena.apply(PureOp::Equal, vec![length, Value::int(3)], Types::BOOL));
    let mut fields = Vec::new();
    for index in 0..3 {
        let region = arena.heap_regions(array).and_then(|region| region.position(index));
        let types = region.as_ref().map_or(whole.union(Types::NIL), |(types, _)| *types);
        let value = arena.fresh(Expr::ResponseField {
            packed: array.clone(), index, encoding: None, literal: None,
        }, types);
        if let Some((_, region)) = region {
            arena.set_heap_regions(&value, region);
        } else {
            arena.inherit_heap_regions(array, &value);
        }
        fields.push(value);
    }
    Ok(fields)
}

fn checked_class(
    m: &Machine, value: Value, target: Types, checks: &mut Vec<Value>,
) -> Option<Value> {
    let types = expr::types(&value)?;
    if types == target {
        return Some(value);
    }
    let Value::Dynamic { id, .. } = value else { return None };
    if !types.contains(target) {
        return None;
    }
    let accepted = expr::CLASS_DOMAINS.iter().find(|(types, _, _)| *types == target)?.1;
    checks.push(m.expressions.borrow_mut().intern(
        Expr::TypeTest { value: Value::Dynamic { id, types }, accepted }, Types::BOOL,
    ));
    Some(Value::Dynamic { id, types: target })
}

fn fields(
    m: &mut Machine, data: &[Value], mut checks: Vec<Value>,
) -> Result<Vec<(Vec<Value>, Response)>, Failure> {
    let [status, headers, body] = data else { return Ok(Vec::new()) };

    // The adapter checks close in ensure even if it rejects status or headers.
    let body = m.resolve(body);
    guard_classes(m, &body, "is_a?")?;
    if let Value::Dynamic { types, .. } = &body {
        for (domain, _, class) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) {
                close_guard(m, class)?;
            }
        }
    } else {
        close_guard(m, &owner(m, &body)?)?;
    }

    let status = m.resolve(status);
    guard_classes(m, &status, "is_a?")?;
    let Some(status) = checked_class(m, status, Types::INT, &mut checks) else { return Ok(Vec::new()) };
    if matches!(&status, Value::Integer(n) if *n < 100.into() || *n > 599.into()) {
        return Ok(Vec::new());
    }
    guard(m, "Integer", &[">=", "<="])?;
    let headers = m.materialize(headers)?;
    guard_classes(m, &headers, "is_a?")?;
    let body = m.materialize(&body)?;
    let hashes = [Types::HASH, Types::QUERY_PARAMS, Types::INDIFFERENT_HASH];
    let bodies = [Types::ARRAY, Types::HASH, Types::QUERY_PARAMS, Types::INDIFFERENT_HASH];
    if let Value::Dynamic { types, .. } = &body {
        for (domain, _, class) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) && !bodies.contains(&domain) {
                if reflection::presence(&m.world, class, "each")?.0 {
                    return Err("response body each requires effect analysis".into());
                }
                guard(m, class, &["method_missing"])?;
            }
        }
    }
    let mut responses = Vec::new();
    for (header, header_checks) in collection_fields(m, &headers, &hashes, &checks) {
        let header_class = owner(m, &header)?;
        let Some(headers) = headers_output(m, &header, &header_class)? else { continue };
        for (body, checks) in collection_fields(m, &body, &bodies, &header_checks) {
            let body_class = owner(m, &body)?;
            let Some(body) = body_output(m, &body, &body_class)? else { continue };
            responses.push((checks, Response { status: status.clone(), headers: headers.clone(), body }));
        }
    }
    Ok(responses)
}

fn collection_fields(
    m: &Machine, value: &Value, allowed: &[Types], checks: &[Value],
) -> Vec<(Value, Vec<Value>)> {
    if !matches!(value, Value::Dynamic { .. }) {
        return vec![(value.clone(), checks.to_vec())];
    }
    allowed.iter().filter_map(|&domain| {
        let mut checks = checks.to_vec();
        checked_class(m, value.clone(), domain, &mut checks).map(|value| (value, checks))
    }).collect()
}

fn body_output(m: &mut Machine, body: &Value, owner: &str) -> Result<Option<ResponseBody>, Failure> {
    if let Some(array) = array(m, body) {
        guard(m, owner, &["each"])?;
        admit_chunks(m, &array, false)?;
        return Ok(Some(ResponseBody::Array(array)));
    }
    if let Some(hash) = hash(m, body) {
        guard(m, owner, &["each"])?;
        guard(m, "Array", &["is_a?"])?;
        return Ok(Some(ResponseBody::EmptyHash(hash)));
    }
    match m.state.object(body) {
        Ok(object) if object.kind == "Array" => {
            let data = object.data.clone();
            guard(m, owner, &["each", "is_a?"])?;
            let mut chunks = Vec::with_capacity(data.len());
            for value in data {
                let value = m.materialize(&value)?;
                let types = expr::types(&value);
                guard_classes(m, &value, "is_a?")?;
                if !types.is_some_and(|types| types.contains(Types::BYTES)) {
                    return Ok(None);
                }
                chunks.push(value);
            }
            guard(m, "String", &["bytesize", "+"])?;
            Ok(Some(ResponseBody::Chunks(chunks)))
        }
        Ok(object) if object.kind == "Hash" => {
            let empty = object.pairs.is_empty();
            guard(m, owner, &["each"])?;
            guard(m, "Array", &["is_a?"])?;
            Ok(empty.then(|| ResponseBody::Chunks(vec![])))
        }
        _ if reflection::presence(&m.world, owner, "each")?.0 => {
            Err("response body each requires effect analysis".into())
        }
        _ => {
            guard(m, owner, &["method_missing"])?;
            Ok(None)
        }
    }
}

fn headers_output(m: &mut Machine, headers: &Value, owner: &str) -> Result<Option<ResponseHeaders>, Failure> {
    if let Some(hash) = hash(m, headers) {
        if !m.world.ancestors(owner)?.iter().any(|class| class == "Hash") {
            return Ok(None);
        }
        let domain = crate::runtime_hashes::value_domain(&m.expressions.borrow(), &hash);
        let joins = domain.contains(Types::ARRAY);
        if joins {
            if m.world.repeated_header_fields {
                guard_repeated_values(m, "Array")?;
            } else {
                guard(m, "Array", &["is_a?", "join"])?;
            }
            let chunks = m.expressions.borrow().heap_regions(&hash)
                .and_then(|region| region.whole.next().values(Types::ARRAY));
            guard_chunk_types(m, chunks.unwrap_or(Types::OPTIONAL_BYTES), !m.world.repeated_header_fields)?;
        }
        for (types, _, class) in m.world.runtime_classes.clone().iter() {
            if domain.contains(types) {
                guard(m, class, &["is_a?"])?;
            }
        }
        guard(m, owner, &["each"])?;
        for class in ["String", "NilClass"] {
            guard(m, class, &["is_a?"])?;
        }
        return Ok(Some(if joins && m.world.repeated_header_fields {
            ResponseHeaders::RepeatedHash(hash)
        } else { ResponseHeaders::Hash { hash, joins } }));
    }
    let Ok(object) = m.state.object(headers) else { return Ok(None) };
    if object.kind != "Hash" {
        return Ok(None);
    }
    let pairs = object.pairs.clone();
    guard(m, owner, &["each"])?;
    let mut fields = Vec::with_capacity(pairs.len());
    for (name, value) in pairs {
        let name = m.materialize(&name)?;
        guard_classes(m, &name, "is_a?")?;
        if !expr::types(&name).is_some_and(|types| types.contains(Types::BYTES)) {
            return Ok(None);
        }
        let value = m.materialize(&value)?;
        if m.world.repeated_header_fields {
            if !append_fields(m, &mut fields, name, value)? { return Ok(None); }
            continue;
        }
        let Some(value) = header_value(m, value)? else { return Ok(None) };
        fields.push((name, value));
    }
    Ok(Some(ResponseHeaders::Fields(fields)))
}

fn guard_repeated_values(m: &mut Machine, owner: &str) -> Result<(), Failure> {
    guard(m, owner, &["is_a?", "length", "[]"])
}

fn append_fields(m: &mut Machine, fields: &mut Vec<(Value, HeaderValue)>, name: Value, value: Value)
    -> Result<bool, Failure>
{
    guard_classes(m, &value, "is_a?")?;
    if let Some(array) = array(m, &value) {
        let class = owner(m, &value)?;
        guard_repeated_values(m, &class)?;
        admit_chunks(m, &array, false)?;
        fields.push((name, HeaderValue::Repeated(array)));
    } else if let Some(data) = m.state.object(&value).ok().filter(|o| o.kind == "Array").map(|o| o.data.clone()) {
        let class = owner(m, &value)?;
        guard_repeated_values(m, &class)?;
        // An empty list emits no wire field. The Ruby adapter still checks its name.
        if data.is_empty() && expr::types(&name) != Some(Types::BYTES) { return Ok(false); }
        for part in data {
            let item = m.materialize(&part)?;
            if !string_projection(m, &item, true)? { return Ok(false); }
            fields.push((name.clone(), HeaderValue::String(item)));
        }
    } else if expr::types(&value).is_some_and(|t| t.contains(Types::ARRAY)) {
        guard_repeated_values(m, "Array")?;
        admit_chunks(m, &value, false)?;
        fields.push((name, HeaderValue::Repeated(value)));
    } else if expr::types(&value).is_some_and(|t| t.contains(Types::BYTES)) {
        fields.push((name, HeaderValue::String(value)));
    } else {
        return Ok(false);
    }
    Ok(true)
}

fn string_projection(m: &mut Machine, value: &Value, allow_nil: bool) -> Result<bool, Failure> {
    let types = expr::types(value);
    if allow_nil && types == Some(Types::OPTIONAL_BYTES) {
        guard(m, "String", &["is_a?"])?;
        guard(m, "NilClass", &["is_a?"])?;
        return Ok(true);
    }
    guard_classes(m, value, "is_a?")?;
    Ok(types == Some(Types::BYTES))
}

fn header_value(m: &mut Machine, value: Value) -> Result<Option<HeaderValue>, Failure> {
    if expr::types(&value).is_some_and(|types| types != Types::ARRAY && types.contains(Types::ARRAY)) {
        guard_classes(m, &value, "is_a?")?;
        guard(m, "Array", &["join"])?;
        admit_chunks(m, &value, true)?;
        return Ok(Some(HeaderValue::StringOrArray(value)));
    }
    if let Some(array) = array(m, &value) {
        let owner = owner(m, &value)?;
        guard(m, &owner, &["is_a?", "join"])?;
        admit_chunks(m, &array, true)?;
        return Ok(Some(HeaderValue::JoinArray(array)));
    }
    if let Ok(object) = m.state.object(&value) {
        if object.kind == "Array" {
            let data = object.data.clone();
            let owner = owner(m, &value)?;
            guard(m, &owner, &["is_a?", "join"])?;
            guard(m, "String", &["+"])?;
            let mut items = Vec::with_capacity(data.len());
            for item in data {
                let item = m.materialize(&item)?;
                if item != Value::Nil && !string_projection(m, &item, true)? {
                    return Err("response header join needs source-analyzed conversions".into());
                }
                if expr::types(&item).is_some_and(|types| types.contains(Types::NIL)) {
                    guard(m, "NilClass", &["to_s"])?;
                }
                items.push(item);
            }
            let mut arena = m.expressions.borrow_mut();
            let joined = if items.iter().all(|item| matches!(item, Value::Nil)
                || expr::types(item) == Some(Types::BYTES))
            {
                let pieces = items.iter().map(|item| {
                    if *item == Value::Nil { Value::text("") } else { item.clone() }
                }).collect();
                crate::string_join::build(&mut arena, pieces, &Value::text("\n")).ok()
            } else {
                None
            };
            return Ok(Some(match joined {
                Some(value) => HeaderValue::String(value),
                None => HeaderValue::JoinArray(arena.intern(Expr::ArrayLiteral { items }, Types::ARRAY)),
            }));
        }
    }
    guard_classes(m, &value, "is_a?")?;
    Ok(expr::types(&value).is_some_and(|types| types.contains(Types::BYTES))
        .then_some(HeaderValue::String(value)))
}
