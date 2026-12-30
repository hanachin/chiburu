//! A Method captures a body and its lexical environment at lookup time.
use crate::{
    arrays::returning, builtins::Failure, dynamic::verify, machine::{Call, Machine, Step}, value::Value,
};
use serde_json::Value as Json;
use std::{rc::Rc, sync::OnceLock};

type R<T> = Result<T, Failure>;
type Keywords = Vec<(Value, Value)>;

#[derive(Clone, PartialEq)]
enum Body {
    Ruby(u64, Value),
    Native,
    Missing,
}

#[derive(Clone)]
struct Method {
    owner: Rc<str>,
    name: Rc<str>,
    selected_from: Rc<str>,
    definition: Rc<str>,
    receiver: Option<Value>,
    body: Body,
}

impl Method {
    fn allocate(self, m: &mut Machine) -> Value {
        let (code, closure) = match self.body {
            Body::Ruby(rid, closure) => (Value::Integer(rid.into()), closure),
            Body::Native => (Value::int(-1), Value::Nil),
            Body::Missing => (Value::int(-2), Value::Nil),
        };
        let kind = if self.receiver.is_some() { "BoundMethod" } else { "UnboundMethod" };
        let class = if self.receiver.is_some() { "Method" } else { "UnboundMethod" };
        let (value, state) = m.state.allocate(class, kind, Default::default(), vec![
            Value::Class(self.owner), Value::Symbol(self.name), Value::Class(self.selected_from),
            Value::Symbol(self.definition), self.receiver.unwrap_or(Value::Nil), code, closure,
        ]);
        m.state = state;
        value
    }

    fn read(m: &mut Machine, method: &Value, bound: bool) -> R<Self> {
        if let Value::Saved(id) = method {
            if m.state.forbidden_saved_reads.contains(method) {
                return Err("saved Method excluded from analyzed body".into());
            }
            let saved = m.world.saved_method(*id, bound)?;
            let value = &m.world.objects[id]["method_value"];
            let receiver = bound.then(|| m.world.decode(&value["receiver"])).transpose()?;
            let metadata = (saved.owner.to_owned(), saved.selector.to_owned(),
                value["original_name"].as_str().unwrap_or(saved.selector).to_owned(),
                saved.rid, saved.closure.clone());
            let closure = m.saved_closure(&metadata.4, metadata.3, receiver.as_ref().unwrap_or(&Value::Nil), true)?;
            return Ok(Self {
                owner: metadata.0.as_str().into(), selected_from: metadata.0.into(), name: metadata.1.into(),
                definition: metadata.2.into(), receiver, body: Body::Ruby(metadata.3, closure),
            });
        }
        let object = m.state.object(method)?;
        let [Value::Class(owner), Value::Symbol(name), Value::Class(selected_from),
            Value::Symbol(definition), receiver, code, closure] = object.data.as_slice() else {
            return Err("invalid Method fields".into());
        };
        if object.kind != if bound { "BoundMethod" } else { "UnboundMethod" } {
            return Err("wrong Method storage kind".into());
        }
        let body = match code.small()? {
            -1 => Body::Native,
            -2 => Body::Missing,
            id => Body::Ruby(u64::try_from(id).map_err(|_| "invalid Method record")?, closure.clone()),
        };
        Ok(Self {
            owner: owner.clone(), name: name.clone(), selected_from: selected_from.clone(),
            definition: definition.clone(), receiver: bound.then(|| m.resolve(receiver)), body,
        })
    }
}

fn native_metadata(owner: &str, name: &str) -> Option<&'static Json> {
    static CATALOG: OnceLock<Json> = OnceLock::new();
    CATALOG.get_or_init(|| serde_json::from_str(include_str!("contracts/mruby_native_methods.json"))
        .expect("pinned C method metadata")).get(owner)?.get(name)
}

fn same_receiver(m: &Machine, left: &Value, right: &Value) -> R<Value> {
    if left == right { return Ok(Value::Bool(true)); }
    if crate::expr::types(left) == Some(crate::expr::Types::BYTES)
        && crate::expr::types(right) == Some(crate::expr::Types::BYTES) {
        return Ok(m.expressions.borrow_mut().intern(
            crate::expr::Expr::SamePointer { left: left.clone(), right: right.clone() },
            crate::expr::Types::BOOL));
    }
    if matches!(left, Value::Dynamic { .. } | Value::Pointer { .. })
        || matches!(right, Value::Dynamic { .. } | Value::Pointer { .. }) {
        return Err("Method equality needs a represented receiver identity".into());
    }
    Ok(Value::Bool(false))
}

fn select(
    m: &mut Machine, scopes: &[String], selector: &str, receiver: Option<&Value>, root: &str,
) -> R<Option<Method>> {
    for scope in scopes {
        let key = format!("{scope}#{selector}");
        let row = &m.world.classes[scope];
        let has = |set: &str| row[set].as_array().is_some_and(|names| names.iter().any(|name| name == selector));
        if has("undefined_methods") { return Ok(None); }
        if has("removed_native_methods") { continue; }
        let opaque = has("native_methods");
        let builtin = row["builtin"] == true;
        let found = match m.world.lookup(scope, selector, true, true, true, Some(std::slice::from_ref(scope))) {
            Err(error) if error.starts_with("native alias: ") => {
                let entry = error.trim_start_matches("native alias: ");
                let binding = &m.world.snapshot["method_native_aliases"][entry];
                let owner = binding["owner"].as_str().ok_or("native alias owner missing")?;
                let name = binding["name"].as_str().ok_or("native alias selector missing")?;
                if owner != scope || !crate::method_definitions::modeled_native(owner, name) {
                    return Err("Method lookup requires a represented native alias".into());
                }
                let definition = native_metadata(owner, name).and_then(Json::as_str).unwrap_or(name);
                return Ok(Some(Method { owner: owner.into(), name: selector.into(),
                    selected_from: root.into(), definition: definition.into(), receiver: receiver.cloned(), body: Body::Native }));
            }
            result => result?,
        };
        let mut definition = m.world.snapshot["method_definition_names"][&key]
            .as_str().unwrap_or(selector).to_owned();
        let body = match found {
            Some((rid, saved, _)) if m.world.snapshot["core_methods"][&key].as_u64() != Some(rid) => {
                let closure = m.saved_closure(&saved, rid, receiver.unwrap_or(&Value::Nil), true)?;
                Body::Ruby(rid, closure)
            }
            _ if let Some(metadata) = native_metadata(scope, selector) => {
                // BasicObject was absent in early baseline captures. Its
                // native bindings are pinned by the mruby method table.
                let admission = if scope == "BasicObject" && builtin
                    && m.contracts.as_ref().is_some_and(|c| !c.baseline_class(scope))
                { "Object" } else { scope };
                verify(m, admission, selector, true)?;
                if let Some(canonical) = metadata.as_str() { definition = canonical.to_owned(); }
                Body::Native
            }
            Some((rid, saved, _)) => {
                verify(m, scope, selector, true)?;
                Body::Ruby(rid, m.saved_closure(&saved, rid, receiver.unwrap_or(&Value::Nil), true)?)
            }
            None if let Some(rid) = m.world.snapshot["core_methods"][&key].as_u64() => {
                verify(m, scope, selector, true)?;
                Body::Ruby(rid, Value::Nil)
            }
            None if opaque => return Err("Method needs its native definition contract".into()),
            None => continue,
        };
        return Ok(Some(Method { owner: scope.as_str().into(), name: selector.into(),
            selected_from: root.into(), definition: definition.into(), receiver: receiver.cloned(), body }));
    }
    if scopes.iter().any(|scope| scope == "Object") && legacy_basic_object(m)
        && crate::reflection::presence_in(&m.world, scopes, selector)?.0
    {
        if let Some(definition) = native_metadata("BasicObject", selector).and_then(Json::as_str) {
            verify(m, "Object", selector, true)?;
            return Ok(Some(Method { owner: "BasicObject".into(), name: selector.into(),
                selected_from: root.into(), definition: definition.into(), receiver: receiver.cloned(), body: Body::Native }));
        }
    }
    Ok(None)
}

fn legacy_basic_object(m: &Machine) -> bool {
    !m.world.classes.contains_key("BasicObject") && m.world.classes["Object"]["super"].is_null()
}

fn singleton(m: &Machine, owner: &str) -> bool {
    m.world.request_singletons.contains_key(owner) || !m.world.classes[owner]["singleton_of"].is_null()
}

fn name_error(m: &mut Machine, owner: &str, name: &str, singleton_only: bool) -> Failure {
    let row = &m.world.classes[owner];
    let display = row["display_name"].as_str().unwrap_or(owner);
    let message = if row["anonymous"] == true || singleton(m, owner) || singleton_only {
        crate::namespaces::unrepresented_message()
    } else {
        Value::text(&format!("undefined method '{name}' for class '{display}'"))
    };
    crate::namespaces::name_error(m, name, message)
}

fn find(m: &mut Machine, receiver: &Value, owner: &str, selector: &str, operation: &str) -> R<Value> {
    let bound = operation != "instance_method";
    let root = if bound { owner } else {
        let Value::Class(class) = receiver else { return Err("instance_method needs a known class or module".into()) };
        class.as_ref()
    };
    let origins = m.world.ancestors(root)?;
    let singleton_only = operation == "singleton_method";
    let mut scopes = origins.as_slice();
    if singleton_only {
        if !singleton(m, root) { return Err(name_error(m, root, selector, true)); }
        let end = origins.iter().position(|scope| !singleton(m, scope) && m.world.classes[scope]["module"] != true)
            .unwrap_or(origins.len());
        scopes = &scopes[..end];
    }
    if let Some(method) = select(m, scopes, selector, bound.then_some(receiver), root)? {
        return Ok(method.allocate(m));
    }
    if !singleton_only && bound {
        if let Some((rid, saved, entry)) = crate::reflection::response_hook(&mut m.world, root)? {
            let closure = m.saved_closure(&saved, rid, receiver, true)?;
            let value = m.known_callback(Call {
                rid, receiver: receiver.clone(), args: vec![Value::Symbol(selector.into()), Value::Bool(true)],
                closure, block: Value::Nil, entry: Some(entry), keywords: vec![], destination: 0,
            })?;
            if m.resolve(&value).truth_known().ok_or("respond_to_missing? result not known in Method lookup")? {
                return Ok(Method { owner: root.into(), name: selector.into(), selected_from: root.into(),
                    definition: selector.into(), receiver: Some(receiver.clone()), body: Body::Missing }.allocate(m));
            }
        }
    }
    if !singleton_only && crate::reflection::presence(&m.world, root, selector)?.0 {
        return Err(format!("Method lookup needs the native binding {root}#{selector}").into());
    }
    Err(name_error(m, root, selector, singleton_only))
}

fn compatible(m: &Machine, method: &Method, receiver: &Value) -> R<()> {
    let owner = &method.owner;
    if m.world.classes[owner.as_ref()]["module"] == true { return Ok(()); }
    let actual = m.world.owner(receiver, &m.state)?;
    if owner.as_ref() == "BasicObject" && legacy_basic_object(m)
        && m.world.ancestor_chain(&actual)?.iter().any(|scope| scope == "Object")
    {
        return Ok(());
    }
    if m.world.ancestor_chain(&actual)?.iter().any(|ancestor| ancestor == owner.as_ref()) { return Ok(()); }
    if matches!(receiver, Value::Dynamic { types, .. } if *types == crate::expr::Types(0)) || matches!(receiver, Value::Pointer { .. }) {
        return Err("bind needs a known receiver class".into());
    }
    let row = &m.world.classes[owner.as_ref()];
    let message = if singleton(m, owner) {
        Value::text("singleton method called for a different object")
    } else if row["anonymous"] == true {
        crate::namespaces::unrepresented_message()
    } else {
        Value::text(&format!("bind argument must be an instance of {}", row["display_name"].as_str().unwrap_or(owner)))
    };
    Err(Failure::Ruby(Value::error_with_message("TypeError", message)))
}

fn invoke(
    m: &mut Machine, method: Method, args: Vec<Value>, block: Value, keywords: Keywords, dest: usize,
) -> R<Step> {
    let target = method.receiver.ok_or("unbound method invocation")?;
    let owner = m.world.owner(&target, &m.state)?;
    match method.body {
        Body::Ruby(rid, closure) => {
            // An alias keeps the original name for super even after its table entry is removed.
            let entry = format!("{}#{}", method.owner, method.definition);
            Ok(Step::Call(Call { rid, receiver: target, args, closure, block, entry: Some(entry),
                keywords, destination: dest }))
        }
        Body::Native => {
            if method.owner.as_ref() == "Integer"
                && native_metadata("Integer", "to_s").and_then(Json::as_str) == Some(&method.definition)
            {
                if !keywords.is_empty() { return Err("native Method needs positional arguments".into()); }
                return crate::integer_limits::native_to_s(m, &target, &args, dest);
            }
            if method.owner.as_ref() == "Kernel" && method.definition.as_ref() == "inspect" {
                verify(m, "Kernel", "inspect", false)?;
                let count = args.len() + usize::from(!keywords.is_empty());
                if count != 0 { return Err(crate::exceptions::wrong_arguments(count, 0)); }
                let value = crate::collection_text::default_inspect(m, &target)?
                    .ok_or("native Kernel inspection needs a represented object")?;
                return returning(m, value, dest)?.ok_or("native inspection continuation".into());
            }
            let chain = m.world.ancestors(&owner)?;
            let selected = select(m, &chain, &method.name, Some(&target), &owner)?;
            if !selected.is_some_and(|current| current.owner == method.owner && current.body == Body::Native
                && current.definition == method.definition) {
                return Err("captured native Method no longer has the selected dispatch".into());
            }
            m.call(target, &method.name, args, block, true, keywords, dest)
        }
        Body::Missing => crate::reflection::invoke_missing(m, target, &owner, &method.name, args, block, keywords, dest),
    }
}

// A bound Method normally retains its receiver. In a projected call it
// can be used for metadata only when the next intrinsic overwrites the
// same temporary. Do not admit callbacks through respond_to_missing?.
pub(crate) fn projected_metadata(
    m: &mut Machine, receiver: &Value, owner: &str, args: &[Value], implicit: bool, dest: usize,
) -> R<Option<Step>> {
    use crate::opcode::Opcode::{Send, SendZero};
    let [Value::Symbol(selector)] = args else { return Ok(None) };
    let Some(frame) = m.stack.last() else { return Ok(None) };
    let Some(send) = frame.record.instructions.get(frame.pc + 1) else { return Ok(None) };
    if dest < frame.record.nlocals || send.core_fixed.is_some() || send.core_operation.is_some()
        || frame.flow.protection.get(frame.pc) != frame.flow.protection.get(frame.pc + 1)
    { return Ok(None); }
    let symbol = match (&send.op, send.args.as_ref()) {
        (SendZero, [reg, symbol]) | (Send, [reg, symbol, 0]) if *reg == dest as i64 => *symbol,
        _ => return Ok(None),
    };
    let Some(query) = frame.record.symbols.get(symbol as usize).cloned() else { return Ok(None) };
    if !matches!(query.as_str(), "arity" | "name" | "parameters" | "source_location" | "owner")
        || !crate::exception_union::intrinsic(m, owner, "method", implicit)?
        || !crate::exception_union::intrinsic(m, "Method", &query, false)?
    { return Ok(None); }
    let scopes = m.world.ancestors(owner)?;
    let Some(method) = select(m, &scopes, selector, Some(receiver), owner)? else { return Ok(None) };
    verify(m, owner, "method", implicit)?;
    let value = method.allocate(m);
    returning(m, value, dest)
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, name: &str, args: &[Value],
    block: &Value, keywords: &[(Value, Value)], implicit: bool, dest: usize,
) -> R<Option<Step>> {
    if matches!(name, "method" | "instance_method" | "singleton_method") {
        // A dynamic receiver without a class contract cannot be used as a lookup root.
        if matches!(receiver, Value::Dynamic { types, .. } if !matches!(*types,
            crate::expr::Types::INT | crate::expr::Types::BYTES | crate::expr::Types::ARRAY
            | crate::expr::Types::HASH | crate::expr::Types::QUERY_PARAMS | crate::expr::Types::INDIFFERENT_HASH))
            || matches!(receiver, Value::Pointer { .. }) {
            return Err("Method lookup requires a known receiver class".into());
        }
        verify(m, owner, name, implicit)?;
        let [arg] = args else { return Err(crate::exceptions::wrong_arguments(args.len(), 1)); };
        if !keywords.is_empty() { return Err("Method lookup needs a source-known selector".into()); }
        let selector = crate::class_objects::selector(m, arg)?;
        let value = find(m, receiver, owner, &selector, name)?;
        return returning(m, value, dest);
    }
    if let Value::Class(class) = receiver {
        if matches!(class.as_ref(), "Method" | "UnboundMethod") && name == "new" {
            verify(m, owner, name, implicit)?;
            return Err(Failure::Ruby(Value::error("NoMethodError")));
        }
    }
    let bound = match receiver {
        Value::Local(_) => match m.state.object(receiver).map(|object| object.kind.as_str()) {
            Ok("BoundMethod") => true, Ok("UnboundMethod") => false, _ => return Ok(None),
        },
        Value::Saved(id) => match m.world.objects[id]["class"].as_str() {
            Some("Method") => true, Some("UnboundMethod") => false, _ => return Ok(None),
        },
        _ => return Ok(None),
    };
    let expected = match name {
        "call" | "[]" | "bind_call" => None,
        "==" | "eql?" | "bind" | "<<" | ">>" => Some(1),
        "name" | "owner" | "receiver" | "arity" | "parameters" | "source_location"
        | "super_method" | "unbind" | "clone" | "dup" | "to_proc" | "inspect" | "to_s" => Some(0),
        _ => return Ok(None),
    };
    if (bound && matches!(name, "bind" | "bind_call")) ||
        (!bound && matches!(name, "call" | "[]" | "unbind" | "receiver" | "to_proc" | "<<" | ">>")) {
        return Ok(None);
    }
    verify(m, owner, name, implicit)?;
    if let Some(n) = expected {
        if args.len() != n || !keywords.is_empty() {
            return Err(crate::exceptions::wrong_arguments(args.len() + usize::from(!keywords.is_empty()), n));
        }
    }
    let mut method = Method::read(m, receiver, bound)?;
    let value = match name {
        "call" | "[]" => return invoke(m, method, args.to_vec(), block.clone(), keywords.to_vec(), dest).map(Some),
        "bind_call" | "bind" => {
            let Some((target, tail)) = args.split_first() else { return Err(crate::exceptions::wrong_arguments(0, "1+")); };
            // A module's unbound method can also be bound to an object
            // which does not include the module, even after capture.
            compatible(m, &method, target)?;
            method.receiver = Some(target.clone());
            if name == "bind_call" {
                return invoke(m, method, tail.to_vec(), block.clone(), keywords.to_vec(), dest).map(Some);
            }
            method.allocate(m)
        }
        "receiver" => method.receiver.ok_or("Method receiver missing")?,
        "name" => Value::Symbol(method.name),
        "owner" if m.world.classes.contains_key(method.owner.as_ref()) => Value::Class(method.owner),
        "owner" => return Err("Method owner is absent from the capture".into()),
        "unbind" => { method.receiver = None; method.allocate(m) }
        "dup" | "clone" => {
            let frozen = match receiver {
                Value::Local(id) => m.state.frozen.contains(id),
                Value::Saved(id) => m.world.objects[id]["frozen"] == true,
                _ => false,
            };
            if singleton(m, owner) { return Err("method copy needs its singleton method table".into()); }
            let value = method.allocate(m);
            if name == "clone" && frozen { m.state = m.state.freeze(&value)?; }
            value
        }
        "==" | "eql?" => {
            let other = &args[0];
            if matches!(other, Value::Dynamic { types, .. } if types.0 == 0)
                || matches!(other, Value::Pointer { .. }) {
                return Err("Method comparison needs the class of its operand".into());
            }
            if m.world.owner(other, &m.state)? != if bound { "Method" } else { "UnboundMethod" } {
                Value::Bool(false)
            } else {
                let other = Method::read(m, other, bound)?;
                if method.owner != other.owner || method.body != other.body
                    || !matches!(method.body, Body::Ruby(..)) && method.definition != other.definition {
                    Value::Bool(false)
                } else if let (Some(a), Some(b)) = (method.receiver, other.receiver) {
                    same_receiver(m, &a, &b)?
                } else {
                    Value::Bool(true)
                }
            }
        }
        "arity" => Value::int(match method.body {
            Body::Ruby(rid, _) => crate::proc_support::arity(m, rid, true)?,
            _ => -1,
        }),
        "parameters" => match method.body {
            Body::Ruby(rid, _) => crate::proc_support::parameters(m, rid, true)?,
            Body::Native => array(m, vec![]),
            Body::Missing => {
                let row = array(m, vec![Value::Symbol("rest".into())]);
                array(m, vec![row])
            }
        },
        "source_location" => match method.body {
            Body::Ruby(rid, _) => crate::proc_support::source_location(m, rid),
            _ => Value::Nil,
        },
        "super_method" => {
            if method.body == Body::Missing { return returning(m, Value::Nil, dest); }
            if method.owner.as_ref() == "BasicObject" && legacy_basic_object(m) {
                return returning(m, Value::Nil, dest);
            }
            let chain = m.world.ancestors(&method.selected_from)?;
            let Some(index) = chain.iter().position(|scope| scope == method.owner.as_ref()) else {
                return Err("Method needs a known ancestry for super_method".into());
            };
            select(m, &chain[index + 1..], &method.name, method.receiver.as_ref(), &method.selected_from)?
                .map_or(Value::Nil, |target| target.allocate(m))
        }
        "to_proc" | "<<" | ">>" => {
            let entry = format!("Method#{name}");
            let rid = crate::iteration::selected_body(m, owner, &entry, 0)?;
            return Ok(Some(Step::Call(Call {
                rid, receiver: receiver.clone(), closure: Value::Nil, block: block.clone(), args: args.to_vec(),
                entry: Some(entry), keywords: vec![], destination: dest,
            })));
        }
        "inspect" | "to_s" => describe(m, &method, bound)?,
        _ => unreachable!(),
    };
    returning(m, value, dest)
}

fn describe(m: &mut Machine, method: &Method, bound: bool) -> R<Value> {
    let label = |class: &str| -> R<String> {
        if class == "BasicObject" && legacy_basic_object(m) { return Ok(class.into()); }
        crate::collection_text::class_inspect_text(m, class)?
            .ok_or_else(|| "Method inspection needs an established class name".into())
    };
    let owner = label(&method.owner)?;
    let root = label(&method.selected_from)?;
    let prefix = if root == owner { owner } else { format!("{root}({owner})") };
    let class = if bound { "Method" } else { "UnboundMethod" };
    let mut text = format!("#<{class}: {prefix}#{}", method.name);
    if matches!(method.body, Body::Ruby(..)) && method.definition != method.name {
        text.push_str(&format!("({})", method.definition));
    }
    if let Body::Ruby(rid, _) = method.body {
        crate::machine::edits::read_position(rid);
        let location = &m.world.records[&rid]["source_location"];
        if let (Some(file), Some(line)) = (location[0].as_str(), location[1].as_u64()) {
            text.push_str(&format!(" {file}:{line}"));
        }
    }
    text.push('>');
    Ok(m.expressions.borrow_mut().fresh_copy(Value::text(&text)))
}

pub(crate) fn array(m: &mut Machine, fields: Vec<Value>) -> Value {
    let (value, state) = m.state.allocate("Array", "Array", Default::default(), fields);
    m.state = state;
    value
}
