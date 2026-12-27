//! Specialize the legacy recursive join and inspect paths to known layouts.
use crate::{
    builtins::Failure,
    collection_equality::known_kind,
    dynamic::verify,
    expr::{self, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

/// Capture the text at the call, before a later write can change a nested
/// element. Only use the recursive formatter for verified core methods.
pub(crate) fn runtime(
    m: &mut Machine, owner: &str, name: &str, receiver: &Value,
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    use crate::{expr::Expr, runtime_hashes::Action};
    verify(m, owner, name, implicit)?;
    let represented = crate::json_host::VALUES.union(crate::runtime_hashes::NATIVE_COLLECTION_VALUE);
    let mut contents = represented;
    if let Some(regions) = m.expressions.borrow().heap_regions(receiver) {
        contents = Types(0);
        for layer in regions.whole.levels.iter().chain([&regions.whole.deeper]) {
            contents = contents.union(Types(layer.arrays | layer.hashes)).union(layer.hash_key_types());
        }
    }
    if !contents.subset(represented) {
        return Err("collection inspection needs represented elements".into());
    }
    for (domain, _, class) in m.world.runtime_classes.clone().iter() {
        if contents.contains(domain) && m.world.classes.contains_key(class) {
            verify(m, class, "inspect", false)?;
        }
    }
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let result = arena.fresh(Expr::HashReadSlot {
        event, types: Types::BYTES, encoding: None, environment_string: false, owned_string: true,
    }, Types::BYTES);
    drop(arena);
    crate::arrays::returning(m, result, destination)?;
    Ok(Some(Step::IteratorHash(Action::InspectCollection { event, value: receiver.clone() })))
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let separator = match (owner, name, args) {
        ("Array", "join", [] | [Value::Nil]) => Some(Value::text("")),
        ("Array", "join", [value]) if expr::types(value) == Some(Types::BYTES) => Some(value.clone()),
        ("Array" | "Hash", "inspect" | "to_s", []) => None,
        _ => return Ok(None),
    };
    if known_kind(m, receiver)? != Some(owner) {
        return Ok(None);
    }
    verify(m, owner, name, implicit)?;
    verify(m, "String", "+", false)?;
    let mut formatter = Formatter { path: Vec::new(), pieces: Vec::new(), remaining: 4096 };
    formatter.render(m, receiver, separator.as_ref())?;
    crate::string_join::checked(m, formatter.pieces, &Value::text(""), destination)
}

pub(crate) fn known_inspection(m: &mut Machine, value: &Value) -> Result<Value, Failure> {
    let mut formatter = Formatter { path: Vec::new(), pieces: Vec::new(), remaining: 4096 };
    formatter.render(m, value, None)?;
    let mut arena = m.expressions.borrow_mut();
    formatter.pieces.into_iter()
        .reduce(|left, right| arena.apply(PureOp::Concat, vec![left, right], Types::BYTES))
        .ok_or_else(|| "missing inspection text".into())
}

pub(crate) fn class_inspect_text(m: &Machine, class: &str) -> Result<Option<String>, Failure> {
    if let Some(label) = crate::namespaces::class_text(&m.world, class, true) {
        return Ok(Some(label));
    }
    let Some(attached) = m.world.request_singletons.get(class) else { return Ok(None); };
    let label = match attached {
        Value::Class(name) => crate::namespaces::class_text(&m.world, name, true),
        _ => default_object_text(m, attached)?,
    };
    Ok(label.map(|label| format!("#<Class:{label}>")))
}

pub(crate) fn default_inspect(m: &Machine, value: &Value) -> Result<Option<Value>, Failure> {
    Ok(default_object_text(m, value)?.map(|text| {
        m.expressions.borrow_mut().fresh_copy(Value::text(&text))
    }))
}

fn default_object_text(m: &Machine, value: &Value) -> Result<Option<String>, Failure> {
    if let Value::Local(id) = value {
        let object = m.state.object(value)?;
        if object.kind != "Instance" || object.ivars.keys().any(|name| name.starts_with('@')) {
            return Ok(None);
        }
        return Ok(crate::namespaces::class_text(&m.world, &object.class, true)
            .map(|class| format!("#<{class}:0x{id:x}>")));
    }
    Ok(match value {
        Value::Integer(_) | Value::Float(_) | Value::Symbol(_) | Value::Bool(_) | Value::Nil => {
            Some(format!("#<{}>", value.class()))
        }
        _ => None,
    })
}

struct Formatter {
    path: Vec<Value>,
    pieces: Vec<Value>,
    remaining: usize,
}

impl Formatter {
    fn render(&mut self, m: &mut Machine, value: &Value, join: Option<&Value>) -> Result<(), Failure> {
        self.remaining = self.remaining.checked_sub(1).ok_or("collection text exceeds static budget")?;
        if self.path.len() >= 256 {
            return Err("collection text nesting exceeds static budget".into());
        }
        let value = m.materialize(value)?;
        let Some(kind) = known_kind(m, &value)? else {
            self.pieces.push(scalar(m, &value, join.is_some())?);
            return Ok(());
        };
        if m.world.owner(&value, &m.state)? != kind {
            return Err("collection text needs canonical nested layouts".into());
        }
        let selector = if join.is_some() && kind == "Array" { "join" } else { "inspect" };
        verify(m, kind, selector, false)?;
        if self.path.contains(&value) {
            if selector == "join" {
                return Err(crate::array_core::error("ArgumentError", "recursive array join"));
            }
            self.pieces.push(Value::text(if kind == "Array" { "[...]" } else { "{...}" }));
            return Ok(());
        }
        self.path.push(value.clone());
        let object = m.state.object(&value)?;
        if kind == "Array" {
            let children = object.data.clone();
            if join.is_none() { self.pieces.push(Value::text("[")); }
            for (index, child) in children.iter().enumerate() {
                if index != 0 { self.pieces.push(join.cloned().unwrap_or_else(|| Value::text(", "))); }
                self.render(m, child, join)?;
            }
            if join.is_none() { self.pieces.push(Value::text("]")); }
        } else {
            let entries = object.pairs.clone();
            self.pieces.push(Value::text("{"));
            for (index, (key, value)) in entries.iter().enumerate() {
                if index != 0 { self.pieces.push(Value::text(", ")); }
                if let Value::Symbol(name) = key {
                    self.pieces.push(Value::text(name));
                    self.pieces.push(Value::text(": "));
                } else {
                    self.render(m, key, None)?;
                    self.pieces.push(Value::text(" => "));
                }
                self.render(m, value, None)?;
            }
            self.pieces.push(Value::text("}"));
        }
        self.path.pop();
        Ok(())
    }
}

fn scalar(m: &mut Machine, value: &Value, join: bool) -> Result<Value, Failure> {
    let owner = m.world.owner(value, &m.state)?;
    let selector = if join { "to_s" } else { "inspect" };
    if join && expr::types(value) == Some(Types::BYTES) {
        return Ok(value.clone());
    }
    if join {
        for name in ["to_str", "to_ary"] {
            if crate::reflection::presence(&m.world, &owner, name)?.0 {
                return Err("Array join needs analyzed element conversion".into());
            }
        }
    }
    verify(m, &owner, selector, false)?;
    match value {
        Value::Nil => Ok(Value::text(if join { "" } else { "nil" })),
        Value::Bool(value) => Ok(Value::text(if *value { "true" } else { "false" })),
        Value::Symbol(name) if join => Ok(Value::text(name)),
        Value::Symbol(name) if name.is_ascii() && crate::class_objects::identifier(name) =>
            Ok(Value::text(&format!(":{name}"))),
        Value::Integer(value) => Ok(Value::text(&value.to_string())),
        Value::Float(bits) => Ok(Value::text(&crate::float_text::format(f64::from_bits(*bits)))),
        Value::Dynamic { types: Types::INT, .. } => {
            let exact = crate::decimal_integer::bounded(&mut m.expressions.borrow_mut(), value)
                .unwrap_or_else(|| value.clone());
            if !m.expressions.borrow().integer_interval(&exact, 64).is_some_and(|(min, max)| {
                min >= crate::integer_limits::MINIMUM && max <= crate::integer_limits::MAXIMUM
            }) {
                return Err("Array text needs a represented Integer".into());
            }
            Ok(m.expressions.borrow_mut().apply(PureOp::ToString, vec![exact], Types::BYTES))
        }
        _ => crate::dynamic::send(m, value, selector, &[], false)?
            .filter(|value| expr::types(value) == Some(Types::BYTES))
            .ok_or_else(|| "collection text needs analyzed scalar rendering".into()),
    }
}

pub(crate) fn known_scalar_display(m: &mut Machine, value: &Value) -> Result<Option<String>, Failure> {
    let supported = matches!(value, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_))
        || matches!(value, Value::Symbol(name) if name.is_ascii() && crate::class_objects::identifier(name))
        || m.expressions.borrow().literal_bytes(value).is_some();
    if !supported { return Ok(None); }
    let rendered = scalar(m, value, true)?;
    Ok(m.expressions.borrow().literal_bytes(&rendered).and_then(|bytes| String::from_utf8(bytes).ok()))
}
