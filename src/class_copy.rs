//! Copy the method tables and direct bindings of closed, represented classes.
use crate::{
    arrays::returning, builtins::Failure, class_objects, dynamic::verify, expr::{self, Types},
    machine::{Call, Machine, Step}, value::Value, world::World,
};
use serde_json::json;
use std::{rc::Rc, sync::OnceLock};

type R<T> = Result<T, Failure>;

const NATIVE_ORIGIN: &str = "copied_native_layout";

pub(crate) fn native_origin<'a>(world: &'a World, class: &str) -> Option<&'a str> {
    if !world.request_classes.contains(class) { return None; }
    world.classes.get(class)?.get(NATIVE_ORIGIN)?.as_str()
}

pub(crate) fn native_visibility(origin: &str, selector: &str) -> Option<&'static str> {
    static TABLES: OnceLock<serde_json::Value> = OnceLock::new();
    let tables = TABLES.get_or_init(|| serde_json::from_str(include_str!("contracts/mruby_method_tables.json"))
        .expect("pinned mruby method tables"));
    ["public", "protected", "private"].into_iter().find(|visibility|
        tables[origin][visibility].as_array().is_some_and(|entries| entries.iter().any(|entry| entry == selector)))
}

fn copy_members(m: &mut Machine, source: &str, target: &str) -> R<()> {
    let original = m.world.classes[source].clone();
    if !original["native_base"].is_null() || original["native_methods"].as_array().is_some_and(|v| !v.is_empty()) {
        return Err("copy needs represented class members".into());
    }
    let copy = &mut Rc::make_mut(&mut m.world.classes)[target];
    for key in ["includes", "prepends", "ivars", "class_variables", "constants", "private_constants",
                "undefined_methods", "removed_native_methods"] {
        if let Some(value) = original.get(key) { copy[key] = value.clone(); }
    }
    let source_value = Value::Class(source.into());
    let target_value = Value::Class(target.into());
    if let Some(mut values) = m.state.world_ivars.get(&source_value).cloned() {
        // The target singleton already owns its own attachment.
        values.shift_remove("$attached");
        let mut fields = m.state.world_ivars.get(&target_value).cloned().unwrap_or_default();
        fields.extend(values);
        m.state.world_ivars.insert(target_value, fields);
    }
    let prefix = format!("{source}#");
    let snapshot = Rc::make_mut(&mut m.world.snapshot);
    for table in ["methods", "method_closures", "method_visibility", "method_definition_names",
                  "method_definition_tokens", "method_native_aliases"] {
        if let Some(rows) = snapshot[table].as_object_mut() {
            let additions = rows.iter().filter_map(|(key, value)| {
                key.strip_prefix(&prefix).map(|name| (format!("{target}#{name}"), value.clone()))
            }).collect::<Vec<_>>();
            rows.extend(additions);
        }
    }
    let owners = m.world.request_method_owners.iter().filter_map(|(key, owner)|
        key.strip_prefix(&prefix).map(|name| (format!("{target}#{name}"),
            if owner == source { target.to_owned() } else { owner.clone() }))).collect::<Vec<_>>();
    m.world.request_method_owners.extend(owners);
    Ok(())
}

pub(crate) fn singleton(m: &mut Machine, from: &str, object: &Value) -> R<()> {
    if m.world.classes[from]["singleton_class"].is_string() {
        return Err("copy of a singleton with its own singleton needs another method table".into());
    }
    let target = class_objects::singleton(m, object)?;
    copy_members(m, from, &target)?;
    Ok(())
}

pub(crate) fn namespace(m: &mut Machine, source: &str, operation: &str) -> R<Value> {
    let row = m.world.classes[source].clone();
    if !row["singleton_of"].is_null() || m.world.request_singletons.contains_key(source) {
        return Err(Failure::Ruby(Value::error_with_message("TypeError",
            Value::text(&format!("can't {operation} singleton class")))));
    }
    if m.world.ancestor_chain(source)?.iter().any(|name| matches!(name.as_str(), "Struct" | "Data")) {
        return Err("copying a record class needs its native class layout".into());
    }
    let native = native_origin(&m.world, source).map(str::to_owned).or_else(|| {
        (matches!(source, "Array" | "Hash" | "Range" | "String") && row["builtin"] == true
            && m.contracts.as_ref().is_some_and(|contracts| contracts.baseline_class(source)))
            .then(|| source.to_owned())
    });
    if let Some(native) = &native {
        crate::saved_instance::plain_layout(&m.world, source, native)?;
    }
    // Built-in class objects may have C-only method tables and allocators.
    if !crate::namespaces::is_local(m, source) && native.is_none() {
        let captured_source = m.contracts.as_ref().is_some_and(|c| !c.baseline_class(source))
            && row["builtin"] != true && row.as_object().is_some_and(|fields| fields.keys().all(|key|
                matches!(key.as_str(), "id" | "super" | "module" | "builtin" | "singleton_class" | "frozen" |
                    "display_name" | "anonymous" | "includes" | "prepends" | "constants" | "ivars" |
                    "class_variables" | "private_constants" | "undefined_methods" | "removed_native_methods")))
            && !m.world.snapshot["constant_autoloads"].as_array().is_some_and(|rows|
                rows.iter().any(|entry| entry["owner"] == source));
        if !captured_source {
            return Err("class copy requires represented Ruby methods and storage".into());
        }
    }
    let parent = row["super"].as_u64().map(|id| m.world.names.get(&id).cloned()
        .ok_or("copy superclass missing")).transpose()?;
    let module = row["module"] == true;
    let target = class_objects::allocate(m, if module { "module" } else { "class" }, parent.as_deref(), module)?;
    copy_members(m, source, &target)?;
    if let Some(origin) = &native {
        Rc::make_mut(&mut m.world.classes)[&target][NATIVE_ORIGIN] = json!(origin);
    }
    let value = Value::Class(target.as_str().into());
    let meta = if let Some(meta) = row["singleton_class"].as_str() {
        Some(meta.to_owned())
    } else if native.as_deref() == Some(source) {
        Some(class_objects::native_metaclass(m, source)?)
    } else {
        None
    };
    if let Some(meta) = meta {
        singleton(m, &meta, &value)?;
        if let Some(origin) = native {
            let copy = m.world.classes[&target]["singleton_class"].as_str()
                .ok_or("copied metaclass missing")?.to_owned();
            Rc::make_mut(&mut m.world.classes)[&copy][NATIVE_ORIGIN] = json!(format!("SingletonClass:{origin}"));
        }
    }
    initialize(m, &value, Value::Class(source.into()))?;
    if operation == "clone" && m.world.classes[source]["frozen"] == true {
        Rc::make_mut(&mut m.world.classes)[&target]["frozen"] = json!(true);
    }
    Ok(value)
}

pub(crate) fn initialize(m: &mut Machine, copy: &Value, original: Value) -> R<()> {
    let owner = m.world.owner(copy, &m.state)?;
    let mut target = m.world.lookup(&owner, "initialize_copy", true, true, true, None)?;
    if target.is_none() {
        verify(m, &owner, "initialize_copy", true)?;
        for class in m.world.ancestors(&owner)? {
            let entry = format!("{class}#initialize_copy");
            if let Some(rid) = m.world.snapshot["core_methods"][&entry].as_u64() {
                target = Some((rid, serde_json::Value::Null, entry));
                break;
            }
            if class != "Kernel" && m.world.classes[&class]["native_methods"].as_array()
                .is_some_and(|methods| methods.iter().any(|method| method == "initialize_copy")) {
                return Err("copy initialization needs the selected native method".into());
            }
        }
    }
    if let Some((rid, saved, entry)) = target {
        if matches!(entry.as_str(), "Struct#initialize_copy" | "Data#initialize_copy") && m.world.snapshot["core_methods"][&entry].as_u64() == Some(rid) {
            // duplicate already made an independent shallow copy of the member storage.
            return Ok(());
        }
        let closure = m.saved_closure(&saved, rid, copy, true)?;
        m.known_callback(Call { rid, receiver: copy.clone(), args: vec![original], closure,
            block: Value::Nil, keywords: vec![], entry: Some(entry), destination: 0 })?;
    }
    Ok(())
}

pub(crate) fn string_contents(m: &Machine, value: &Value) -> Option<Value> {
    let object = m.state.object(value).ok()?;
    if object.kind != "String" || native_origin(&m.world, &object.class) != Some("String") {
        return None;
    }
    object.data.first().cloned()
}

pub(crate) fn string_storage(m: &mut Machine, args: &[Value]) -> R<Value> {
    let bytes = match args {
        [] => Value::text(""),
        [value] if expr::types(value) == Some(Types::BYTES) => value.clone(),
        [value] => string_contents(m, value).ok_or("String constructor needs its native to_str conversion")?,
        _ => return Err(crate::exceptions::wrong_arguments(args.len(), "0..1")),
    };
    Ok(m.expressions.borrow_mut().fresh_copy(bytes))
}

pub(crate) fn instance_send(
    m: &mut Machine, receiver: &Value, selector: &str, args: &[Value], block: &Value,
    keywords: &[(Value, Value)], own_override: bool, implicit: bool, destination: usize,
) -> R<Option<Step>> {
    let Ok(object) = m.state.object(receiver) else { return Ok(None); };
    let Some(origin) = native_origin(&m.world, &object.class).map(str::to_owned) else { return Ok(None); };
    if own_override { return Ok(None); }
    if matches!(origin.as_str(), "String" | "Range") && matches!(selector, "dup" | "clone") {
        if !args.is_empty() || !keywords.is_empty() {
            return Err(crate::exceptions::wrong_arguments(args.len() + usize::from(!keywords.is_empty()), 0));
        }
        let class = object.class.clone();
        let fields = object.data.clone();
        let frozen = receiver.local().is_ok_and(|id| m.state.frozen.contains(&id));
        for hook in ["initialize_copy", if selector == "dup" { "initialize_dup" } else { "initialize_clone" }] {
            if m.world.lookup(&class, hook, true, true, true, None)?.is_some_and(|(rid, _, key)|
                m.world.snapshot["core_methods"][key].as_u64() != Some(rid))
            {
                return Err("copy of a native value needs its selected initializer hook".into());
            }
        }
        for method in [selector, "initialize_copy"] { verify(m, &origin, method, true)?; }
        let data = if origin == "String" {
            let [contents] = fields.as_slice() else { return Err("copied String has no byte storage".into()); };
            vec![m.expressions.borrow_mut().fresh_copy(contents.clone())]
        } else {
            if fields.len() != 3 { return Err("copied Range needs initialized endpoints".into()); }
            fields
        };
        let (value, state) = m.state.allocate(&class, &origin, Default::default(), data);
        m.state = if origin == "Range" || selector == "clone" && frozen { state.freeze(&value)? } else { state };
        return returning(m, value, destination);
    }
    let Some(visibility) = native_visibility(&origin, selector) else { return Ok(None); };
    if m.world.owner(receiver, &m.state)? != m.state.object(receiver)?.class {
        return Err("copied native method needs a represented singleton dispatch".into());
    }
    if !implicit && visibility != "public" {
        return Err("copied native method needs a visibility diagnostic".into());
    }
    if !keywords.is_empty() { return Err("copied native method needs positional arguments".into()); }
    verify(m, &origin, selector, implicit)?;
    if origin == "Array" && matches!(selector, "length" | "size" | "empty?" | "[]" | "first" | "last") {
        if let Some(step) = crate::arrays::send(m, receiver, selector, args, block, implicit, destination)? {
            return Ok(Some(step));
        }
        let (value, state) = crate::builtins::send(receiver, selector, args, &m.state)?;
        m.state = state;
        return returning(m, value, destination);
    }
    if origin == "Hash" {
        if matches!(selector, "length" | "size" | "empty?" | "keys" | "values") {
            let (value, state) = crate::builtins::send(receiver, selector, args, &m.state)?;
            m.state = state;
            return returning(m, value, destination);
        }
        if matches!(selector, "default" | "default=" | "default_proc" | "default_proc=") {
            return crate::hash_defaults::send(m, receiver, "Hash", selector, args, block, implicit, destination);
        }
        if matches!(selector, "[]" | "key?" | "has_key?" | "include?" | "member?") {
            let [key] = args else { return Err(crate::exceptions::wrong_arguments(args.len(), 1)); };
            let found = crate::hash_keys::find(m, receiver, key)?;
            if selector != "[]" { return returning(m, Value::Bool(found.is_some()), destination); }
            if let Some(index) = found {
                let value = m.state.object(receiver)?.pairs[index].1.clone();
                return returning(m, value, destination);
            }
            return m.call(receiver.clone(), "default", vec![key.clone()], Value::Nil, false, vec![], destination).map(Some);
        }
        if matches!(selector, "[]=" | "store") {
            let [key, value] = args else { return Err(crate::exceptions::wrong_arguments(args.len(), 2)); };
            crate::hash_keys::insert(m, receiver, key, value.clone())?;
            return returning(m, value.clone(), destination);
        }
    }
    if origin == "Range" && matches!(selector, "begin" | "end" | "exclude_end?" | "inspect" | "to_s") {
        return crate::ranges::send(m, receiver, selector, args, block, implicit, destination);
    }
    if origin == "String" {
        let contents = string_contents(m, receiver).ok_or("copied String has no byte storage")?;
        if matches!(selector, "to_s" | "to_str" | "inspect" | "length" | "size" | "bytesize" | "empty?") {
            if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
            let value = if matches!(selector, "to_s" | "to_str") {
                m.expressions.borrow_mut().fresh_copy(contents)
            } else {
                crate::dynamic::send(m, &contents, selector, args, implicit)?
                    .ok_or("copied String method needs a represented operation")?
            };
            return returning(m, value, destination);
        }
    }
    Err(format!("copied {origin} method needs its native lowering: {selector}").into())
}
