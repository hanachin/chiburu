//! Reflective field access on request-owned Ruby objects with known field names.
use crate::{arrays::returning, builtins::Failure, class_objects, dynamic::verify,
    machine::{Machine, Step}, value::Value};

// Set's Ruby parity body stores its native hash in a synthetic field.
pub(crate) fn check_set_storage(m: &Machine, receiver: &Value, key: &str) -> Result<(), Failure> {
    if key != "@__set_hash" { return Ok(()); }
    let class = match receiver {
        Value::Local(_) => m.state.object(receiver)?.class.as_str(),
        Value::Saved(id) => m.world.objects[id]["class"].as_str().unwrap_or("Object"),
        _ => return Ok(()),
    };
    if m.world.ancestors(class)?.iter().any(|owner| owner == "Set") {
        let core = m.stack.last().is_some_and(|frame| frame.entry.as_deref().is_some_and(|entry|
            entry.starts_with("Set#") && m.world.snapshot["core_methods"][entry].as_u64() == Some(frame.record.id)));
        if !core { return Err("native Set storage is private to its represented core body".into()); }
    }
    Ok(())
}

pub(crate) fn send(m: &mut Machine, receiver: &Value, owner: &str, method: &str,
    args: &[Value], implicit: bool, dest: usize) -> Result<Option<Step>, Failure>
{
    let count = match method {
        "instance_variable_get" | "instance_variable_defined?" | "remove_instance_variable" => 1,
        "instance_variable_set" => 2,
        _ => return Ok(None),
    };
    let local_class = matches!(receiver, Value::Class(name) if crate::namespaces::is_local(m, name));
    // Reads of initialized objects see the same request-local overlay as
    // direct @ivar reads. Reflective writes still require a writable layout.
    let saved_read = matches!(method, "instance_variable_get" | "instance_variable_defined?")
        && matches!(receiver, Value::Saved(id) if m.world.objects[id]["kind"] == "Instance");
    // mruby Struct instances have no Ruby ivar table.
    let immediate = crate::struct_values::class(m, receiver)?.is_some() || matches!(receiver, Value::Nil | Value::Bool(_) | Value::Symbol(_) | Value::Integer(_) | Value::Float(_));
    if !local_class && !saved_read && !immediate && !m.state.object(receiver).is_ok_and(|o| matches!(o.kind.as_str(), "Instance" | "Struct")) {
        return Ok(None);
    }
    verify(m, owner, method, implicit)?;
    if args.len() != count { return Err(crate::exceptions::wrong_arguments(args.len(), count)); }
    let field = class_objects::selector(m, &args[0])?;
    if !field.strip_prefix('@').is_some_and(class_objects::identifier) {
        return Err(crate::namespaces::name_error(m, &field,
            Value::text(&format!("'{field}' is not allowed as an instance variable name"))));
    }
    check_set_storage(m, receiver, &field)?;
    let result = match method {
        "instance_variable_get" if immediate => Value::Nil,
        "instance_variable_get" => {
            let binding = m.ivar_binding(receiver, &field)?;
            if let Some((pointer, domain)) = crate::request_environment::shared(&binding) {
                let (value, action) = crate::request_environment::read_field(m, pointer.clone(), domain);
                return crate::arrays::returning_with_action(m, value, dest, action);
            }
            crate::ivar_decimal::read(m, crate::instance_projection::slot_value(&binding).clone())?
        }
        "instance_variable_defined?" if immediate => Value::Bool(false),
        "instance_variable_defined?" if local_class => {
            let Value::Class(class) = receiver else { unreachable!() };
            Value::Bool(m.state.world_ivars.get(receiver).is_some_and(|fields| fields.contains_key(&field))
                || m.world.classes[class.as_ref()]["ivars"].get(&field).is_some())
        }
        "instance_variable_defined?" => {
            let binding = m.ivar_binding(receiver, &field)?;
            if let Some((pointer, _)) = crate::request_environment::shared(&binding) {
                let (value, action) = crate::request_environment::present_cell(m, pointer.clone());
                return crate::arrays::returning_with_action(m, value, dest, Some(action));
            }
            if let Value::Saved(id) = receiver {
                if m.state.world_ivars.get(receiver).is_some_and(|fields| fields.contains_key(&field)) {
                    crate::instance_projection::slot_presence(&binding)
                } else {
                    Value::Bool(m.world.objects[id]["ivars"].get(&field).is_some())
                }
            } else {
                m.local_ivar_presence(receiver, &field)?
            }
        }
        _ => {
            let remove = method == "remove_instance_variable";
            let missing = |m: &mut Machine| crate::namespaces::name_error(m, &field,
                Value::text(&format!("instance variable {field} not defined")));
            if immediate && remove { return Err(missing(m)); }
            if immediate {
                return Err(Failure::Ruby(Value::error_with_message("ArgumentError", Value::text("cannot set instance variable"))));
            }
            if m.native_frame.is_some() || m.pure_array_callback || m.hash_callback {
                return Err("reflective write needs an application continuation".into());
            }
            if let Value::Class(class) = receiver {
                if m.world.classes[class.as_ref()]["frozen"] == true {
                    let kind = if m.world.classes[class.as_ref()]["module"] == true { "Module" } else { "Class" };
                    return Err(frozen(kind));
                }
                let mut fields = m.state.world_ivars.get(receiver).cloned().unwrap_or_default();
                let result = if remove {
                    let stored = fields.shift_remove(&field);
                    let original = std::rc::Rc::make_mut(&mut m.world.classes)[class.as_ref()]["ivars"]
                        .as_object_mut().and_then(|fields| fields.remove(&field));
                    match (stored, original) {
                        (Some(value), _) => value,
                        (_, Some(raw)) => m.world.decode(&raw)?,
                        _ => return Err(missing(m)),
                    }
                } else {
                    fields.insert(field, args[1].clone());
                    args[1].clone()
                };
                m.state.world_ivars.insert(receiver.clone(), fields);
                result
            } else {
                let object = m.state.object(receiver)?;
                if m.state.frozen.contains(&receiver.local()?) {
                    let row = &m.world.classes[&object.class];
                    if row["anonymous"] == true || row["request_named"] == true {
                        return Err(Failure::Ruby(Value::error_with_message("FrozenError", crate::namespaces::unrepresented_message())));
                    }
                    return Err(frozen(&object.class));
                }
                if object.ivars.get(&field).and_then(crate::request_environment::shared).is_some() {
                    return Err("reflective write needs an independent instance field".into());
                }
                if remove {
                    match m.local_ivar_presence(receiver, &field)?.truth_known() {
                        Some(true) => {}
                        Some(false) => return Err(missing(m)),
                        None => return Err("field removal needs a known presence".into()),
                    }
                    let previous = m.read_ivar(receiver, &field)?;
                    m.state = m.state.update(receiver, |object| { object.ivars.shift_remove(&field); })?;
                    previous
                } else {
                    m.state = m.state.write(receiver, &field, args[1].clone())?;
                    args[1].clone()
                }
            }
        }
    };
    returning(m, result, dest)
}

fn frozen(class: &str) -> Failure {
    Failure::Ruby(Value::error_with_message("FrozenError", Value::text(&format!("can't modify frozen {class}"))))
}
