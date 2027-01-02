//! Messages from the baseline-checked missing method dispatcher.
use crate::{builtins::Failure, dynamic::verify, expr::Types, machine::Machine, value::Value};
use std::rc::Rc;

pub(crate) fn missing<T>(
    m: &mut Machine,
    receiver: Value,
    owner: &str,
    selector: &str,
) -> Result<T, Failure> {
    if crate::reflection::presence(&m.world, owner, selector)?.0 {
        return Err(format!(
            "missing-method message requires proved absent method: {owner}#{selector}"
        )
        .into());
    }
    verify(m, owner, "method_missing", true)?;
    missing_default(m, receiver, owner, selector)
}

pub(crate) fn missing_default<T>(
    m: &mut Machine, receiver: Value, owner: &str, selector: &str,
) -> Result<T, Failure> {
    if let Some(feature) = m.world.snapshot["extension_methods"][owner][selector].as_str() {
        return Err(format!("no Wasm implementation for {owner}#{selector} from {feature}").into());
    }
    verify(m, "Kernel", "method_missing", true)?;
    if m.contracts.is_some() {
        let class = m.world.constant("Object", "NoMethodError", false)?
            .ok_or("NoMethodError constant missing")?;
        if m.world.decode(&class)? != Value::Class("NoMethodError".into()) {
            return Err("NoMethodError constant rebound".into());
        }
    }
    // Preserve the existing residual scalar error strings used by the
    // String adapters; named receivers use the mruby class diagnostic.
    let description = match &receiver {
        Value::Nil => Some("nil".into()),
        Value::Bool(value) => Some(value.to_string()),
        _ => receiver_type(m, &receiver, owner),
    };
    let message = match description {
        Some(description) => {
            Value::text(&format!("undefined method '{selector}' for {description}"))
        }
        None => Value::Pointer {
            id: Box::new(Value::Record(
                "missing_method_message".into(),
                Rc::new(vec![receiver, Value::text(selector)]),
            )),
            domain: Some("class:String".into()),
        },
    };
    Err(error("NoMethodError", message))
}

pub(crate) fn missing_super(
    m: &mut Machine, receiver: &Value, owner: &str, selector: &str, args: Vec<Value>,
) -> Result<crate::machine::Step, Failure> {
    verify(m, owner, "method_missing", true)?;
    let message = receiver_type(m, receiver, owner).map(|label|
        Value::text(&format!("no superclass method '{selector}' for {label}"))
    ).unwrap_or_else(crate::namespaces::unrepresented_message);
    let exception = Value::error_with_message("NoMethodError", message);
    Err(Failure::Ruby(crate::exceptions::record_missing(m, exception, selector, args, vec![])?))
}

/// mruby's %T formats the real receiver class, without singleton ancestors.
pub(crate) fn receiver_type(m: &Machine, receiver: &Value, owner: &str) -> Option<String> {
    let class = match receiver {
        Value::Local(id) => Some(m.state.heap.get(id)?.class.as_str()),
        Value::Class(target) => Some(if m.world.classes[target.as_ref()]["module"] == true { "Module" } else { "Class" }),
        Value::Nil => Some("NilClass"),
        Value::Bool(true) => Some("TrueClass"),
        Value::Bool(false) => Some("FalseClass"),
        Value::Float(_) => Some("Float"),
        Value::Dynamic { types: Types::BYTES, .. } => Some("String"),
        Value::Dynamic { types: Types::INSTANCE, .. } =>
            return crate::namespaces::display_name(&m.world, &crate::arrays::objects::live::class(m, receiver).ok()?),
        _ => instance_class(m, receiver, owner),
    }?;
    crate::namespaces::display_name(&m.world, class)
}

fn instance_class<'a>(m: &'a Machine, receiver: &Value, owner: &'a str) -> Option<&'a str> {
    match receiver {
        Value::Integer(_)
        | Value::Bytes(_)
        | Value::Symbol(_)
        | Value::Local(_)
        | Value::Dynamic {
            types: Types::BYTES | Types::INT | Types::ARRAY | Types::HASH | Types::SYMBOL
                | Types::QUERY_PARAMS | Types::INDIFFERENT_HASH,
            ..
        } => Some(owner),
        Value::Saved(id) => {
            let object = m.world.objects.get(id)?;
            if object["kind"] == "ClassRef" {
                return None;
            }
            object["class"]
                .as_str()
                .or_else(|| object["singleton_class"].is_null().then_some(owner))
        }
        _ => None,
    }
    .filter(|class| m.world.classes.contains_key(*class))
}

pub(crate) fn nil_string_add<T>(m: &mut Machine, implicit: bool) -> Result<T, Failure> {
    verify(m, "String", "+", implicit)?;
    nil_to_str(m)
}

pub(crate) fn nil_to_str<T>(m: &mut Machine) -> Result<T, Failure> {
    if crate::reflection::presence(&m.world, "NilClass", "to_str")?.0 {
        return Err("nil String operand has a conversion method".into());
    }
    verify(m, "NilClass", "method_missing", true)?;
    verify(m, "NilClass", "respond_to_missing?", true)?;
    Err(error(
        "TypeError",
        Value::text("no implicit conversion of nil into String"),
    ))
}

fn error(class: &str, message: Value) -> Failure {
    Failure::Ruby(Value::Error {
        class: class.into(),
        message: Box::new(message),
        identity: Box::new(Value::Nil),
        backtrace: Box::new(Value::Nil),
        cause: Box::new(Value::Nil),
        cause_explicit: false,
    })
}
