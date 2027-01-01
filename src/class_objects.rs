//! Request-local class and module objects with source-known definition scopes.
use crate::{
    arrays::returning,
    builtins::Failure,
    dynamic::verify,
    expr::Types,
    machine::{Call, Machine, Step},
    value::Value,
};
use serde_json::{json, Value as Json};
use std::rc::Rc;

type R<T> = Result<T, Failure>;
pub(crate) const SINGLETON_SLOT: &str = "request_singleton";

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    block: &Value, implicit: bool, destination: usize,
) -> R<Option<Step>> {
    if name == "include" && m.world.is_main(receiver) {
        if !crate::method_definitions::editable(m, "Object") {
            return Err("top-level inclusion requires input-independent composition".into());
        }
        verify(m, owner, name, implicit)?;
        let object = Value::Class("Object".into());
        let meta = m.world.owner(&object, &m.state)?;
        verify(m, &meta, name, false)?;
        mix(m, "Object", &object, name, args)?;
        return returning(m, object, destination);
    }
    if name == "singleton_class" {
        verify(m, owner, name, implicit)?;
        if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
        let scope = singleton(m, receiver)?;
        return returning(m, Value::Class(scope.into()), destination);
    }
    if name == "define_singleton_method" && matches!(receiver, Value::Symbol(_) | Value::Integer(_) | Value::Float(_))
        && args.len() == 1 && *block != Value::Nil {
        verify(m, owner, name, implicit)?;
        return Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text("can't define singleton"))));
    }
    if name == "extend" && matches!(receiver, Value::Integer(_) | Value::Symbol(_) | Value::Float(_)) {
        verify(m, owner, name, implicit)?;
        return Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text("can't define singleton"))));
    }
    if name == "extend" && (matches!(receiver, Value::Local(_)) ||
        matches!(receiver, Value::Class(name) if crate::namespaces::is_local(m, name)))
    {
        verify(m, owner, name, implicit)?;
        let target = singleton(m, receiver)?;
        mix(m, &target, receiver, name, args)?;
        return returning(m, receiver.clone(), destination);
    }
    if name == "define_singleton_method" && matches!(receiver, Value::Class(_) | Value::Local(_)) {
        verify(m, owner, name, implicit)?;
        let target = singleton(m, receiver)?;
        return define_method(m, &target, args, block, destination);
    }
    let Value::Class(target) = receiver else { return Ok(None) };
    match name {
        "dup" | "clone" => {
            verify(m, owner, name, implicit)?;
            if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
            let value = crate::class_copy::namespace(m, target, name)?;
            returning(m, value, destination)
        }
        "new" if matches!(target.as_ref(), "Class" | "Module") => {
            verify(m, owner, name, implicit)?;
            new_class(m, target, args, block, destination).map(Some)
        }
        "class_eval" | "module_eval" if *block == Value::Nil && args.len() == 1 => {
            verify(m, owner, name, implicit)?;
            crate::generated_code::definitions(m, target, &args[0], destination).map(Some)
        }
        "class_eval" | "module_eval" if *block != Value::Nil => {
            verify(m, owner, name, implicit)?;
            if !args.is_empty() {
                return Err(error("ArgumentError"));
            }
            execute_block(receiver.clone(), target.to_string(), block, vec![receiver.clone()], None, destination)
                .map(Some)
        }
        "attached_object" | "subclasses" => {
            verify(m, owner, name, implicit)?;
            if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
            if name == "attached_object" {
                let result = if let Some(value) = m.world.request_singletons.get(target.as_ref()) {
                    value.clone()
                } else if let Some(attached) = m.world.classes[target.as_ref()]["singleton_of"].as_str() {
                    if m.world.classes.contains_key(attached) {
                        Value::Class(attached.into())
                    } else { return Err("singleton attachment was not captured".into()); }
                } else {
                    return Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text("not a singleton class"))));
                };
                return returning(m, result, destination);
            }
            if !crate::namespaces::is_local(m, target) || m.world.classes[target.as_ref()]["module"] == true {
                return Err("subclasses needs a request-local class".into());
            }
            let id = &m.world.classes[target.as_ref()]["id"];
            let mut direct = m.world.request_classes.iter().filter_map(|child| {
                let row = &m.world.classes[child];
                (row["super"] == *id && row["module"] != true && row["singleton_of"].is_null()
                    && !m.world.request_singletons.contains_key(child))
                    .then(|| (row["id"].as_u64(), Value::Class(child.as_str().into())))
            }).collect::<Vec<_>>();
            direct.sort_by_key(|(id, _)| std::cmp::Reverse(*id));
            let (value, state) = m.state.allocate("Array", "Array", Default::default(),
                direct.into_iter().map(|(_, value)| value).collect());
            m.state = state;
            returning(m, value, destination)
        }
        "singleton_class?" => {
            verify(m, owner, name, implicit)?;
            if !args.is_empty() {
                return Err(error("ArgumentError"));
            }
            let singleton = m.world.request_singletons.contains_key(target.as_ref())
                || !m.world.classes[target.as_ref()]["singleton_of"].is_null();
            returning(m, Value::Bool(singleton), destination)
        }
        "ancestors" => {
            verify(m, owner, name, implicit)?;
            if !args.is_empty() {
                return Err(error("ArgumentError"));
            }
            let items = m.world.ancestors(target)?.into_iter().map(|class| Value::Class(class.into())).collect();
            array(m, items, destination)
        }
        "include?" | "included_modules" if crate::namespaces::is_local(m, target) => {
            verify(m, owner, name, implicit)?;
            let modules = m.world.ancestors(target)?.into_iter().filter(|ancestor| {
                ancestor != target.as_ref() && m.world.classes[ancestor]["module"] == true
            }).collect::<Vec<_>>();
            match (name, args) {
                ("include?", [candidate]) => {
                    let module = crate::namespaces::as_namespace(candidate)?;
                    if m.world.classes[module]["module"] != true { return Err(error("TypeError")); }
                    returning(m, Value::Bool(modules.iter().any(|other| other == module)), destination)
                }
                ("included_modules", []) => array(m, modules.into_iter().map(|name| Value::Class(name.into())).collect(), destination),
                _ => Err(error("ArgumentError")),
            }
        }
        "method_defined?" => {
            verify(m, owner, name, implicit)?;
            let [selector_arg] = args else { return Err(error("ArgumentError")); };
            if matches!(selector_arg, Value::Dynamic { types: Types::BYTES | Types::SYMBOL, .. })
                && m.expressions.borrow().literal_bytes(selector_arg).is_none()
            {
                let value = computed_method_defined(m, target, selector_arg)?;
                return returning(m, value, destination);
            }
            let selector = selector(m, selector_arg)?;
            if m.world.dispatch_unchanged() && m.world.classes[target.as_ref()]["instance_names"].is_object() {
                let present = initialized_names(m, target, selector.as_bytes())?.contains(selector.as_str());
                return returning(m, Value::Bool(present), destination);
            }
            let (present, visibility) = crate::reflection::presence(&m.world, target, &selector)?;
            if !present && !crate::namespaces::is_local(m, target) && selector != "new" {
                return Err("absence of an initialized method needs a complete method table".into());
            }
            returning(m, Value::Bool(present && visibility != "private"), destination)
        }
        "module_function" if crate::namespaces::is_local(m, target) => {
            verify(m, owner, name, implicit)?;
            if m.world.classes[target.as_ref()]["module"] != true {
                return Err(error("TypeError"));
            }
            if !args.is_empty() {
                let singleton = singleton(m, receiver)?;
                for arg in args {
                    let Value::Symbol(name) = arg else {
                        return Err("module_function requires a source-known symbol".into());
                    };
                    crate::method_definitions::module_function(m, target, &singleton, name)?;
                }
            }
            returning(m, receiver.clone(), destination)
        }
        "remove_method" if crate::method_definitions::editable(m, target) => {
            verify(m, owner, name, implicit)?;
            crate::method_definitions::remove(m, target, args)?;
            returning(m, receiver.clone(), destination)
        }
        "undef_method" if crate::namespaces::is_local(m, target) => {
            verify(m, owner, name, implicit)?;
            for name in args {
                let name = selector(m, name)?;
                crate::method_definitions::undefine(m, target, &name)?;
            }
            returning(m, Value::Nil, destination)
        }
        "include" | "prepend" if !crate::method_definitions::editable(m, target) => {
            return Err("existing class composition depends on runtime execution".into());
        }
        "include" | "prepend" => {
            verify(m, owner, name, implicit)?;
            mix(m, target, receiver, name, args)?;
            returning(m, receiver.clone(), destination)
        }
        "alias_method" => {
            if !crate::method_definitions::editable(m, target) {
                return Err("existing class alias depends on runtime execution".into());
            }
            verify(m, owner, name, implicit)?;
            let [new, old] = args else { return Err(error("ArgumentError")) };
            let new = selector(m, new)?;
            let old = selector(m, old)?;
            crate::method_definitions::alias(m, target, &new, &old)?;
            returning(m, receiver.clone(), destination)
        }
        "define_method" => {
            if !crate::method_definitions::editable(m, target) {
                return Err("existing class method change depends on runtime execution".into());
            }
            verify(m, owner, name, implicit)?;
            define_method(m, target, args, block, destination)
        }
        "attr" | "attr_reader" | "attr_writer" | "attr_accessor" if crate::method_definitions::editable(m, target) => {
            verify(m, owner, name, implicit)?;
            for write in [false, true] {
                if (write && matches!(name, "attr" | "attr_reader")) || (!write && name == "attr_writer") {
                    continue;
                }
                for key in args {
                    let key = selector(m, key)?;
                    if !identifier(&key) {
                        return Err(error("NameError"));
                    }
                    make_accessor(m, target, &key, write, None)?;
                }
            }
            returning(m, Value::Nil, destination)
        }
        "private" | "public" | "protected" if crate::method_definitions::editable(m, target) => {
            verify(m, owner, name, implicit)?;
            crate::method_definitions::set_visibility(m, target, name, args)?;
            returning(m, receiver.clone(), destination)
        }
        "freeze" | "frozen?" if m.world.request_classes.contains(target.as_ref()) => {
            verify(m, owner, name, implicit)?;
            if !args.is_empty() {
                return Err(error("ArgumentError"));
            }
            let result = if name == "freeze" {
                crate::method_definitions::invalidate(m)?;
                Rc::make_mut(&mut m.world.classes)[target.as_ref()]["frozen"] = json!(true);
                receiver.clone()
            } else {
                Value::Bool(m.world.classes[target.as_ref()]["frozen"] == true
                    || crate::method_definitions::attached_frozen(m, target))
            };
            returning(m, result, destination)
        }
        _ => Ok(None),
    }
}

fn define_method(
    m: &mut Machine, target: &str, args: &[Value], block: &Value, destination: usize,
) -> R<Option<Step>> {
    let (name, body) = match args {
        [name] if *block != Value::Nil => (selector(m, name)?, block),
        [name, value] => (selector(m, name)?, value),
        [_] => return Err(error("ArgumentError")),
        _ => return Err(error("ArgumentError")),
    };
    let Value::Block { rid, .. } = body else { return Err(error("TypeError")) };
    let rid = *rid;
    if !crate::namespaces::is_local(m, target) {
        check_static_captures(m, body)?;
    }
    let closure = register_closure(m, target, body.clone())?;
    let step = crate::method_definitions::define_with_hook(
        m, target, &name, rid, closure, destination,
    )?;
    match step {
        Some(step) => Ok(Some(step)),
        None => returning(m, Value::Symbol(name.into()), destination),
    }
}

fn new_class(m: &mut Machine, target: &str, args: &[Value], block: &Value, destination: usize) -> R<Step> {
    let module = target == "Module";
    let parent = if module {
        if !args.is_empty() {
            return Err(error("ArgumentError"));
        }
        None
    } else {
        let parent = match args {
            [] => "Object",
            [Value::Class(name)] if m.world.classes.get(name.as_ref()).is_some_and(|row| {
                row["module"] != true && row["singleton_of"].is_null()
            }) => name.as_ref(),
            [_] => return Err(error("TypeError")),
            _ => return Err(error("ArgumentError")),
        };
        if parent == "Class" {
            return Err(error("TypeError"));
        }
        Some(parent)
    };
    verify(m, target, "initialize", true)?;
    let class = allocate(m, if module { "module" } else { "class" }, parent, module)?;
    let value = Value::Class(class.as_str().into());
    if let Some(parent) = parent {
        crate::namespaces::notify(m, parent, "inherited", value.clone())?;
    }
    if *block == Value::Nil {
        return returning(m, value, destination)?.ok_or("class construction continuation missing".into());
    }
    execute_block(value.clone(), class, block, vec![value.clone()], Some(value), destination)
}

pub(crate) fn execute_block(
    receiver: Value, owner: String, block: &Value, args: Vec<Value>, result: Option<Value>, destination: usize,
) -> R<Step> {
    let Value::Block { rid, .. } = block else {
        return Err("definition scope needs a lexical Ruby block".into());
    };
    Ok(Step::DefinitionScope(Call {
        rid: *rid, receiver, args, closure: block.clone(), block: Value::Nil,
        entry: None, keywords: vec![], destination,
    }, owner, result))
}

pub(crate) fn execution_send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value], block: &Value,
    keywords: &[(Value, Value)], implicit: bool, destination: usize,
) -> R<Option<Step>> {
    let scope = match (name, receiver) {
        ("instance_exec", _) => None,
        ("instance_eval", Value::Class(_) | Value::Local(_)) if *block != Value::Nil => None,
        ("class_exec" | "module_exec", Value::Class(target)) => Some(target.to_string()),
        _ => return Ok(None),
    };
    verify(m, owner, name, implicit)?;
    if *block == Value::Nil {
        return Err(Failure::Ruby(Value::error_with_message("ArgumentError", Value::text("no block given"))));
    }
    let Value::Block { rid, .. } = block else {
        return Err("execution scope needs a lexical Ruby block".into());
    };
    // Both forms rebind self. Only a block that actually uses its
    // definition target needs a singleton class (and dispatch invalidation).
    let args = if name == "instance_eval" {
        if !args.is_empty() || !keywords.is_empty() { return Err(error("ArgumentError")); }
        vec![receiver.clone()]
    } else {
        args.to_vec()
    };
    let call = Call {
        rid: *rid, receiver: receiver.clone(), args, closure: block.clone(),
        block: Value::Nil, entry: None, keywords: keywords.to_vec(), destination,
    };
    if let Some(scope) = scope { return Ok(Some(Step::DefinitionScope(call, scope, None))); }
    if uses_definition_target(m, *rid)? {
        if matches!(receiver, Value::Integer(_) | Value::Float(_) | Value::Symbol(_)) {
            return Err(Failure::Ruby(Value::error("TypeError")));
        }
        let scope = singleton(m, receiver)?;
        return Ok(Some(Step::DefinitionScope(call, scope, None)));
    }
    Ok(Some(Step::Call(call)))
}

fn uses_definition_target(m: &Machine, root: u64) -> R<bool> {
    use crate::opcode::Opcode::{Alias, Block, Lambda, TargetClass, TargetDef, Undef};
    let mut records = vec![root];
    let mut seen = std::collections::HashSet::new();
    while let Some(id) = records.pop() {
        if !seen.insert(id) { continue; }
        let record = m.records.get(&id).ok_or("execution block record missing")?;
        for ins in &record.instructions {
            match ins.op {
                Alias | TargetClass | TargetDef | Undef => return Ok(true),
                Block | Lambda => records.push(record.children[ins.args[1] as usize]),
                _ => {}
            }
        }
    }
    Ok(false)
}

pub(crate) fn allocate(m: &mut Machine, kind: &str, parent: Option<&str>, module: bool) -> R<String> {
    crate::method_definitions::invalidate(m)?;
    let id = m.world.names.keys().copied().max().unwrap_or(0).checked_add(1)
        .ok_or("request class identity overflow")?;
    let parent = parent.map(|name| {
        m.world.classes.get(name).and_then(|row| row["id"].as_u64()).ok_or("request superclass missing")
    }).transpose()?;
    let name = format!("$request-{kind}-{id}");
    if m.world.classes.contains_key(&name) {
        return Err("request class key collision".into());
    }
    Rc::make_mut(&mut m.world.classes).insert(name.clone(), json!({
        "id": id, "super": parent, "module": module, "anonymous": true, "builtin": false,
    }));
    Rc::make_mut(&mut m.world.names).insert(id, name.clone());
    m.world.request_classes.insert(name.clone());
    Ok(name)
}

pub(crate) fn singleton(m: &mut Machine, receiver: &Value) -> R<String> {
    match receiver {
        Value::Nil | Value::Bool(_) => Ok(receiver.class().into()),
        Value::Integer(_) | Value::Float(_) | Value::Symbol(_) =>
            Err(Failure::Ruby(Value::error_with_message("TypeError", Value::text("can't define singleton")))),
        Value::Class(target) => {
            if let Some(owner) = m.world.classes[target.as_ref()]["singleton_class"].as_str() {
                crate::admission::validate_singleton(&m.world, owner)?;
                return Ok(owner.to_owned());
            }
            if !crate::namespaces::is_local(m, target) {
                if matches!(target.as_ref(), "Array" | "Hash" | "Range" | "String" | "TrueClass" | "FalseClass" | "NilClass") {
                    return native_metaclass(m, target);
                }
                return Err("initialized class needs a represented singleton attachment".into());
            }
            let frozen = m.world.classes[target.as_ref()]["frozen"] == true;
            let parent = if m.world.request_singletons.get(target.as_ref()).is_some_and(|object|
                crate::expr::types(object) == Some(Types::BYTES))
            {
                native_metaclass(m, "String")?
            } else {
                m.world.owner(receiver, &m.state)?
            };
            let owner = allocate(m, "singleton", Some(&parent), false)?;
            let classes = Rc::make_mut(&mut m.world.classes);
            if frozen { classes[&owner]["frozen"] = json!(true); }
            classes[&owner]["singleton_of"] = json!(target);
            classes[target.as_ref()]["singleton_class"] = json!(owner);
            m.world.request_singletons.insert(owner.clone(), receiver.clone());
            refresh_singleton_parents(m)?;
            Ok(owner)
        }
        Value::Local(id) => {
            if let Some(Value::Class(owner)) = m.state.object(receiver)?.site.get(SINGLETON_SLOT) {
                return Ok(owner.to_string());
            }
            let frozen = m.state.frozen.contains(id);
            let object = m.state.object(receiver)?;
            if !matches!(object.kind.as_str(), "Instance" | "BoundMethod" | "UnboundMethod" | "Hash") && !(frozen && object.kind == "Array") {
                return Err("singleton class needs an ordinary local object".into());
            }
            let parent = object.class.clone();
            let owner = allocate(m, "singleton", Some(&parent), false)?;
            if frozen { Rc::make_mut(&mut m.world.classes)[&owner]["frozen"] = json!(true); }
            m.state = m.state.update(receiver, |object| {
                object.site.insert(SINGLETON_SLOT.into(), Value::Class(owner.as_str().into()));
            })?;
            m.state.world_ivars.insert(
                Value::Class(owner.as_str().into()),
                indexmap::IndexMap::from([("$attached".into(), receiver.clone())]),
            );
            m.world.request_singletons.insert(owner.clone(), receiver.clone());
            Ok(owner)
        }
        Value::Dynamic { id, types: Types::BYTES }
            if matches!(m.expressions.borrow().nodes.get(id.0 as usize), Some(crate::expr::Expr::Copy { .. }))
                && !crate::string_mutability::shared(m, receiver) =>
        {
            if let Some(Value::Class(owner)) = m.state.world_ivars.get(receiver).and_then(|fields| fields.get(SINGLETON_SLOT)) {
                return Ok(owner.to_string());
            }
            let frozen = crate::string_mutability::frozen(m, receiver);
            let owner = allocate(m, "singleton", Some("String"), false)?;
            if frozen { Rc::make_mut(&mut m.world.classes)[&owner]["frozen"] = json!(true); }
            m.state.world_ivars.entry(receiver.clone()).or_default()
                .insert(SINGLETON_SLOT.into(), Value::Class(owner.as_str().into()));
            m.state.world_ivars.insert(Value::Class(owner.as_str().into()),
                indexmap::IndexMap::from([("$attached".into(), receiver.clone())]));
            m.world.request_singletons.insert(owner.clone(), receiver.clone());
            Ok(owner)
        }
        _ => Err("singleton class needs a represented request object".into()),
    }
}

// Boot captures may omit a native class's singleton table when it contains
// no Ruby bodies. Its native metaclass still participates in dispatch.
pub(crate) fn native_metaclass(m: &mut Machine, target: &str) -> R<String> {
    if let Some(owner) = m.world.classes[target]["singleton_class"].as_str() {
        crate::admission::validate_singleton(&m.world, owner)?;
        return Ok(owner.to_owned());
    }
    let name = format!("SingletonClass:{target}");
    let class = &m.world.classes[target];
    if !matches!(target, "Array" | "Hash" | "Range" | "String" | "TrueClass" | "FalseClass" | "NilClass")
        || class["builtin"] != true || m.world.classes.contains_key(&name)
        || class["super"].as_u64().and_then(|id| m.world.names.get(&id))
            .is_none_or(|parent| parent != "Object")
    {
        return Err("native metaclass layout cannot be established".into());
    }
    let parent = m.world.classes["Object"]["singleton_class"].as_str().ok_or("Object metaclass missing")?;
    crate::admission::validate_singleton(&m.world, parent)?;
    let parent = m.world.classes[parent]["id"].as_u64().ok_or("Object metaclass identity missing")?;
    crate::method_definitions::invalidate(m)?;
    let id = m.world.names.keys().copied().max().unwrap_or(0).checked_add(1)
        .ok_or("native metaclass identity overflow")?;
    let classes = Rc::make_mut(&mut m.world.classes);
    classes.insert(name.clone(), json!({
        "id": id, "super": parent, "module": false, "anonymous": true,
        "builtin": true, "singleton_of": target,
    }));
    classes[target]["singleton_class"] = json!(name);
    Rc::make_mut(&mut m.world.names).insert(id, name.clone());
    Ok(name)
}

fn refresh_singleton_parents(m: &mut Machine) -> R<()> {
    let parents = m.world.request_singletons.iter().filter_map(|(owner, target)| {
        let Value::Class(target) = target else { return None };
        let id = m.world.classes[target.as_ref()]["super"].as_u64()?;
        let parent = m.world.names.get(&id)?;
        Some((owner.clone(), parent.clone()))
    }).collect::<Vec<_>>();
    for (owner, parent) in parents {
        let parent = m.world.owner(&Value::Class(parent.into()), &m.state)?;
        let id = m.world.classes[&parent]["id"].as_u64().ok_or("singleton superclass identity missing")?;
        Rc::make_mut(&mut m.world.classes)[&owner]["super"] = json!(id);
    }
    Ok(())
}

fn mix(m: &mut Machine, target: &str, receiver: &Value, name: &str, args: &[Value]) -> R<()> {
    crate::method_definitions::invalidate(m)?;
    let field = if name == "prepend" { "prepends" } else { "includes" };
    let (add, notify) = match name {
        "prepend" => ("prepend_features", "prepended"),
        "extend" => ("extend_object", "extended"),
        _ => ("append_features", "included"),
    };
    for arg in args.iter().rev() {
        let Value::Class(module) = arg else { return Err(error("TypeError")) };
        if m.world.classes[module.as_ref()]["module"] != true {
            return Err(error("TypeError"));
        }
        if m.world.classes[target]["frozen"] == true || crate::method_definitions::attached_frozen(m, target) {
            return Err(error("FrozenError"));
        }
        if !crate::namespaces::is_local(m, target) {
            check_mixin_captures(m, module)?;
        }
        let meta = m.world.owner(arg, &m.state)?;
        if m.world.lookup(&meta, add, true, true, true, None)?.is_some()
            || (!crate::namespaces::is_local(m, module)
                && m.world.lookup(&meta, notify, true, true, true, None)?.is_some())
        {
            return Err("module composition needs a request-local feature hook".into());
        }
        if m.world.ancestors(module)?.iter().any(|ancestor| ancestor == target) {
            return Err(error("ArgumentError"));
        }
        let row = &m.world.classes[target];
        let mut present = false;
        for existing in row["prepends"].as_array().into_iter().flatten()
            .chain(row["includes"].as_array().into_iter().flatten())
        {
            let existing = existing.as_str().ok_or("invalid module ancestor")?;
            present |= m.world.ancestors(existing)?.iter().any(|ancestor| ancestor == module.as_ref());
        }
        if !present {
            let row = &mut Rc::make_mut(&mut m.world.classes)[target];
            if !row[field].is_array() {
                row[field] = json!([]);
            }
            row[field].as_array_mut().unwrap().insert(0, json!(module));
        }
        crate::namespaces::notify(m, module, notify, receiver.clone())?;
    }
    Ok(())
}

fn check_mixin_captures(m: &Machine, module: &str) -> R<()> {
    if m.world.request_closures.is_empty() { return Ok(()); }
    let owners = m.world.ancestors(module)?;
    for (entry, closure) in m.world.snapshot["method_closures"].as_object().into_iter().flatten() {
        let Some(id) = closure["request_closure"].as_u64() else { continue };
        if entry.split_once('#').is_some_and(|(owner, _)| owners.iter().any(|name| name == owner)) {
            let (owner, key) = m.world.request_closures.get(&id).ok_or("request closure missing")?;
            let body = m.state.world_ivars.get(owner).and_then(|fields| fields.get(key))
                .ok_or("request closure environment missing")?;
            check_static_captures(m, body)?;
        }
    }
    Ok(())
}

// Publishing a closure on a captured class requires input-independent bindings.
fn check_static_captures(m: &Machine, body: &Value) -> R<()> {
    use crate::opcode::Opcode::*;
    let Value::Block { rid, frame, .. } = body else { return Err(error("TypeError")) };
    let record = m.records.get(rid).ok_or("method closure body missing")?;
    let scalar = |v: &Value| matches!(v, Value::Nil | Value::Bool(_) | Value::Integer(_) |
        Value::Float(_) | Value::Symbol(_) | Value::Bytes(_) | Value::Class(_))
        || m.expressions.borrow().literal_content(v).is_some();
    if !record.children.is_empty() {
        return Err("existing class method needs a closed lexical body".into());
    }
    for ins in &record.instructions {
        match (&ins.op, ins.args.as_ref()) {
            (GetUpvar | SetUpvar, [_, slot, depth]) => {
                let v = crate::capture::read(&m.state, *frame, *depth as usize, *slot as usize)?;
                if !scalar(&v) && !matches!(&v, Value::Local(id) if !m.state.runtime_arrays.contains_key(id) &&
                    m.state.object(&v).is_ok_and(|o| o.kind == "Array" && o.class == "Array"
                        && o.ivars.is_empty() && o.data.iter().all(&scalar))) {
                    return Err("existing class method captures a runtime value".into());
                }
            }
            (ArgumentArray | BlockPush, _) => return Err("existing class method needs closed arguments".into()),
            _ => {}
        }
    }
    Ok(())
}

fn register_closure(m: &mut Machine, owner: &str, block: Value) -> R<Json> {
    crate::method_definitions::invalidate(m)?;
    let id = m.world.request_closures.len() as u64;
    let key = format!("$request-closure-{id}");
    let owner = Value::Class(owner.into());
    let mut fields = m.state.world_ivars.get(&owner).cloned().unwrap_or_default();
    fields.insert(key.clone(), block);
    m.state.world_ivars.insert(owner.clone(), fields);
    m.world.request_closures.insert(id, (owner, key));
    Ok(json!({"request_closure": id}))
}

// Each captured row describes effective visibility relative to its parent.
// Record all rows on the path, including misses, for incremental relinking.
fn initialized_names<'a>(m: &'a Machine, target: &str, prefix: &[u8]) -> R<std::collections::BTreeSet<&'a str>> {
    if !m.world.dispatch_unchanged() {
        return Err("computed method_defined? needs a stable method table".into());
    }
    let mut names = std::collections::BTreeSet::new();
    let mut hidden = std::collections::BTreeSet::new();
    let mut owner = target;
    let mut seen = std::collections::BTreeSet::new();
    loop {
        if !seen.insert(owner) { return Err("cyclic method inventory".into()); }
        let class = m.world.classes.get(owner).ok_or("missing method owner")?;
        let row = &class["instance_names"];
        let added = row["add"].as_array().ok_or_else(|| format!("missing initialized method names for {owner}"))?;
        for name in added {
            let name = name.as_str().ok_or("invalid method spelling")?;
            if name.as_bytes().starts_with(prefix) && !hidden.contains(name) {
                names.insert(name);
            }
        }
        let Some(base) = row["base"].as_str() else { break };
        for name in row["hide"].as_array().ok_or("missing hidden names")? {
            hidden.insert(name.as_str().ok_or("invalid hidden name")?);
        }
        if class["super"].as_u64().and_then(|id| m.world.names.get(&id)).map(String::as_str) != Some(base) {
            return Err("initialized superclass changed".into());
        }
        owner = base;
    }
    Ok(names)
}

// Discard a spelling only when the immutable pieces rule it out. The
// budget bounds inspection of shared expression DAGs, never the set of
// possible names. An unknown fragment can match any remaining bytes.
fn possible_name(arena: &crate::expr::Expressions, value: &Value, name: &[u8], fuel: &mut u32) -> bool {
    use crate::expr::{Expr, PureOp};
    if *fuel == 0 || arena.mutable_string_content(value) { return true; }
    *fuel -= 1;
    if let Value::Symbol(symbol) = value { return symbol.as_bytes() == name; }
    if let Some(bytes) = arena.literal_bytes(value) { return bytes == name; }
    match arena.ordered_result(value) {
        Some(Expr::Select { yes, no, .. }) =>
            possible_name(arena, yes, name, fuel) || possible_name(arena, no, name, fuel),
        Some(Expr::Copy { value } | Expr::Encoded { value, .. }) =>
            possible_name(arena, value, name, fuel),
        Some(Expr::Apply { op: PureOp::StringSymbol, args }) =>
            possible_name(arena, &args[0], name, fuel),
        Some(Expr::Apply { op: PureOp::Concat, args }) => {
            if let Some(left) = arena.literal_bytes(&args[0]) {
                name.strip_prefix(left.as_slice()).is_some_and(|rest| possible_name(arena, &args[1], rest, fuel))
            } else if let Some(right) = arena.literal_bytes(&args[1]) {
                name.strip_suffix(right.as_slice()).is_some_and(|rest| possible_name(arena, &args[0], rest, fuel))
            } else { true }
        }
        _ => true,
    }
}

// A visible name is not evidence that its implementation is supported.
// Only prove membership here. send re-enters ordinary lookup on its actual
// receiver, with the original spelling, arguments, visibility and block.
fn computed_method_defined(m: &Machine, target: &str, key: &Value) -> R<Value> {
    use crate::expr::{Expr, PureOp};
    let mut arena = m.expressions.borrow_mut();
    let symbol = matches!(key, Value::Dynamic { types: Types::SYMBOL, .. });
    let text = match arena.ordered_result(key) {
        Some(Expr::Apply { op: PureOp::StringSymbol, args }) => &args[0],
        _ => key,
    };
    let prefix = arena.literal_prefix(text);
    let names = initialized_names(m, target, &prefix)?;
    // Keep the disjunction as data until a consumer actually needs a
    // concrete name. The false arm has no positive name fact.
    let mut result = Value::Bool(false);
    for name in names.into_iter().rev() {
        if !possible_name(&arena, key, name.as_bytes(), &mut 64) { continue; }
        let literal = if symbol { Value::Symbol(name.into()) } else { Value::text(name) };
        let test = arena.apply(PureOp::Equal, vec![key.clone(), literal], Types::BOOL);
        result = arena.select(test, Value::Bool(true), result)?;
    }
    Ok(result)
}

pub(crate) fn selector(m: &Machine, value: &Value) -> R<String> {
    if let Value::Symbol(name) = value {
        return Ok(name.to_string());
    }
    if let Some(bytes) = m.expressions.borrow().literal_bytes(value) {
        return String::from_utf8(bytes).map_err(|_| error("NameError"));
    }
    let may_be_name = match value {
        Value::Dynamic { types, .. } => types.0 == 0 || types.contains(Types::BYTES),
        Value::Saved(id) => m.world.objects.get(id).ok_or("saved method name missing")?["kind"] == "String",
        Value::Local(_) => m.state.object(value)?.kind == "String",
        Value::Pointer { .. } | Value::Record(..) => true,
        _ => false,
    };
    if may_be_name {
        return Err("method name must be a compile-time-known Symbol or String".into());
    }
    Err(error("TypeError"))
}

pub(crate) fn identifier(name: &str) -> bool {
    let mut bytes = name.bytes();
    let letter = |byte: u8| byte.is_ascii_alphabetic() || byte == b'_' || !byte.is_ascii();
    bytes.next().is_some_and(letter) && bytes.all(|byte| letter(byte) || byte.is_ascii_digit())
}

pub(crate) fn make_accessor(m: &mut Machine, owner: &str, name: &str, write: bool, slot: Option<usize>) -> R<()> {
    let key = crate::generated_code::Synthetic::Accessor(owner.into(), name.into(), write, slot);
    let id = m.generated_code.borrow_mut().synthetic(m, key, 1)?;
    let ops = if write {
        json!([
            {"pc":0,"op":"ENTER","args":[262144]},
            {"pc":4,"op":"SETIV","args":[1,0]},
            {"pc":7,"op":"RETURN","args":[1]}
        ])
    } else {
        json!([
            {"pc":0,"op":"ENTER","args":[0]},
            {"pc":4,"op":"GETIV","args":[1,0]},
            {"pc":7,"op":"RETURN","args":[1]}
        ])
    };
    let record = serde_json::from_value(json!({
        "id": id, "nregs": 3, "nlocals": 2, "ilen": 9, "instructions": ops,
        "symbols": [slot.map_or_else(|| format!("@{name}"), |i| format!("$struct:{i}"))],
    })).map_err(|err| err.to_string())?;
    m.world.records.insert(id, Rc::new(serde_json::to_value(&record).map_err(|err| err.to_string())?));
    m.records.insert(id, Rc::new(record));
    let name = if write { format!("{name}=") } else { name.to_owned() };
    crate::method_definitions::define_accessor(m, owner, &name, id)
}

fn array(m: &mut Machine, items: Vec<Value>, destination: usize) -> R<Option<Step>> {
    let (value, state) = m.state.allocate("Array", "Array", Default::default(), items);
    m.state = state;
    returning(m, value, destination)
}

fn error(class: &str) -> Failure {
    Failure::Ruby(Value::error(class))
}

pub(crate) fn inaccessible(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: Vec<Value>,
    keywords: Vec<(Value, Value)>,
) -> R<Step> {
    let visibility = m.world.ancestor_chain(owner)?.iter()
        .find_map(|scope| m.world.snapshot["method_visibility"][format!("{scope}#{name}")].as_str())
        .filter(|visibility| matches!(*visibility, "private" | "protected"))
        .ok_or("method visibility is missing")?;
    let label = crate::native_error_messages::receiver_type(m, receiver, owner);
    let message = label.map_or_else(crate::namespaces::unrepresented_message, |label|
        Value::text(&format!("{visibility} method '{name}' called for {label}")));
    Err(Failure::Ruby(crate::exceptions::record_missing(
        m, Value::error_with_message("NoMethodError", message), name, args, keywords,
    )?))
}
