//! Lower equality of collections with known layout to comparisons of their values.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    machine::Machine,
    value::Value,
};
use num_traits::ToPrimitive;
use std::collections::{HashMap, HashSet};

pub(crate) fn known_kind(m: &Machine, value: &Value) -> Result<Option<&'static str>, Failure> {
    let kind = match value {
        Value::Local(id) if !m.state.runtime_arrays.contains_key(id)
            && !m.state.runtime_hashes.contains_key(id) => m.state.object(value)?.kind.as_str(),
        _ => return Ok(None),
    };
    Ok(match kind {
        "Array" => Some("Array"),
        "Hash" => Some("Hash"),
        _ => None,
    })
}

pub(crate) fn known(
    m: &mut Machine, receiver: &Value, other: &Value, selector: &str,
) -> Result<Value, Failure> {
    Comparison { active: HashSet::new(), remaining: 8192, selector }
        .compare(m, receiver, other, true)
}

pub(crate) fn known_subset(
    m: &mut Machine, left: &Value, right: &Value, strict: bool,
) -> Result<Value, Failure> {
    let size_l = m.state.object(left)?.pairs.len();
    let size_r = m.state.object(right)?.pairs.len();
    if size_l > size_r || strict && size_l == size_r {
        return Ok(Value::Bool(false));
    }
    Comparison { active: HashSet::new(), remaining: 8192, selector: "==" }
        .hash_entries(m, left, right, true)
}

/// Follow the earlier Array WAT helper's identity, length and element checks
/// with the current compiler's scalar array layouts.
pub(crate) fn residual_array(
    m: &mut Machine, left: &Value, right: &Value, selector: &str, implicit: bool,
) -> Result<Option<Value>, Failure> {
    let dynamic_array = |value: &Value| expr::types(value) == Some(Types::ARRAY);
    if !dynamic_array(left) && !dynamic_array(right) {
        return Ok(None);
    }
    for item in [left, right] {
        if !dynamic_array(item) && (known_kind(m, item)? != Some("Array")
            || m.state.object(item)?.class != "Array")
        {
            return Ok(None);
        }
        if crate::runtime_hashes::shared_array(m, item).is_some() {
            return Ok(None);
        }
    }
    let left = crate::arrays::scalar_array(m, left)?;
    let right = crate::arrays::scalar_array(m, right)?;
    let elements = m.expressions.borrow().element(&left)
        .zip(m.expressions.borrow().element(&right));
    let Some(((left_types, _), (right_types, _))) = elements else { return Ok(None); };
    if !left_types.union(right_types).subset(Types(15).union(Types::SYMBOL)) {
        return Ok(None);
    }
    verify(m, "Array", selector, implicit)?;
    let element_selector = if selector == "!=" { "==" } else { selector };
    if selector == "!=" { verify(m, "Array", element_selector, false)?; }
    for (domain, _, owner) in m.world.runtime_classes.clone().iter() {
        if left_types.contains(domain) {
            verify(m, owner, element_selector, false)?;
        }
    }
    let mut arena = m.expressions.borrow_mut();
    let equal = arena.apply(PureOp::ArrayEqual, vec![left, right], Types::BOOL);
    Ok(Some(if selector == "!=" {
        arena.apply(PureOp::Not, vec![equal], Types::BOOL)
    } else {
        equal
    }))
}

/// A shared Array can change after this send. Snapshot the comparison result
/// here while both sets of elements still have their values at the call.
pub(crate) fn shared_send(
    m: &mut Machine, left: &Value, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<crate::machine::Step>, Failure> {
    let [right] = args else { return Ok(None); };
    if ![left, right].iter().any(|v| crate::runtime_hashes::shared_array(m, v).is_some()) {
        return Ok(None);
    }
    let mut operands = Vec::new();
    for item in [left, right] {
        let value = if let Some(shared) = crate::runtime_hashes::shared_array(m, item) {
            if !m.state.array_contents.is_empty() {
                crate::array_contents::check_access(m, &shared)?;
            }
            shared
        } else if expr::types(item) == Some(Types::ARRAY) ||
            m.state.object(item).is_ok_and(|o| o.class == "Array" && o.kind == "Array") {
            crate::arrays::scalar_array(m, item)?
        } else { return Ok(None); };
        let types = crate::runtime_hashes::array_domain(m, &value);
        // Symbols use the same payload comparison as strings with a
        // distinct storage tag. Check the element methods below as usual.
        if !types.subset(Types(15).union(Types::SYMBOL)) { return Ok(None); }
        if operands.is_empty() {
            let selector = if name == "!=" { "==" } else { name };
            verify(m, "Array", selector, implicit && selector == name)?;
            for (domain, _, owner) in m.world.runtime_classes.clone().iter() {
                if types.contains(domain) { verify(m, owner, selector, false)?; }
            }
        }
        operands.push(value);
    }
    verify(m, "Array", name, implicit)?;
    let mut arena = m.expressions.borrow_mut();
    // The same pair may be compared again after either Array changes.
    let result = arena.apply(PureOp::SharedArrayEqual { invert: name == "!=" }, operands, Types::BOOL);
    drop(arena);
    let (value, action) = crate::predicate_values::snapshot(m, result)?;
    crate::arrays::returning_with_action(m, value, destination, Some(action))
}

struct Comparison<'a> {
    active: HashSet<(u64, u64)>,
    remaining: usize,
    selector: &'a str,
}

impl Comparison<'_> {
    fn compare(&mut self, m: &mut Machine, left: &Value, right: &Value, ordered: bool) -> Result<Value, Failure> {
        self.remaining = self.remaining.checked_sub(1)
            .ok_or(Failure::Budget("collection equality exceeds comparison budget".into()))?;
        let left = m.materialize(left)?;
        let right = m.materialize(right)?;
        if matches!(left, Value::Local(_)) {
            if left == right {
                return Ok(Value::Bool(true));
            }
            if let Some(call) = crate::hash_keys::comparison_call(m, &left, self.selector, vec![right.clone()])? {
                if !ordered {
                    return Err("collection comparison needs ordered conditional callbacks".into());
                }
                let result = m.known_callback(call)?;
                let truth = m.resolve(&result).truth_known().ok_or("collection comparison needs known truthiness")?;
                return Ok(Value::Bool(truth));
            }
            if m.state.object(&left).is_ok_and(|object| object.kind == "Instance") {
                let owner = m.world.owner(&left, &m.state)?;
                verify(m, &owner, self.selector, false)?;
                return Ok(Value::Bool(false));
            }
        }
        if let Some(class) = crate::struct_values::class(m, &left)? {
            if left == right { return Ok(Value::Bool(true)); }
            let owner = m.world.owner(&left, &m.state)?;
            verify(m, &owner, self.selector, false)?;
            if matches!(right, Value::Dynamic { .. } | Value::Pointer { .. }) {
                return Err("Struct comparison needs known operand classes".into());
            }
            if crate::struct_values::class(m, &right)?.as_ref() != Some(&class) {
                return Ok(Value::Bool(false));
            }
            let a = crate::struct_values::storage(m, &left)?;
            let b = crate::struct_values::storage(m, &right)?;
            let pair = (a.local()?, b.local()?);
            if self.active.len() >= 128 { return Err("Struct comparison exceeds nesting budget".into()); }
            if !self.active.insert(pair) { return Ok(Value::Bool(true)); }
            let result = self.contents(m, &a, &b, "Array", ordered);
            self.active.remove(&pair);
            return result;
        }
        let range = |value: &Value| m.state.object(value).is_ok_and(|object|
            object.class == "Range" && object.kind == "Range" && object.data.len() == 3);
        let (left_range, right_range) = (range(&left), range(&right));
        if left_range {
            verify(m, "Range", self.selector, false)?;
            if !right_range {
                let owner = m.world.owner(&right, &m.state)?;
                if m.world.ancestors(&owner)?.iter().any(|ancestor| ancestor == "Range")
                    || matches!(right, Value::Pointer { .. })
                    || matches!(right, Value::Dynamic { types, .. } if types.0 == 0 || !types.subset(Types(15)))
                {
                    return Err("Range comparison needs represented endpoints".into());
                }
                return Ok(Value::Bool(false));
            }
            let pair = (left.local()?, right.local()?);
            if !self.active.insert(pair) || self.active.len() > 128 {
                return Err("recursive Range endpoints need a Ruby comparison".into());
            }
            let result = self.contents(m, &left, &right, "Range", ordered);
            self.active.remove(&pair);
            return result;
        }
        if right_range && (matches!(left, Value::Nil | Value::Bool(_) | Value::Symbol(_)
            | Value::Integer(_) | Value::Float(_) | Value::Class(_) | Value::Bytes(_))
            || expr::types(&left) == Some(Types::BYTES))
        {
            let owner = m.world.owner(&left, &m.state)?;
            verify(m, &owner, self.selector, false)?;
            return Ok(Value::Bool(false));
        }
        if let Some(result) = residual_array(m, &left, &right, self.selector, false)? {
            return Ok(result);
        }
        if let Some(kind) = known_kind(m, &left)? {
            let owner = m.world.owner(&left, &m.state)?;
            verify(m, &owner, self.selector, false)?;
            if left == right {
                return Ok(Value::Bool(true));
            }
            if known_kind(m, &right)? != Some(kind) {
                if represented(m, &right, kind) {
                    return Err("runtime collection equality requires element comparison".into());
                }
                return non_collection(m, kind, &right).map(Value::Bool);
            }
            let pair = (left.local()?, right.local()?);
            if self.active.len() >= 128 {
                return Err(Failure::Budget("collection equality exceeds nesting budget".into()));
            }
            // A back edge closes only this pair. The outer comparison still
            // checks every other member, including those after the cycle.
            if !self.active.insert(pair) {
                return Ok(Value::Bool(true));
            }
            let result = self.contents(m, &left, &right, kind, ordered);
            self.active.remove(&pair);
            return result;
        }
        scalar(m, &left, &right, self.selector)
    }

    fn contents(&mut self, m: &mut Machine, left: &Value, right: &Value, kind: &str, ordered: bool) -> Result<Value, Failure> {
        let left_object = m.state.object(left)?;
        let right_object = m.state.object(right)?;
        if kind == "Hash" {
            if left_object.pairs.len() != right_object.pairs.len() {
                return Ok(Value::Bool(false));
            }
            return self.hash_entries(m, left, right, ordered);
        }
        if left_object.data.len() != right_object.data.len() {
            return Ok(Value::Bool(false));
        }
        let left_items = left_object.data.clone();
        let right_items = right_object.data.clone();
        let mut result = Value::Bool(true);
        for (left_item, right_item) in left_items.iter().zip(&right_items) {
            let equal = self.compare(m, left_item, right_item, ordered && result == Value::Bool(true))?;
            if m.state.object(left)?.data != left_items || m.state.object(right)?.data != right_items {
                return Err("Array equality changed an active comparison input".into());
            }
            if equal == Value::Bool(false) {
                return Ok(equal);
            }
            result = conjunction(m, result, equal)?;
        }
        Ok(result)
    }

    fn hash_entries(&mut self, m: &mut Machine, left: &Value, right: &Value, ordered: bool) -> Result<Value, Failure> {
        let mut result = Value::Bool(true);
        let left_object = m.state.object(left)?.clone();
        let right_object = m.state.object(right)?.clone();
        if crate::hash_keys::custom(&left_object) || crate::hash_keys::custom(&right_object) {
            for (key, value) in &left_object.pairs {
                if !ordered || result != Value::Bool(true) {
                    return Err("Hash comparison needs ordered conditional callbacks".into());
                }
                let pos = crate::hash_keys::find(m, right, key)?;
                crate::hash_keys::table_guard(m, left, &left_object)?;
                let Some(pos) = pos else { return Ok(Value::Bool(false)) };
                let other = m.state.object(right)?.pairs[pos].1.clone();
                let equal = self.compare(m, value, &other, true)?;
                if equal == Value::Bool(false) { return Ok(equal); }
                crate::hash_keys::table_guard(m, left, &left_object)?;
                result = conjunction(m, result, equal)?;
            }
            return Ok(result);
        }
        let left = m.state.object(left)?;
        let right = m.state.object(right)?;
        let pairs = left.pairs.clone();
        let mut values = HashMap::with_capacity(right.pairs.len());
        for (key, value) in right.pairs.clone() {
            let (_, key, _) = crate::hash_constructor::checked_key(m, &key)?;
            if values.insert(key, value).is_some() {
                return Err("Hash comparison needs distinct modeled keys".into());
            }
        }
        for (key, value) in pairs {
            let (_, key, _) = crate::hash_constructor::checked_key(m, &key)?;
            let Some(other) = values.remove(&key) else { return Ok(Value::Bool(false)); };
            let equal = self.compare(m, &value, &other, ordered && result == Value::Bool(true))?;
            if equal == Value::Bool(false) { return Ok(equal); }
            result = conjunction(m, result, equal)?;
        }
        Ok(result)
    }
}

fn conjunction(m: &Machine, left: Value, right: Value) -> Result<Value, Failure> {
    Ok(m.expressions.borrow_mut().select(left, right, Value::Bool(false))?)
}

fn represented(m: &Machine, value: &Value, kind: &str) -> bool {
    match value {
        Value::Local(id) => m.state.runtime_arrays.contains_key(id) || m.state.runtime_hashes.contains_key(id),
        Value::Saved(id) => m.world.objects[id]["kind"] == kind,
        Value::Environment | Value::Pointer { .. } => true,
        Value::Dynamic { types, .. } => !types.subset(Types(15)),
        _ => false,
    }
}

fn scalar(m: &mut Machine, left: &Value, right: &Value, selector: &str) -> Result<Value, Failure> {
    if matches!(left, Value::Block { .. }) && matches!(right, Value::Block { .. }) {
        let owner = m.world.owner(left, &m.state)?;
        verify(m, &owner, selector, false)?;
        return Ok(Value::Bool(crate::proc_support::same_body_environment(left, right)));
    }
    let scalar = |value: &Value| match value {
        Value::Symbol(_) | Value::Float(_) | Value::Class(_) => true,
        _ => expr::types(value).is_some_and(|types| types.subset(Types(15))),
    };
    if !scalar(left) || !scalar(right) {
        return Err("collection equality needs a checked element comparison".into());
    }
    if let Value::Dynamic { types, .. } = left {
        for (domain, _, owner) in m.world.runtime_classes.clone().iter() {
            if types.contains(domain) {
                verify(m, owner, selector, false)?;
            }
        }
    } else {
        let owner = m.world.owner(left, &m.state)?;
        verify(m, &owner, selector, false)?;
    }
    if let (Some(left_types), Some(right_types)) = (expr::types(left), expr::types(right)) {
        if !left_types.contains(right_types) {
            return Ok(Value::Bool(false));
        }
        if left_types.contains(Types::BYTES) && right_types.contains(Types::BYTES) {
            if let (Some((a, a_mode)), Some((b, b_mode))) = {
                let arena = m.expressions.borrow();
                (arena.literal_content(left), arena.literal_content(right))
            } {
                return Ok(Value::Bool(a == b && (a.is_ascii() || a_mode == b_mode)));
            }
            if !crate::branch_facts::compatible_strings(m, left, right) {
                return Err("collection equality needs compatible String encodings".into());
            }
        }
        return Ok(m.expressions.borrow_mut().apply(PureOp::Equal, vec![left.clone(), right.clone()], Types::BOOL));
    }
    let equal = match (left, right) {
        (Value::Float(a), Value::Float(b)) => f64::from_bits(*a) == f64::from_bits(*b),
        (Value::Integer(n), Value::Float(bits)) | (Value::Float(bits), Value::Integer(n))
            if selector == "==" => n.to_f64().is_some_and(|n| n == f64::from_bits(*bits)),
        (Value::Dynamic { types, .. }, Value::Float(_)) | (Value::Float(_), Value::Dynamic { types, .. })
            if selector == "==" && types.contains(Types::INT) => {
                return Err("collection equality needs dynamic numeric comparison".into());
            }
        _ => left == right,
    };
    Ok(Value::Bool(equal))
}

/// A non-collection operand may still choose comparison through Ruby's conversion marker.
pub(crate) fn non_collection(m: &Machine, kind: &str, other: &Value) -> Result<bool, Failure> {
    let marker = if kind == "Hash" { "to_hash" } else { "to_ary" };
    let owner = m.world.owner(other, &m.state)?;
    if crate::reflection::presence(&m.world, &owner, marker)?.0 {
        return Err("collection equality needs the other operand's comparison".into());
    }
    Ok(false)
}

pub(crate) fn class_object(m: &Machine, value: &Value) -> bool {
    matches!(value, Value::Class(_))
        || matches!(value, Value::Saved(id) if m.world.objects.get(id)
            .is_some_and(|object| object["kind"] == "ClassRef"))
}
