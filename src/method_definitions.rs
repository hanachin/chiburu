//! Request-local method table changes whose owner and body are known.
use crate::{builtins::Failure, machine::{Call, Machine, Step}, value::Value};
use serde_json::{json, Value as Json};
use std::rc::Rc;

type R<T> = Result<T, Failure>;

pub(crate) fn owner(m: &mut Machine) -> R<String> {
    let frame = m.stack.last().ok_or("method definition frame missing")?;
    if frame.entry.is_none() {
        if let Some((_, owner)) = scope(m)? {
            return Ok(owner);
        }
        if m.world.is_main(&frame.receiver) && m.world.lexical_scope(frame.record.id)?.1 == "Object" {
            return Ok("Object".into());
        }
    }
    let entry = crate::continuation_boundary::method_entry(&m.state, frame)
        .ok_or("method definition requires a lexical method owner")?;
    let (owner, _) = entry.split_once('#').ok_or("method definition owner missing")?;
    Ok(m.world.request_method_owners.get(&entry).cloned().unwrap_or_else(|| owner.to_owned()))
}

pub(crate) fn define_accessor(m: &mut Machine, owner: &str, name: &str, rid: u64) -> R<()> {
    if !m.records.contains_key(&rid) {
        return Err("method definition body missing".into());
    }
    prepare(m, owner)?;
    install(m, owner, name, rid, Json::Null, name, "public");
    Ok(())
}

pub(crate) fn define_with_hook(
    m: &mut Machine, owner: &str, name: &str, rid: u64, closure: Json, destination: usize,
) -> R<Option<Step>> {
    prepare(m, owner)?;
    if !m.records.contains_key(&rid) {
        return Err("method definition body missing".into());
    }
    let visibility = if closure.is_null() { visibility(m, owner)? } else { "public".into() };
    install(m, owner, name, rid, closure, name, &visibility);
    let (receiver, hook) = hook_receiver(m, owner, "method_added");
    let meta = m.world.owner(&receiver, &m.state)?;
    let Some((rid, saved, entry)) = m.world.lookup(&meta, &hook, true, true, true, None)? else {
        return Ok(None);
    };
    let closure = m.saved_closure(&saved, rid, &receiver, true)?;
    let result = Value::Symbol(name.into());
    let call = Call {
        rid, receiver, args: vec![result.clone()], closure, block: Value::Nil,
        entry: Some(entry), keywords: vec![], destination,
    };
    Ok(Some(Step::MethodResult(call, result)))
}

pub(crate) fn alias(m: &mut Machine, owner: &str, name: &str, original: &str) -> R<()> {
    prepare(m, owner)?;
    require_no_hook(m, owner, "method_added")?;
    if let Some((native_owner, native_selector)) = alias_binding(m, owner, original)? {
        let (_, visibility) = crate::reflection::presence(&m.world, owner, original)?;
        clear_entry(m, owner, name);
        let snapshot = Rc::make_mut(&mut m.world.snapshot);
        let key = format!("{owner}#{name}");
        if owner != native_owner || name != native_selector {
            snapshot["method_native_aliases"][&key] = json!({"owner":native_owner, "name":native_selector});
        }
        snapshot["method_visibility"][&key] = json!(visibility);
        return Ok(());
    }
    let (rid, closure, entry) = source(m, owner, original)?;
    let def_name = m.world.snapshot["method_definition_names"][&entry]
        .as_str().unwrap_or(original).to_owned();
    let (_present, visibility) = crate::reflection::presence(&m.world, owner, original)?;
    // Preserve the lexical owner used by super, including an alias from a parent.
    let def_owner = m.world.request_method_owners.get(&entry).map(String::as_str).unwrap_or(
        entry.split_once('#').ok_or("alias method owner missing")?.0,
    ).to_owned();
    install(m, owner, name, rid, closure, &def_name, &visibility);
    m.world.request_method_owners.insert(format!("{owner}#{name}"), def_owner);
    Ok(())
}

fn alias_binding(m: &mut Machine, owner: &str, name: &str) -> R<Option<(String, String)>> {
    match m.world.lookup(owner, name, true, true, true, None) {
        Ok(Some(_)) => Ok(None),
        Err(error) if error.starts_with("native alias: ") => {
            let key = error.trim_start_matches("native alias: ");
            let binding = &m.world.snapshot["method_native_aliases"][key];
            let owner = binding["owner"].as_str().ok_or("native alias owner missing")?;
            let selector = binding["name"].as_str().ok_or("native alias selector missing")?;
            Ok(modeled_native(owner, selector).then(|| (owner.to_owned(), selector.to_owned())))
        }
        Ok(None) => {
            for scope in m.world.ancestors(owner)? {
                if !crate::reflection::presence_in(&m.world, std::slice::from_ref(&scope), name)?.0 {
                    continue;
                }
                if scope == owner && modeled_native(&scope, name) && m.world.classes[&scope]["builtin"] == true
                    && m.world.snapshot["core_methods"].get(format!("{scope}#{name}")).is_none()
                {
                    crate::dynamic::verify(m, &scope, name, true)?;
                    return Ok(Some((scope, name.into())));
                }
                break;
            }
            Ok(None)
        }
        Err(_) => Ok(None),
    }
}

pub(crate) fn modeled_native(owner: &str, name: &str) -> bool {
    matches!((owner, name), ("Integer", "to_s"))
}

pub(crate) fn module_function(m: &mut Machine, module: &str, singleton: &str, name: &str) -> R<()> {
    prepare(m, singleton)?;
    // mruby copies the body to the singleton without sending method_added.
    let (rid, closure, entry) = m.world.lookup(module, name, true, true, true, None)?
        .ok_or("module_function requires a represented method body")?;
    let definition = m.world.snapshot["method_definition_names"][&entry]
        .as_str().unwrap_or(name).to_owned();
    install(m, singleton, name, rid, closure, &definition, "public");
    Ok(())
}

pub(crate) fn remove(m: &mut Machine, owner: &str, args: &[Value]) -> R<()> {
    prepare(m, owner)?;
    for arg in args {
        let name = match arg {
            Value::Symbol(_) => crate::class_objects::selector(m, arg)?,
            _ if crate::expr::types(arg) == Some(crate::expr::Types::BYTES) =>
                crate::class_objects::selector(m, arg)?,
            Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Class(_) =>
                return Err(Failure::Ruby(Value::error_with_message("TypeError",
                    Value::text(&format!("{} is not a symbol nor a string", arg.class()))))),
            _ => return Err("remove_method needs a known String or Symbol".into()),
        };
        let key = format!("{owner}#{name}");
        let own = m.world.snapshot["methods"].get(&key).is_some()
            || m.world.snapshot["method_native_aliases"].get(&key).is_some();
        let native = modeled_native(owner, &name) && m.world.classes[owner]["builtin"] == true;
        let removed = m.world.classes[owner]["removed_native_methods"].as_array()
            .is_some_and(|names| names.iter().any(|n| n == &name));
        if crate::class_copy::native_origin(&m.world, owner)
            .and_then(|origin| crate::class_copy::native_visibility(origin, &name)).is_some()
        {
            return Err("removing a copied native method needs its native method table update".into());
        }
        let tombstone = m.world.classes[owner]["undefined_methods"].as_array()
            .is_some_and(|names| names.iter().any(|n| n == &name));
        if !own && !tombstone && (!native || removed) {
            return Err(crate::namespaces::name_error(m, &name, crate::namespaces::unrepresented_message()));
        }
        clear_entry(m, owner, &name);
        if native {
            let list = &mut Rc::make_mut(&mut m.world.classes)[owner]["removed_native_methods"];
            if !list.is_array() { *list = json!([]); }
            list.as_array_mut().unwrap().push(json!(name));
        }
        let (receiver, hook) = hook_receiver(m, owner, "method_removed");
        let meta = m.world.owner(&receiver, &m.state)?;
        if let Some((rid, saved, entry)) = m.world.lookup(&meta, &hook, true, true, true, None)? {
            let closure = m.saved_closure(&saved, rid, &receiver, true)?;
            m.known_callback(Call {
                rid, receiver, args: vec![Value::Symbol(name.into())], closure, block: Value::Nil,
                entry: Some(entry), keywords: vec![], destination: 0,
            })?;
        } else {
            crate::dynamic::verify(m, &meta, &hook, true)?;
        }
    }
    Ok(())
}

fn clear_entry(m: &mut Machine, owner: &str, name: &str) {
    let class = &mut Rc::make_mut(&mut m.world.classes)[owner];
    for field in ["undefined_methods", "removed_native_methods"] {
        if let Some(names) = class[field].as_array_mut() { names.retain(|n| n != name); }
    }
    let key = format!("{owner}#{name}");
    m.world.request_method_owners.remove(&key);
    let snapshot = Rc::make_mut(&mut m.world.snapshot);
    for table in ["methods", "method_native_aliases", "method_visibility", "method_definition_names",
                  "method_closures", "method_definition_tokens"] {
        if let Some(rows) = snapshot[table].as_object_mut() { rows.remove(&key); }
    }
}

pub(crate) fn undefine(m: &mut Machine, owner: &str, name: &str) -> R<()> {
    prepare(m, owner)?;
    require_no_hook(m, owner, "method_undefined")?;
    if !crate::reflection::presence(&m.world, owner, name)?.0 {
        return Err(Failure::Ruby(Value::error("NameError")));
    }
    let class = Rc::make_mut(&mut m.world.classes).get_mut(owner).ok_or("method owner missing")?;
    if !class["undefined_methods"].is_array() {
        class["undefined_methods"] = json!([]);
    }
    class["undefined_methods"].as_array_mut().unwrap().push(json!(name));
    let snapshot = Rc::make_mut(&mut m.world.snapshot);
    let key = format!("{owner}#{name}");
    m.world.request_method_owners.remove(&key);
    for table in ["methods", "method_native_aliases", "method_visibility", "method_definition_names",
                  "method_closures", "method_definition_tokens"] {
        if let Some(rows) = snapshot[table].as_object_mut() {
            rows.remove(&key);
        }
    }
    Ok(())
}

fn source(m: &mut Machine, owner: &str, name: &str) -> R<(u64, Json, String)> {
    match m.world.lookup(owner, name, true, true, true, None) {
        Ok(Some(method)) => Ok(method),
        Ok(None) if !crate::reflection::presence(&m.world, owner, name)?.0 =>
            Err(crate::namespaces::name_error(m, name, crate::namespaces::unrepresented_message())),
        Ok(None) => crate::reflection::core_instance_body(m, owner, name, true)?
            .map(|(rid, entry)| (rid, Json::Null, entry))
            .ok_or_else(|| "alias requires a represented Ruby method".into()),
        Err(error) if error.starts_with("undefined_methods: ") =>
            Err(crate::namespaces::name_error(m, name, crate::namespaces::unrepresented_message())),
        Err(error) => Err(error.into()),
    }
}

pub(crate) fn attached_frozen(m: &Machine, owner: &str) -> bool {
    match m.world.request_singletons.get(owner) {
        Some(Value::Class(class)) => m.world.classes[class.as_ref()]["frozen"] == true,
        Some(Value::Local(id)) => m.state.frozen.contains(id),
        Some(value) if crate::expr::types(value) == Some(crate::expr::Types::BYTES) =>
            crate::string_mutability::frozen(m, value),
        _ => false,
    }
}

// A captured method table can only change in the input-independent prefix.
// The arena is shared by forks, so rejoining paths cannot restore eligibility.
fn static_edit(m: &Machine) -> bool {
    use crate::expr::Expr;
    let arena = m.expressions.borrow();
    let start = m.stack.first().map_or(0, |frame| frame.entry_expression as usize);
    if arena.runtime_branch_seen || m.native_frame.is_some() || !m.iterator_blocks.is_empty() || !m.effects.is_empty() {
        return false;
    }
    arena.nodes[start..].iter().all(|node| {
        let mut known = matches!(node, Expr::Copy { .. } | Expr::Encoded { request_input: false, .. }
            | Expr::ClassName { .. } | Expr::Apply { .. } | Expr::Select { .. });
        node.visit_inputs(|v| known &= match v {
            Value::Dynamic { id, .. } => id.0 as usize >= start,
            Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Symbol(_) |
            Value::Bytes(_) | Value::Class(_) => true,
            _ => false,
        });
        known
    })
}

pub(crate) fn editable(m: &Machine, owner: &str) -> bool {
    crate::namespaces::is_local(m, owner) || static_edit(m)
}

fn prepare(m: &mut Machine, owner: &str) -> R<()> {
    invalidate(m)?;
    let class = m.world.classes.get(owner).ok_or("method definition owner missing")?;
    if !editable(m, owner) {
        return Err("existing class method change depends on runtime execution".into());
    }
    if class["frozen"] == true || attached_frozen(m, owner) {
        return Err(Failure::Ruby(Value::error("FrozenError")));
    }
    Ok(())
}

fn hook_receiver(m: &Machine, owner: &str, hook: &str) -> (Value, String) {
    if let Some(target) = m.world.request_singletons.get(owner) {
        (target.clone(), format!("singleton_{hook}"))
    } else if let Some(target) = m.world.classes[owner]["singleton_of"].as_str() {
        (Value::Class(target.into()), format!("singleton_{hook}"))
    } else {
        (Value::Class(owner.into()), hook.to_owned())
    }
}

fn require_no_hook(m: &mut Machine, owner: &str, hook: &str) -> R<()> {
    let (receiver, hook) = hook_receiver(m, owner, hook);
    let meta = m.world.owner(&receiver, &m.state)?;
    if m.world.lookup(&meta, &hook, true, true, true, None)?.is_some() {
        return Err("method table change requires a modeled hook".into());
    }
    Ok(())
}

pub(crate) fn invalidate(m: &mut Machine) -> R<()> {
    if m.native_frame.is_some() || m.pure_array_callback || m.hash_callback {
        return Err("method table change requires an application continuation".into());
    }
    // Every request path starts from the captured dispatch table. Any proofs
    // and inlined calls derived before this change need to be checked again.
    if let Some(contracts) = &mut m.contracts {
        contracts.invalidate_dispatch();
    }
    m.source_transfers_enabled = false;
    m.pure_summaries = Default::default();
    // Earlier branch nodes still reference their admitted native bodies.
    // Keep those bodies and use source analysis after mutating dispatch.
    m.world.request_dispatch_changed = true;
    m.restart_reuse = None;
    Ok(())
}

fn install(
    m: &mut Machine, owner: &str, name: &str, rid: u64, closure: Json,
    definition: &str, visibility: &str,
) {
    let class = &mut Rc::make_mut(&mut m.world.classes)[owner];
    for field in ["undefined_methods", "removed_native_methods"] {
        if let Some(names) = class[field].as_array_mut() {
            names.retain(|stored| stored != name);
        }
    }
    let snapshot = Rc::make_mut(&mut m.world.snapshot);
    let key = format!("{owner}#{name}");
    snapshot["methods"][&key] = json!(rid);
    snapshot["method_closures"][&key] = closure;
    snapshot["method_visibility"][&key] = json!(visibility);
    snapshot["method_definition_names"][&key] = json!(definition);
    m.world.request_method_owners.remove(&key);
    for field in ["method_native_aliases", "method_definition_tokens"] {
        if let Some(rows) = snapshot[field].as_object_mut() {
            rows.remove(&key);
        }
    }
}

pub(crate) fn scope(m: &Machine) -> R<Option<(Value, String)>> {
    let mut frame = m.stack.last().ok_or("definition scope frame missing")?.frame.clone();
    let mut seen = std::collections::HashSet::new();
    while let Value::Local(id) = frame {
        if !seen.insert(id) {
            return Err("cyclic definition scope".into());
        }
        let fields = &m.state.object(&frame)?.ivars;
        if let Some(Value::Class(owner)) = fields.get("definition_owner") {
            return Ok(Some((frame, owner.to_string())));
        }
        if fields.contains_key("method_entry") {
            return Ok(None);
        }
        frame = fields.get("parent").cloned().unwrap_or(Value::Nil);
    }
    Ok(None)
}

fn visibility(m: &Machine, owner: &str) -> R<String> {
    let Some((frame, target)) = scope(m)? else {
        let main_definition = owner == "Object" && m.stack.last().is_some_and(|frame|
            frame.entry.is_none() && m.world.is_main(&frame.receiver));
        return Ok(if main_definition { "private" } else { "public" }.into());
    };
    if target != owner {
        return Ok("public".into());
    }
    Ok(match m.state.object(&frame)?.ivars.get("definition_visibility") {
        Some(Value::Symbol(visibility)) => visibility.to_string(),
        _ => "public".into(),
    })
}

pub(crate) fn set_visibility(m: &mut Machine, owner: &str, visibility: &str, args: &[Value]) -> R<()> {
    if m.world.classes[owner]["frozen"] == true {
        return Err(Failure::Ruby(Value::error("FrozenError")));
    }
    if args.is_empty() {
        let Some((frame, target)) = scope(m)? else {
            return Err("visibility without selectors requires a known class body".into());
        };
        if owner != target {
            return Err("visibility needs the current class body".into());
        }
        m.state = m.state.update_ivars(&frame, [("definition_visibility", Value::Symbol(visibility.into()))])?;
        return Ok(());
    }
    invalidate(m)?;
    for value in args {
        let selector = crate::class_objects::selector(m, value)?;
        if !crate::reflection::presence(&m.world, owner, &selector)?.0 {
            return Err(Failure::Ruby(Value::error("NameError")));
        }
        Rc::make_mut(&mut m.world.snapshot)["method_visibility"][format!("{owner}#{selector}")] = json!(visibility);
    }
    Ok(())
}
