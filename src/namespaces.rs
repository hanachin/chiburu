//! Model source-known class bodies and request-local constant bindings.
use crate::{
    arrays::returning,
    builtins::Failure,
    class_objects::{allocate, selector},
    dynamic::verify,
    machine::{Call, Machine, Step},
    value::Value,
};
use serde_json::{json, Value as Json};
use std::{collections::HashSet, rc::Rc};

type R<T> = Result<T, Failure>;

pub(crate) fn is_local<'a>(m: &'a Machine, mut name: &'a str) -> bool {
    for _ in 0..64 {
        if !m.world.request_classes.contains(name) { return false; }
        match m.world.request_singletons.get(name) {
            Some(Value::Class(attached)) => name = attached,
            Some(Value::Local(_)) | None => return true,
            Some(value) if crate::expr::types(value) == Some(crate::expr::Types::BYTES) => return true,
            _ => return false,
        }
    }
    false
}

pub(crate) fn notify(m: &mut Machine, owner: &str, selector: &str, value: Value) -> R<()> {
    if let Some(call) = hook(m, owner, selector, value, 0)? {
        m.known_callback(call)?;
    }
    Ok(())
}

fn hook(m: &mut Machine, namespace: &str, name: &str, value: Value, destination: usize) -> R<Option<Call>> {
    let receiver = Value::Class(namespace.into());
    let owner = m.world.owner(&receiver, &m.state)?;
    let Some((rid, saved, entry)) = m.world.lookup(&owner, name, true, true, true, None)? else { return Ok(None) };
    if m.world.snapshot["core_methods"][&entry].as_u64() == Some(rid) { return Ok(None); }
    let closure = m.saved_closure(&saved, rid, &receiver, true)?;
    Ok(Some(Call {
        rid, receiver, args: vec![value], closure, block: Value::Nil,
        entry: Some(entry), keywords: vec![], destination,
    }))
}

pub(crate) fn bind_body(m: &mut Machine, parent: u64, body: u64, owner: &str) -> R<()> {
    if !uses_lexical_scope(m, body)? { return Ok(()); }
    let (mut nesting, _) = m.world.lexical_scope(parent)?;
    nesting.insert(0, owner.into());
    if let Some(previous) = m.world.request_lexical.get(&body) {
        if previous != &nesting {
            return Err("class body needs a unique lexical namespace".into());
        }
    } else {
        m.world.request_lexical.insert(body, nesting);
    }
    Ok(())
}

fn uses_lexical_scope(m: &Machine, body: u64) -> R<bool> {
    use crate::opcode::Opcode::*;
    let mut stack = vec![body];
    let mut seen = HashSet::new();
    while let Some(id) = stack.pop() {
        if !seen.insert(id) { continue; }
        let record = m.records.get(&id).ok_or("lexical body missing")?;
        if record.instructions.iter().any(|op| matches!(op.op,
            GetConstant | SetConstant | GetClassVariable | SetClassVariable | DeclareClass | DeclareModule | TargetClass
        )) || record.symbols.iter().any(|name| name == "nesting" || name.starts_with("__chiburu_defined_const_")) {
            return Ok(true);
        }
        stack.extend(record.children.iter().copied());
    }
    Ok(false)
}

pub(crate) fn declare(m: &mut Machine, namespace: &Value, name: &str, superclass: &Value, module: bool) -> R<Value> {
    let parent = if *superclass == Value::Nil { None } else {
        let name = declaration_namespace(superclass)?;
        require_class(m, name, false)?;
        Some(name)
    };
    let scope = declaration_namespace(namespace)?;
    if let Some(value) = local(m, scope, name, false)? {
        let existing = declaration_namespace(&value)?;
        require_class(m, existing, module)?;
        if !crate::method_definitions::editable(m, existing) { return Err("existing class body depends on runtime execution".into()); }
        if let Some(parent) = parent {
            if m.world.classes[existing]["super"] != m.world.classes[parent]["id"] {
                return Err(declaration_error());
            }
        }
        return Ok(value);
    }
    check_binding(m, scope, name)?;
    let parent = if module { None } else { Some(parent.unwrap_or("Object")) };
    if parent == Some("Class") { return Err(type_error("can't make subclass of Class")); }
    let owner = allocate(m, if module { "module" } else { "class" }, parent, module)?;
    let class = Value::Class(owner.into());
    set(m, scope, name, class.clone())?;
    if let Some(parent) = parent {
        if let Some(call) = hook(m, parent, "inherited", class.clone(), 0)? {
            if !is_local(m, parent) {
                return Err("inherited callback on an initialized superclass needs shared request state".into());
            }
            m.known_callback(call)?;
        }
    }
    Ok(class)
}

fn require_class(m: &Machine, name: &str, module: bool) -> R<()> {
    let row = m.world.classes.get(name).ok_or("declared class missing")?;
    if (row["module"] == true) != module || !row["singleton_of"].is_null() {
        return Err(declaration_error());
    }
    Ok(())
}

fn declaration_namespace(value: &Value) -> R<&str> {
    // Declarations and qualified reads use distinct mruby error messages.
    as_namespace(value).map_err(|reason| match reason {
        Failure::Ruby(_) => declaration_error(),
        other => other,
    })
}

pub(crate) fn as_namespace(value: &Value) -> R<&str> {
    match value {
        Value::Class(owner) => Ok(owner),
        Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Bytes(_) | Value::Symbol(_) =>
            Err(type_error("constant look-up for non class/module")),
        Value::Environment | Value::Local(_) | Value::Block { .. } | Value::Error { .. } => Err(declaration_error()),
        Value::Dynamic { types, .. } if types.0 != 0 => Err(declaration_error()),
        _ => Err("constant access requires a source-known namespace".into()),
    }
}

fn type_error(message: &str) -> Failure {
    Failure::Ruby(Value::error_with_message("TypeError", Value::text(message)))
}

pub(crate) fn unrepresented_message() -> Value {
    Value::Pointer {
        id: Box::new(Value::Record("request_constant_message".into(), Rc::new(vec![]))),
        domain: Some("class:String".into()),
    }
}

fn declaration_error() -> Failure {
    Failure::Ruby(Value::error_with_message("TypeError", unrepresented_message()))
}

fn slot(name: &str) -> String { format!("$constant:{name}") }

pub(crate) fn set(m: &mut Machine, scope: &str, name: &str, value: Value) -> R<()> {
    // A new root class may be defined on a request path. Any other write to
    // an initialized namespace must be confined to input-independent analysis.
    if !is_local(m, scope) && !crate::method_definitions::editable(m, scope)
        && !(scope == "Object" && matches!(&value, Value::Class(class) if is_local(m, class)))
    {
        return Err("constant update requires a request-local namespace".into());
    }
    write_binding(m, scope, name)?;
    if let Value::Class(class) = &value {
        if m.world.classes[class.as_ref()]["anonymous"] == true && !is_local(m, class) {
            return Err("constant assignment would name an initialized class".into());
        }
    }
    let classes = Rc::make_mut(&mut m.world.classes);
    classes[scope]["constants"][name] = json!({"request_constant": true});
    if let Value::Class(class) = &value {
        if classes[class.as_ref()]["anonymous"] == true && classes[class.as_ref()]["singleton_of"].is_null() {
            classes[class.as_ref()]["anonymous"] = Json::Bool(false);
            classes[class.as_ref()]["request_named"] = Json::Bool(true);
            classes[class.as_ref()]["request_name_scope"] = json!(scope);
            classes[class.as_ref()]["request_name_segment"] = json!(name);
        }
    }
    let owner = Value::Class(scope.into());
    let mut values = m.state.world_ivars.get(&owner).cloned().unwrap_or_default();
    values.insert(slot(name), value);
    m.state.world_ivars.insert(owner, values);
    notify(m, scope, "const_added", Value::Symbol(name.into()))
}

fn frozen_namespace(m: &Machine, scope: &str) -> Failure {
    let class = if m.world.classes[scope]["module"] == true { "Module" } else { "Class" };
    Failure::Ruby(Value::error_with_message("FrozenError", Value::text(&format!("can't modify frozen {class}"))))
}

fn check_binding(m: &mut Machine, scope: &str, name: &str) -> R<()> {
    if !is_local(m, scope) {
        let binding = m.world.constant(scope, name, false)?;
        let native_root = scope == "Object" && binding.is_none()
            && (m.world.snapshot["scalar_constants"].get(name).is_some()
                || include_str!("contracts/mruby_root_constants.txt").lines().any(|native| native == name));
        if native_root || (!crate::method_definitions::editable(m, scope)
            && (scope != "Object" || binding.is_some_and(|raw| raw["request_constant"] != true)))
        {
            return Err("constant update would change an initialized binding".into());
        }
    }
    if m.world.classes[scope]["frozen"] == true {
        return Err(frozen_namespace(m, scope));
    }
    Ok(())
}

fn write_binding(m: &mut Machine, scope: &str, name: &str) -> R<()> {
    check_binding(m, scope, name)?;
    crate::method_definitions::invalidate(m)?;
    m.world.request_constants_changed = true;
    Ok(())
}

/// Resolve names through their first binding. Later aliases and removal of a
/// constant do not rename the class object, and naming an outer module makes
/// its children's paths available without changing their identities.
pub(crate) fn display_name(world: &crate::world::World, class: &str) -> Option<String> {
    class_text(world, class, false)
}

pub(crate) fn class_text<'a>(world: &'a crate::world::World, mut class: &'a str, inspect: bool) -> Option<String> {
    let mut segments = Vec::new();
    for _ in 0..64 {
        let row = world.classes.get(class)?;
        if row["request_named"] == true {
            segments.push(row["request_name_segment"].as_str()?.to_owned());
            class = row["request_name_scope"].as_str()?;
            if class == "Object" { break; }
        } else {
            if let Some(name) = row["display_name"].as_str().or_else(||
                (row["anonymous"] != true && row["singleton_of"].is_null()).then_some(class))
            {
                segments.push(name.to_owned());
            } else if (inspect || !segments.is_empty()) && world.request_classes.contains(class)
                && row["singleton_of"].is_null() && !world.request_singletons.contains_key(class)
            {
                let kind = if row["module"] == true { "Module" } else { "Class" };
                segments.push(format!("#<{kind}:0x{:x}>", row["id"].as_u64()?));
            } else {
                return None;
            }
            break;
        }
    }
    if segments.len() == 64 { return None; }
    segments.reverse();
    Some(segments.join("::"))
}

pub(crate) fn local(m: &mut Machine, scope: &str, name: &str, qualified: bool) -> R<Option<Value>> {
    let Some(raw) = m.world.read_constant(scope, name, qualified)? else { return Ok(None) };
    if raw["request_constant"] == true {
        return m.state.world_ivars.get(&Value::Class(scope.into())).and_then(|row| row.get(&slot(name)))
            .cloned().map(Some).ok_or_else(|| "request constant value missing".into());
    }
    Ok(Some(m.world.decode(&raw)?))
}

fn search(m: &mut Machine, scopes: impl IntoIterator<Item = String>, name: &str, qualified: bool) -> R<Option<Value>> {
    let mut seen = HashSet::new();
    for scope in scopes {
        if seen.insert(scope.clone()) {
            if let Some(value) = local(m, &scope, name, qualified)? { return Ok(Some(value)); }
        }
    }
    Ok(None)
}

fn qualified_scopes(m: &Machine, target: &str) -> R<Vec<String>> {
    let mut scopes = m.world.ancestors(target)?;
    if target != "Object" {
        if let Some(index) = scopes.iter().position(|scope| scope == "Object") { scopes.truncate(index); }
    }
    Ok(scopes)
}

pub(crate) fn singleton_constant_owner(m: &Machine) -> Option<String> {
    let (owner, _) = m.stack.last()?.entry.as_deref()?.split_once('#')?;
    let receiver = m.world.request_singletons.get(owner)?;
    let object = m.state.object(receiver).ok()?;
    (object.kind == "Instance" && object.class == "Object").then(|| owner.to_owned())
}

pub(crate) fn load(m: &mut Machine, rid: u64, name: &str, qualified: Option<&str>, dest: usize) -> R<Step> {
    if let Some(target) = qualified {
        let value = search(m, qualified_scopes(m, target)?, name, true)?;
        return match value {
            Some(value) => finish(m, value, dest),
            None => missing(m, target, name, dest),
        };
    }
    let (mut lexical, owner) = m.world.lexical_scope(rid)?;
    let first = lexical.first().unwrap_or(&owner).clone();
    lexical.extend(m.world.ancestors(&first)?);
    if let Some(Value::Class(attached)) = m.world.request_singletons.get(&first).cloned() {
        lexical.extend(m.world.ancestors(&attached)?);
    }
    lexical.push("Object".into());
    if let Some(value) = search(m, lexical.iter().cloned(), name, false)? { return finish(m, value, dest); }
    if let Some(value) = m.world.snapshot["scalar_constants"].get(name) {
        return finish(m, m.world.decode(value)?, dest);
    }
    // A singleton method on a fresh Object still sees constants from its
    // enclosing source. Once that lookup fails, mruby sends const_missing to
    // the singleton class, even when the enclosing class defines that hook.
    if let Some(scope) = singleton_constant_owner(m) {
        let closed = lexical.iter().all(|c| matches!(c.as_str(), "Object" | "BasicObject" | "Kernel")
            || m.contracts.as_ref().is_some_and(|contracts| !contracts.baseline_class(c)));
        if closed {
            if include_str!("contracts/mruby_root_constants.txt").lines().any(|native| native == name) {
                return Err("constant needs its native mruby binding".into());
            }
            // An inherited hook on Object's metaclass needs its actual
            // singleton-class receiver and the full metaclass chain.
            let root = m.world.owner(&Value::Class("Object".into()), &m.state)?;
            verify(m, &root, "const_missing", true)?;
            let scopes = m.world.ancestors(&scope)?;
            if let Some(value) = search(m, scopes, name, false)? {
                return finish(m, value, dest);
            }
            if let Some(call) = hook(m, &scope, "const_missing", Value::Symbol(name.into()), dest)? {
                return Ok(Step::Call(call));
            }
            let meta = m.world.owner(&Value::Class(scope.as_str().into()), &m.state)?;
            verify(m, &meta, "const_missing", true)?;
            return Err(name_error(m, name, Value::text(&format!("uninitialized constant {name}"))));
        }
    }
    missing(m, &first, name, dest)
}

fn finish(m: &mut Machine, value: Value, dest: usize) -> R<Step> {
    returning(m, value, dest)?.ok_or("constant continuation missing".into())
}

fn missing(m: &mut Machine, scope: &str, name: &str, dest: usize) -> R<Step> {
    if let Some(call) = hook(m, scope, "const_missing", Value::Symbol(name.into()), dest)? {
        return Ok(Step::Call(call));
    }
    if !is_local(m, scope) { return Err(format!("missing constant may invoke const_missing: {name}").into()); }
    let receiver = Value::Class(scope.into());
    let owner = m.world.owner(&receiver, &m.state)?;
    verify(m, &owner, "const_missing", true)?;
    let label = if scope == "Object" {
        Some(name.to_owned())
    } else {
        display_name(&m.world, scope).map(|scope| format!("{scope}::{name}"))
    };
    let message = label.map_or_else(unrepresented_message, |label|
        Value::text(&format!("uninitialized constant {label}")));
    Err(name_error(m, name, message))
}

pub(crate) fn name_error(m: &mut Machine, name: &str, message: Value) -> Failure {
    let (identity, state) = m.state.allocate("NameError", "ExceptionIdentity", indexmap::IndexMap::from([
        ("name".into(), Value::Symbol(name.into())),
    ]), Vec::new());
    m.state = state;
    let mut error = Value::error_with_message("NameError", message);
    if let Value::Error { identity: field, .. } = &mut error { *field = Box::new(identity); }
    Failure::Ruby(error)
}

fn const_name(m: &mut Machine, name: &str) -> R<()> {
    if name.as_bytes().first().is_some_and(u8::is_ascii_uppercase) && name.bytes().all(|byte|
        byte.is_ascii_alphanumeric() || byte == b'_' || !byte.is_ascii())
    { return Ok(()); }
    Err(name_error(m, name, Value::text(&format!("wrong constant name {name}"))))
}

pub(crate) fn send(
    m: &mut Machine, target: &str, owner: &str, name: &str, args: &[Value], implicit: bool, dest: usize,
) -> R<Option<Step>> {
    let local_target = is_local(m, target);
    let reflective_target = local_target || m.world.request_constants_changed;
    if name == "nesting" && target == "Module" {
        verify(m, owner, name, implicit)?;
        if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
        let rid = m.stack.last().ok_or("Module.nesting caller missing")?.record.id;
        let (nesting, _) = m.world.lexical_scope(rid)?;
        let mut nesting = nesting.into_iter().map(|scope| Value::Class(scope.into())).collect::<Vec<_>>();
        nesting.dedup();
        let value = crate::method_value::array(m, nesting);
        return returning(m, value, dest);
    }
    if name == "constants" && local_target {
        verify(m, owner, name, implicit)?;
        let inherit = inheritance(args)?;
        let mut names = indexmap::IndexSet::new();
        let scopes = if inherit { m.world.variable_ancestors(target)? } else { vec![target.into()] };
        for scope in scopes.into_iter().take_while(|scope| scope != "Object") {
            if let Some(constants) = m.world.classes[&scope]["constants"].as_object() {
                names.extend(constants.keys().filter(|name| name.as_bytes().first().is_some_and(u8::is_ascii_uppercase))
                    .map(|name| Value::Symbol(name.as_str().into())));
            }
        }
        let value = crate::method_value::array(m, names.into_iter().collect());
        return returning(m, value, dest);
    }
    let expected = match name {
        "const_set" => 2..=2,
        "remove_const" => 1..=1,
        "const_defined?" => 1..=2,
        "const_get" if reflective_target => 1..=1,
        _ => return Ok(None),
    };
    if !expected.contains(&args.len()) {
        verify(m, owner, name, implicit)?;
        let need = if expected.start() == expected.end() { expected.start().to_string() }
            else { format!("{}..{}", expected.start(), expected.end()) };
        return Err(crate::exceptions::wrong_arguments(args.len(), need));
    }
    if !reflective_target && !matches!(name, "const_set" | "remove_const") { return Ok(None); }
    verify(m, owner, name, implicit)?;
    let id = selector(m, &args[0])?;
    if name == "const_get" && !matches!(args[0], Value::Symbol(_)) {
        return get_path(m, target, &id, dest).map(Some);
    }
    const_name(m, &id)?;
    let value = match name {
        "const_get" => return load(m, 0, &id, Some(target), dest).map(Some),
        "const_set" => {
            set(m, target, &id, args[1].clone())?;
            args[1].clone()
        }
        "remove_const" => {
            write_binding(m, target, &id)?;
            let value = local(m, target, &id, false)?.ok_or_else(||
                name_error(m, &id, Value::text(&format!("constant {id} not defined"))))?;
            if let Some(constants) = Rc::make_mut(&mut m.world.classes)[target]["constants"].as_object_mut() {
                constants.remove(&id);
            }
            if let Some(values) = m.state.world_ivars.get_mut(&Value::Class(target.into())) { values.shift_remove(&slot(&id)); }
            value
        }
        "const_defined?" => {
            let inherit = match args.get(1) {
                None => true,
                Some(value) => value.truth_known().ok_or("constant inheritance flag is not known")?,
            };
            let scopes = if inherit { m.world.ancestors(target)? } else { vec![target.into()] };
            Value::Bool(search(m, scopes, &id, false)?.is_some())
        }
        _ => unreachable!("checked reflective constant operation"),
    };
    returning(m, value, dest)
}

fn get_path(m: &mut Machine, target: &str, path: &str, dest: usize) -> R<Step> {
    if path.is_empty() { return finish(m, Value::Class(target.into()), dest); }
    let mut scope = Value::Class(target.into());
    let mut components = path.split("::").peekable();
    while let Some(name) = components.next() {
        const_name(m, name)?;
        let owner = as_namespace(&scope)?;
        if components.peek().is_none() { return load(m, 0, name, Some(owner), dest); }
        let Some(value) = search(m, qualified_scopes(m, owner)?, name, true)? else {
            // Use the ordinary NameError only when the default hook is
            // selected. A user hook may return the next namespace.
            let receiver = Value::Class(owner.into());
            let meta = m.world.owner(&receiver, &m.state)?;
            if m.world.lookup(&meta, "const_missing", true, true, true, None)?.is_some() {
                return Err("nonterminal const_missing needs a constant path continuation".into());
            }
            return missing(m, owner, name, dest);
        };
        scope = value;
        if components.peek() == Some(&"") && components.clone().count() == 1 {
            return Err(name_error(m, name, Value::text(&format!("wrong constant name '{path}'"))));
        }
    }
    Err("constant path has no final component".into())
}

pub(crate) fn class_variable_owner(m: &mut Machine, rid: u64) -> R<String> {
    let (mut nesting, owner) = m.world.lexical_scope(rid)?;
    if nesting.is_empty() { nesting.push(owner); }
    nesting.into_iter().find(|name| m.world.classes[name]["singleton_of"].is_null())
        .ok_or_else(|| "class variable needs a lexical class or module".into())
}

const CLASS_VARIABLE_PREFIX: &str = "$class-variable:";

fn class_variable_bindings(m: &Machine, owner: &str, name: &str) -> R<Vec<(String, Value)>> {
    let slot = format!("{CLASS_VARIABLE_PREFIX}{name}");
    let mut entries = Vec::new();
    for scope in m.world.variable_ancestors(owner)? {
        if let Some(value) = m.state.world_ivars.get(&Value::Class(scope.as_str().into())).and_then(|row| row.get(&slot)) {
            entries.push((scope, value.clone()));
        } else if let Some(value) = m.world.classes[&scope]["class_variables"].get(name) {
            entries.push((scope, m.world.decode(value)?));
        }
    }
    Ok(entries)
}

pub(crate) fn class_variable_get(m: &mut Machine, target: &str, name: &str) -> R<Value> {
    if let Some((_, value)) = class_variable_bindings(m, target, name)?.pop() { return Ok(value); }
    Err(name_error(m, name, unrepresented_message()))
}

pub(crate) fn class_variable_set(m: &mut Machine, target: &str, name: &str, value: Value) -> R<()> {
    let bindings = class_variable_bindings(m, target, name)?;
    let owner = bindings.first().map_or(target, |(owner, _)| owner);
    if !is_local(m, owner) {
        return Err("class variable update requires a request-local binding".into());
    }
    if m.world.classes[owner]["frozen"] == true {
        return Err(frozen_namespace(m, owner));
    }
    if m.native_frame.is_some() || m.pure_array_callback || m.hash_callback {
        return Err("class variable update needs an application continuation".into());
    }
    let owner = Value::Class(owner.into());
    let mut fields = m.state.world_ivars.get(&owner).cloned().unwrap_or_default();
    fields.insert(format!("{CLASS_VARIABLE_PREFIX}{name}"), value);
    m.state.world_ivars.insert(owner, fields);
    Ok(())
}

pub(crate) fn variable_send(
    m: &mut Machine, target: &str, owner: &str, name: &str, args: &[Value], implicit: bool, dest: usize,
) -> R<Option<Step>> {
    if name == "class_variables" {
        verify(m, owner, name, implicit)?;
        let scopes = if inheritance(args)? { m.world.variable_ancestors(target)? } else { vec![target.into()] };
        let mut names = Vec::new();
        for scope in scopes {
            if let Some(saved) = m.world.classes[&scope]["class_variables"].as_object() {
                names.extend(saved.keys().map(|key| Value::Symbol(key.as_str().into())));
            }
            if let Some(fields) = m.state.world_ivars.get(&Value::Class(scope.as_str().into())) {
                names.extend(fields.keys().filter_map(|slot| slot.strip_prefix(CLASS_VARIABLE_PREFIX))
                    .filter(|key| m.world.classes[&scope]["class_variables"].get(key).is_none())
                    .map(|key| Value::Symbol(key.into())));
            }
        }
        let value = crate::method_value::array(m, names);
        return returning(m, value, dest);
    }
    let count = match name {
        "class_variable_get" | "class_variable_defined?" | "remove_class_variable" => 1,
        "class_variable_set" => 2,
        _ => return Ok(None),
    };
    if !m.world.classes[target]["singleton_of"].is_null() { return Ok(None); }
    verify(m, owner, name, implicit)?;
    if args.len() != count { return Err(crate::exceptions::wrong_arguments(args.len(), count)); }
    let key = selector(m, &args[0])?;
    if !key.strip_prefix("@@").is_some_and(|tail| {
        let letter = |b: u8| b.is_ascii_alphabetic() || b == b'_' || !b.is_ascii();
        let mut bytes = tail.bytes();
        bytes.next().is_some_and(letter) && bytes.all(|b| letter(b) || b.is_ascii_digit())
    }) {
        return Err(name_error(m, &key, unrepresented_message()));
    }
    let result = match name {
        "class_variable_get" => class_variable_get(m, target, &key)?,
        "class_variable_defined?" => Value::Bool(!class_variable_bindings(m, target, &key)?.is_empty()),
        "remove_class_variable" => remove_class_variable(m, target, &key)?,
        _ => {
            class_variable_set(m, target, &key, args[1].clone())?;
            args[1].clone()
        }
    };
    returning(m, result, dest)
}

fn inheritance(args: &[Value]) -> R<bool> {
    match args {
        [] => Ok(true),
        [value] => value.truth_known().ok_or_else(|| "inheritance flag is not known".into()),
        _ => Err(crate::exceptions::wrong_arguments(args.len(), "0..1")),
    }
}

fn remove_class_variable(m: &mut Machine, target: &str, name: &str) -> R<Value> {
    if m.world.classes[target]["frozen"] == true { return Err(frozen_namespace(m, target)); }
    if m.world.classes[target]["class_variables"].get(name).is_some() {
        return Err("removing an initialized class variable needs a source-known binding".into());
    }
    if m.native_frame.is_some() || m.pure_array_callback || m.hash_callback {
        return Err("class variable removal needs an application continuation".into());
    }
    if let Some(fields) = m.state.world_ivars.get_mut(&Value::Class(target.into())) {
        if let Some(value) = fields.shift_remove(&format!("{CLASS_VARIABLE_PREFIX}{name}")) {
            return Ok(value);
        }
    }
    Err(name_error(m, name, unrepresented_message()))
}
