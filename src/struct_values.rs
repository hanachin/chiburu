//! Lower a Struct with a known member list to a class and private member storage.
//! Member accessors are ordinary, overridable methods. Their indexed storage
//! stays separate from the Ruby instance-variable namespace.
use crate::{
    arrays::returning, builtins::Failure, dynamic::verify,
    expr::{PureOp, Types}, machine::{Call, Machine, Step}, value::Value, world::World,
};
use serde_json::Value as Json;
use std::rc::Rc;

type R<T> = Result<T, Failure>;
const MEMBERS: &str = "struct_members";

pub(crate) fn error(class: &str, message: &str) -> Failure {
    Failure::Ruby(Value::error_with_message(class, Value::text(message)))
}

pub(crate) fn array(m: &mut Machine, data: Vec<Value>) -> Value {
    let (value, state) = m.state.allocate("Array", "Array", Default::default(), data);
    m.state = state;
    value
}

pub(crate) fn names(m: &mut Machine, class: &str) -> R<Vec<Value>> {
    for owner in m.world.ancestors(class)? {
        let row = &m.world.classes[&owner];
        if let Some(members) = row[MEMBERS].as_array() {
            return members.iter().map(|s| Ok(Value::Symbol(s.as_str().ok_or("invalid Struct member")?.into()))).collect();
        }
        if let Some(id) = row["ivars"]["@__members"]["ref"].as_u64() {
            let object = &m.world.objects[&id];
            if object["kind"] != "Array" || object["frozen"] != true { break; }
            let members = object["elements"].as_array().ok_or("invalid captured Struct members")?.clone();
            return members.iter().map(|v| {
                let name = m.world.decode(v)?;
                if !matches!(name, Value::Symbol(_)) { return Err("invalid captured Struct member".into()); }
                Ok(name)
            }).collect();
        }
        if matches!(owner.as_str(), "Struct" | "Data") { break; }
    }
    Err("Struct needs a captured or statically defined member list".into())
}

pub(crate) fn storage(m: &mut Machine, receiver: &Value) -> R<Value> {
    if let Value::Saved(id) = receiver {
        let o = &m.world.objects[id];
        if o["kind"] == "Instance" && o["singleton_class"].is_null() {
            if let Some(id) = o["struct_values"]["ref"].as_u64() {
                if m.state.forbidden_saved_reads.contains(receiver) { return Err("saved Struct read excluded from native body".into()); }
                return Ok(m.materialize(&Value::Saved(id))?);
            }
            if let Some(id) = o["ivars"]["@__values"]["ref"].as_u64() {
                if m.state.forbidden_saved_reads.contains(receiver) { return Err("saved Struct read excluded from native body".into()); }
                let slots = m.world.objects.get(&id).ok_or("missing captured Struct member storage")?;
                if slots["singleton_class"].is_string()
                    || !o["ivars"].as_object().is_some_and(|ivars| ivars.len() == 1) {
                    return Err("captured record has an incompatible native layout".into());
                }
                if crate::data_values::is_data(m, receiver)? {
                    if o["frozen"] != true || slots["kind"] != "Hash" {
                        return Err("captured Data needs frozen record storage".into());
                    }
                    let class = class(m, receiver)?.ok_or("missing captured Data class")?;
                    verify(m, &class, "initialize", true)?;
                    let fields = names(m, &class)?;
                    let hash = m.materialize(&Value::Saved(id))?;
                    let pairs = &m.state.object(&hash)?.pairs;
                    if pairs.len() != fields.len() { return Err("captured Data members changed".into()); }
                    let values = fields.iter().map(|field| {
                        pairs.iter().find(|(key, _)| key == field).map(|(_, value)| value.clone())
                            .ok_or("missing captured Data member")
                    }).collect::<Result<Vec<_>, _>>()?;
                    return Ok(array(m, values));
                }
                if slots["kind"] != "Array" {
                    return Err("captured Struct has an incompatible native layout".into());
                }
                // A single positional Hash has different keyword semantics in the
                // old initializer. The saved slots alone cannot recover that call.
                if let Some(values) = slots["elements"].as_array() {
                    let first_hash = values.first().and_then(|v| v["ref"].as_u64())
                        .and_then(|id| m.world.objects.get(&id)).is_some_and(|obj| obj["kind"] == "Hash");
                    if first_hash && values[1..].iter().all(Json::is_null) {
                        return Err("captured Struct with a leading Hash needs its initializer arguments".into());
                    }
                }
                return Ok(m.materialize(&Value::Saved(id))?);
            }
        }
        return Err("saved Struct needs captured member storage".into());
    }
    let o = m.state.object(receiver)?;
    if !matches!(o.kind.as_str(), "Struct" | "Data") || o.data.len() != 1 { return Err("Struct access needs represented storage".into()); }
    Ok(o.data[0].clone())
}

pub(crate) fn allocate_storage(m: &mut Machine, receiver: &Value, target: &str) -> R<()> {
    names(m, target)?;
    let slots = array(m, vec![]);
    m.state = m.state.update(receiver, |o| o.data = vec![slots])?;
    Ok(())
}

pub(crate) fn elements(m: &mut Machine, receiver: &Value) -> R<Vec<Value>> {
    let slots = storage(m, receiver)?;
    Ok(m.state.object(&slots)?.data.clone())
}

pub(crate) fn copy_storage(m: &mut Machine, receiver: &Value) -> R<Value> {
    let values = elements(m, receiver)?;
    Ok(array(m, values))
}

pub(crate) fn class(m: &Machine, value: &Value) -> R<Option<String>> {
    match value {
        Value::Local(_) => Ok(m.state.object(value).ok().filter(|o| matches!(o.kind.as_str(), "Struct" | "Data")).map(|o| o.class.clone())),
        Value::Saved(id) if m.world.objects[id]["kind"] == "Instance" => {
            let owner = m.world.objects[id]["class"].as_str().ok_or("missing saved instance class")?;
            Ok(m.world.ancestor_chain(owner)?.iter().any(|c| matches!(c.as_str(), "Struct" | "Data")).then(|| owner.to_owned()))
        }
        _ => Ok(None),
    }
}

// The old Ruby initializer used ivars for native slots. An application that
// observes these capture-only fields needs an independent user ivar layout.
pub(crate) fn check_capture_field(world: &World, value: &Value, key: &str) -> Result<(), String> {
    let owner = match value {
        Value::Saved(id) if key == "@__values" => world.objects[id]["class"].as_str(),
        Value::Class(name) if matches!(key, "@__members" | "@__keyword_init" | "@__keyword_init__")
            && world.classes[name.as_ref()]["ivars"].get("@__members").is_some() => Some(name.as_ref()),
        _ => None,
    };
    if let Some(owner) = owner {
        if world.ancestor_chain(owner)?.iter().any(|c| matches!(c.as_str(), "Struct" | "Data")) {
            return Err("reflection on captured Struct storage needs independent Ruby ivars".into());
        }
    }
    Ok(())
}

pub(crate) fn writable(m: &Machine, receiver: &Value) -> R<()> {
    let frozen = match receiver {
        Value::Local(id) => m.state.frozen.contains(id),
        Value::Saved(id) => m.world.objects[id]["frozen"] == true,
        _ => return Err("Struct mutation needs represented identity".into()),
    };
    if frozen {
        let class = class(m, receiver)?.ok_or("Struct class missing")?;
        let row = &m.world.classes[&class];
        let message = if row["anonymous"] == true || row["request_named"] == true {
            crate::namespaces::unrepresented_message()
        } else {
            Value::text(&format!("can't modify frozen {}", row["display_name"].as_str().unwrap_or(&class)))
        };
        return Err(Failure::Ruby(Value::error_with_message("FrozenError", message)));
    }
    Ok(())
}

pub(crate) fn slot(m: &mut Machine, receiver: &Value, index: usize, write: Option<Value>) -> R<Value> {
    // A generated reader observes one member. Until a writer materializes
    // the private array there is no need to copy it into a recursive body.
    // Both checks participate in the native function's snapshot read set.
    if let (None, Value::Saved(id)) = (&write, receiver) {
        let object = &m.world.objects[id];
        if let Some(storage) = object["struct_values"]["ref"].as_u64() {
            if object["kind"] == "Instance" && object["singleton_class"].is_null()
                && !m.state.aliases.contains_key(&Value::Saved(storage))
                && !m.state.forbidden_saved_reads.contains(receiver)
                && !m.state.forbidden_saved_reads.contains(&Value::Saved(storage))
            {
                let array = &m.world.objects[&storage];
                let data = array["elements"].as_array().ok_or("missing saved Struct slots")?;
                return Ok(match data.get(index) {
                    Some(raw) => m.world.decode(raw)?,
                    None => Value::Nil,
                });
            }
        }
    }
    let slots = storage(m, receiver)?;
    if let Some(value) = write {
        writable(m, receiver)?;
        m.state = m.state.update(&slots, |o| {
            if o.data.len() <= index { o.data.resize(index + 1, Value::Nil); }
            o.data[index] = value.clone();
        })?;
        Ok(value)
    } else { Ok(m.state.object(&slots)?.data.get(index).cloned().unwrap_or(Value::Nil)) }
}

fn name(m: &Machine, value: &Value) -> R<String> {
    if let Value::Symbol(s) = value { return Ok(s.to_string()); }
    if let Some(bytes) = m.expressions.borrow().literal_bytes(value) {
        return String::from_utf8(bytes).map_err(|_| "Struct name needs representable bytes".into());
    }
    Err("Struct member names must be known at compile time".into())
}

fn factory(m: &mut Machine, args: &[Value], kw: &[(Value, Value)], block: &Value, dest: usize) -> R<Option<Step>> {
    verify(m, "SingletonClass:Struct", "new", false)?;
    if args.is_empty() && kw.is_empty() { return Err(crate::exceptions::wrong_arguments(0, "1+")); }
    let mut members = args.to_vec();
    let mut options = kw.to_vec();
    if options.is_empty() {
        if let Some(last) = members.last() {
            let last = m.materialize(last)?;
            if let Ok(hash) = m.state.object(&last) {
                if hash.kind == "Hash" && hash.pairs.iter().any(|(k, _)| matches!(k, Value::Symbol(s) if s.as_ref()=="keyword_init")) {
                    options = hash.pairs.clone(); members.pop();
                }
            }
        }
    }
    let keyword = options.iter().find(|(k, _)| matches!(k, Value::Symbol(s) if s.as_ref()=="keyword_init")).map(|(_, v)|v.clone());
    if !options.is_empty() && keyword.is_none() { return Err("unsupported Struct class option".into()); }
    let label = match members.first() {
        Some(Value::Nil) => { members.remove(0); None }
        Some(Value::Symbol(_)) | None => None,
        Some(v) => {
            if let Some(bytes) = m.expressions.borrow().literal_bytes(v) {
                let text = String::from_utf8(bytes).map_err(|_| "Struct name needs representable bytes")?;
                members.remove(0); Some(text)
            } else { return Err("named Struct requires a known class name".into()); }
        }
    };
    let fields = member_names(m, &members)?;
    if let Some(label) = &label {
        if label.is_ascii() && (!label.as_bytes().first().is_some_and(u8::is_ascii_uppercase) || !crate::class_objects::identifier(&label)) {
            return Err(crate::namespaces::name_error(m, &label, Value::text(&format!("identifier {label} needs to be constant"))));
        }
        if !crate::method_definitions::editable(m, "Struct") {
            return Err("named Struct requires an input-independent definition".into());
        }
    }
    define_class(m, "Struct", label.as_deref(), fields, Some(keyword.unwrap_or(Value::Nil)), block, dest)
}

pub(crate) fn member_names(m: &Machine, members: &[Value]) -> R<Vec<String>> {
    let mut fields = Vec::new();
    for v in members {
        let key = member_name(m, v)?;
        if fields.contains(&key) { return Err(error("ArgumentError", &format!("duplicate member: {key}"))); }
        fields.push(key);
    }
    Ok(fields)
}

pub(crate) fn member_name(m: &Machine, value: &Value) -> R<String> {
    if m.state.object(value).is_ok_and(|object| object.kind == "Array") {
        return Err(error("TypeError", "Array is not a symbol nor a string"));
    }
    name(m, value)
}

pub(crate) fn define(
    m: &mut Machine, parent: &str, fields: Vec<String>, keyword: Option<Value>,
    block: &Value, dest: usize,
) -> R<Option<Step>> {
    define_class(m, parent, None, fields, keyword, block, dest)
}

fn define_class(
    m: &mut Machine, parent: &str, label: Option<&str>, fields: Vec<String>, keyword: Option<Value>,
    block: &Value, dest: usize,
) -> R<Option<Step>> {
    let class = crate::class_objects::allocate(m, "class", Some(parent), false)?;
    Rc::make_mut(&mut m.world.classes)[&class][MEMBERS] = serde_json::json!(fields);
    let value = Value::Class(class.as_str().into());
    if let Some(keyword) = keyword {
        m.state.world_ivars.entry(value.clone()).or_default().insert("@__keyword_init__".into(), keyword);
    }
    crate::class_objects::singleton(m, &value)?;
    for (index, key) in fields.iter().enumerate() {
        crate::class_objects::make_accessor(m, &class, key, false, Some(index))?;
        if parent == "Struct" { crate::class_objects::make_accessor(m, &class, key, true, Some(index))?; }
    }
    if let Some(label) = label {
        crate::namespaces::set(m, parent, label, value.clone())?;
    }
    if *block != Value::Nil {
        return crate::class_objects::execute_block(value.clone(), class, block, vec![value.clone()], Some(value), dest).map(Some);
    }
    returning(m, value, dest)
}

pub(crate) fn initialize(m: &mut Machine, receiver: &Value, class: &str, args: &[Value], kw: &[(Value, Value)]) -> R<Value> {
    let fields = names(m, class)?;
    let class_value = Value::Class(class.into());
    let mode = if let Some(mode) = m.world.classes[class].get("struct_keyword_init") {
        m.world.decode(mode)?
    } else if m.world.classes[class]["ivars"].get("@__members").is_some() {
        m.world.decode(&m.world.classes[class]["ivars"]["@__keyword_init"])?
    } else {
        m.read_ivar(&class_value, "@__keyword_init__")?
    };
    let disabled = mode == Value::Bool(false);
    let mode = mode.truth_known().ok_or("Struct keyword_init needs a known mode")?;
    let mut argv = args.to_vec();
    if !kw.is_empty() { argv.push(crate::hash_keys::build(m, "Hash", kw.to_vec(), kw.len())?); }
    let hash = if let [value] = argv.as_slice() {
        let value = m.materialize(value)?;
        if matches!(&value, Value::Local(id) if m.state.runtime_hashes.contains_key(id))
            || crate::expr::types(&value).is_some_and(|ty| ty.contains(Types::HASH)) {
            return Err("Struct keyword arguments need a known Hash layout".into());
        }
        m.state.object(&value).ok().filter(|o| o.kind == "Hash").map(|o| o.pairs.clone())
    } else { None };
    let data = if mode || !disabled && hash.is_some() {
        if !argv.is_empty() && hash.is_none() { return Err(error("ArgumentError", "wrong arguments, expected keyword arguments")); }
        verify(m, "Symbol", "hash", false)?;
        verify(m, "Symbol", "eql?", false)?;
        let mut data = vec![Value::Nil; fields.len()];
        let mut unknown = Vec::new();
        for (key, value) in hash.unwrap_or_default() {
            if let Some(i) = fields.iter().position(|f| f == &key) { data[i] = value; }
            else { unknown.push(name(m, &key)?); }
        }
        if !unknown.is_empty() {
            // mruby assigns the known fields before reporting the unknown keys.
            replace_values(m, receiver, data)?;
            return Err(error("ArgumentError", &format!("unknown keywords: {}", unknown.join(", "))));
        }
        data
    } else {
        if argv.len() > fields.len() { return Err(error("ArgumentError", "struct size differs")); }
        argv.resize(fields.len(), Value::Nil);
        argv
    };
    replace_values(m, receiver, data)?;
    Ok(receiver.clone())
}

pub(crate) fn replace_values(m: &mut Machine, receiver: &Value, data: Vec<Value>) -> R<()> {
    if !data.is_empty() { writable(m, receiver)?; }
    let slots = storage(m, receiver)?;
    m.state = m.state.update(&slots, |o| o.data = data)?;
    Ok(())
}

pub(crate) fn inspect(m: &mut Machine, receiver: &Value, owner: &str, active: &mut Vec<Value>, budget: &mut usize) -> R<Value> {
    if active.len() >= 128 { return Err("Struct inspection exceeds nesting budget".into()); }
    if m.world.classes[owner]["request_named"] == true { return Err("Struct inspection needs an established class name".into()); }
    let data = crate::data_values::is_data(m, receiver)?;
    let fields = names(m, owner)?;
    if data {
        let values = elements(m, receiver)?;
        crate::data_values::validate(&fields, &values)?;
    }
    let mut prefix = String::from(if data { "#<data " } else { "#<struct " });
    let row = &m.world.classes[owner];
    if row["anonymous"] != true {
        prefix.push_str(row["display_name"].as_str().unwrap_or(owner));
        prefix.push(' ');
    }
    if active.contains(receiver) { return Ok(Value::text(&format!("{prefix}...>"))); }
    active.push(receiver.clone());
    let mut pieces = vec![Value::text(&prefix)];
    for (index, field) in fields.into_iter().enumerate() {
        *budget = budget.checked_sub(1).ok_or("Struct inspection exceeds member budget")?;
        let Value::Symbol(field) = field else { return Err("Struct member is not a symbol".into()); };
        let separator = if index == 0 { "" } else { ", " };
        pieces.push(Value::text(&format!("{separator}{field}=")));
        let member = slot(m, receiver, index, None)?;
        let member = m.materialize(&member)?;
        let member_owner = m.world.owner(&member, &m.state)?;
        if crate::hash_keys::comparison_call(m, &member, "inspect", vec![])?.is_some() {
            return Err("Struct member inspection needs a represented application callback".into());
        }
        verify(m, &member_owner, "inspect", false)?;
        let rendered = if let Some(inner) = class(m, &member)? {
            inspect(m, &member, &inner, active, budget)?
        } else {
            crate::collection_text::known_inspection(m, &member)?
        };
        pieces.push(rendered);
    }
    active.pop();
    pieces.push(Value::text(">"));
    let mut arena = m.expressions.borrow_mut();
    let mut parts = pieces.into_iter();
    let result = parts.next().expect("Struct prefix");
    let result = parts.fold(result, |a, b| arena.apply(PureOp::Concat, vec![a, b], Types::BYTES));
    Ok(arena.fresh_copy(result))
}

fn index(m: &mut Machine, key: &Value, fields: &[Value]) -> R<usize> {
    if matches!(key, Value::Symbol(_)) || m.expressions.borrow().literal_bytes(key).is_some() {
        let key = name(m, key)?;
        return fields.iter().position(|f| matches!(f, Value::Symbol(s) if s.as_ref() == key))
            .ok_or_else(|| crate::namespaces::name_error(m, &key, Value::text(&format!("no member '{key}' in struct"))));
    }
    if let Value::Integer(_) = key {
        let offset = key.small()?;
        let len = fields.len() as i64;
        let index = if offset < 0 { len + offset } else { offset };
        if index < 0 || index >= len {
            let side = if index < 0 { "small" } else { "large" };
            return Err(error("IndexError", &format!("offset {offset} too {side} for struct(size:{len})")));
        }
        return Ok(index as usize);
    }
    if m.state.object(key).is_ok_and(|o| o.class == "Array") {
        return Err(error("TypeError", "Array cannot be converted to Integer"));
    }
    Err("Struct index needs a known member or integer".into())
}

fn values_at(m: &mut Machine, receiver: &Value, class: &str, selectors: &[Value]) -> R<Value> {
    let fields = names(m, class)?;
    let values = elements(m, receiver)?;
    let mut result = Vec::new();
    for selector in selectors {
        if matches!(selector, Value::Integer(_)) {
            let index = index(m, selector, &fields)?;
            result.push(values.get(index).cloned().unwrap_or(Value::Nil));
            continue;
        }
        let indices = crate::ranges::selection(m, selector, values.len())?
            .ok_or("Struct values_at needs a known index or range")?;
        if indices.len().saturating_add(result.len()) > 8192 {
            return Err("Struct range selection exceeds static budget".into());
        }
        result.extend(indices.map(|i| usize::try_from(i).ok()
            .and_then(|i| values.get(i)).cloned().unwrap_or(Value::Nil)));
    }
    Ok(array(m, result))
}

// Captures from the old runtime store the slot in the environment of the
// reader/writer installed by Struct.new. Aliases keep that environment.
pub(crate) fn saved_accessor(
    m: &mut Machine, receiver: &Value, rid: u64, closure: &Json, entry: &str,
    args: &[Value], kw: &[(Value, Value)], dest: usize,
) -> R<Option<Step>> {
    let Some(obj) = closure["ref"].as_u64().and_then(|id| m.world.objects.get(&id)) else { return Ok(None) };
    if obj["defined_super_method_entry"] == "SingletonClass:Data#define" {
        let env = obj["env"]["ref"].as_u64().ok_or("missing Data accessor capture")?;
        verify(m, "SingletonClass:Data", "define", false)?;
        let root = m.world.snapshot["core_methods"]["SingletonClass:Data#define"].as_u64().ok_or("missing Data factory")?;
        let iter = m.world.records[&root]["children"][1].as_u64().ok_or("invalid Data accessor factory")?;
        if m.world.records[&iter]["children"][0].as_u64() != Some(rid) { return Ok(None); }
        let captured = m.world.objects.get(&env).ok_or("missing Data accessor environment")?;
        if captured["scope_irep"].as_u64() != Some(iter) { return Err("Data accessor has an unknown capture".into()); }
        let cell = captured["cells"].as_array().and_then(|v| v.iter().find(|v| v[0] == 1))
            .and_then(|v| v[1]["ref"].as_u64()).and_then(|id| m.world.objects.get(&id)).ok_or("missing Data member name")?;
        let field = m.world.decode(&cell["value"])?;
        let class = class(m, receiver)?.ok_or("Data accessor needs a native record")?;
        let index = names(m, &class)?.iter().position(|name| name == &field).ok_or("unknown captured Data member")?;
        let count = args.len() + usize::from(!kw.is_empty());
        if count != 0 { return Err(crate::exceptions::wrong_arguments(count, 0)); }
        let value = slot(m, receiver, index, None)?;
        return returning(m, value, dest);
    }
    if obj["defined_super_method_entry"] != "SingletonClass:Struct#new" { return Ok(None); }
    let env = obj["env"]["ref"].as_u64().ok_or("missing Struct accessor capture")?;
    verify(m, "SingletonClass:Struct", "new", false)?;
    let root = m.world.snapshot["core_methods"]["SingletonClass:Struct#new"].as_u64().ok_or("missing Struct factory")?;
    let iter = m.world.records[&root]["children"][1].as_u64().ok_or("invalid Struct accessor factory")?;
    let children = &m.world.records[&iter]["children"];
    let write = if children[0].as_u64() == Some(rid) {
        false
    } else if children[1].as_u64() == Some(rid) {
        true
    } else {
        return Ok(None);
    };
    let captured = m.world.objects.get(&env).ok_or("missing Struct accessor environment")?;
    if captured["scope_irep"].as_u64() != Some(iter) { return Err("Struct accessor has an unknown capture".into()); }
    let cell = captured["cells"].as_array().and_then(|v| v.iter().find(|v| v[0] == 2))
        .and_then(|v| v[1]["ref"].as_u64()).and_then(|id| m.world.objects.get(&id)).ok_or("missing Struct field index")?;
    let index = cell["value"].as_u64().ok_or_else(|| format!("invalid Struct field index for {entry}"))? as usize;
    if !kw.is_empty() { return Err("Struct accessor keyword argument needs positional packing".into()); }
    if args.len() != usize::from(write) { return Err(crate::exceptions::wrong_arguments(args.len(), usize::from(write))); }
    let value = slot(m, receiver, index, args.first().cloned())?;
    returning(m, value, dest)
}

// Only the generated subclasses have the native class-level [] and members.
// Only expose the selectors implemented by the native record types.
pub(crate) fn method_presence(m: &mut Machine, receiver: &Value, owner: &str, name: &str) -> R<Option<bool>> {
    let present = match receiver {
        Value::Class(target) if matches!(name, "define" | "new" | "members" | "__chiburu_root_class?")
            && m.world.ancestor_chain(target)?.iter().any(|c| c == "Data") =>
                if target.as_ref() == "Data" { name == "define" } else { matches!(name, "new" | "members") },
        _ if matches!(name, "with" | "deconstruct" | "deconstruct_keys") && crate::data_values::is_data(m, receiver)? => name == "with",
        Value::Class(target) if matches!(name, "[]" | "members" | "keyword_init?" | "__chiburu_root_class?")
            && m.world.ancestor_chain(target)?.iter().any(|c| c == "Struct") =>
                target.as_ref() != "Struct" && matches!(name, "[]" | "members"),
        _ if matches!(name, "deconstruct" | "deconstruct_keys") && class(m, receiver)?.is_some() => false,
        _ => return Ok(None),
    };
    for c in m.world.ancestor_chain(owner)?.iter() {
        let row = &m.world.classes[c];
        if ["undefined_methods", "removed_native_methods"].iter().any(|key|
            row[key].as_array().is_some_and(|a| a.iter().any(|s| s == name))) {
            return Ok(None);
        }
    }
    if m.world.lookup(owner, name, true, true, true, None)?.is_some_and(|(id, _, entry)|
        m.world.snapshot["core_methods"][&entry].as_u64() != Some(id)) {
        return Ok(None);
    }
    Ok(Some(present))
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, owner: &str, method: &str, args: &[Value],
    block: &Value, kw: &[(Value, Value)], implicit: bool, dest: usize,
) -> R<Option<Step>> {
    if matches!(receiver, Value::Class(_)) && matches!(method,
        "instance_variable_get" | "instance_variable_set" | "remove_instance_variable" | "instance_variable_defined?") {
        if let Some(key) = args.first().and_then(|v| crate::class_objects::selector(m, v).ok()) {
            check_capture_field(&m.world, receiver, &key)?;
        }
    }
    if let Value::Class(target) = receiver {
        if target.as_ref() == "Struct" && method == "new" { return factory(m, args, kw, block, dest); }
        if !matches!(method, "members" | "new" | "[]" | "keyword_init?") || target.as_ref() == "Struct"
            || !m.world.ancestor_chain(target)?.iter().any(|x| x == "Struct") { return Ok(None); }
        verify(m, owner, method, implicit)?;
        if method == "keyword_init?" { return Err("legacy Struct class query is unavailable in mruby 4.1".into()); }
        if method == "members" {
            if !args.is_empty() || !kw.is_empty() {
                return Err(crate::exceptions::wrong_arguments(args.len() + usize::from(!kw.is_empty()), 0));
            }
            let fields = names(m, target)?;
            let result = array(m, fields);
            return returning(m, result, dest);
        }
        return m.construct(target, "new", args.to_vec(), block.clone(), kw.to_vec(), dest).map(Some);
    }
    let Some(class) = class(m, receiver)? else { return Ok(None) };
    if crate::data_values::is_data(m, receiver)? { return Ok(None); }
    let arity = match method {
        "initialize" | "values_at" => None,
        "members" | "length" | "size" | "to_a" | "values" | "to_h" | "inspect" | "to_s" | "instance_variables" => Some(0),
        "==" | "eql?" | "[]" | "initialize_copy" => Some(1),
        "[]=" => Some(2),
        "each" | "each_pair" | "select" | "dig" => {
            verify(m, owner, method, implicit)?;
            let entry = format!("Struct#{method}");
            let rid = crate::iteration::selected_body(m, owner, &entry, 0)?;
            return Ok(Some(Step::Call(Call {
                rid, receiver: receiver.clone(), args: args.to_vec(), closure: Value::Nil,
                block: block.clone(), entry: Some(entry), keywords: kw.to_vec(), destination: dest,
            })));
        }
        "hash" | "deconstruct" | "deconstruct_keys" => return Err("Struct operation needs its native representation".into()),
        _ => return Ok(None),
    };
    verify(m, owner, method, implicit)?;
    if method != "initialize" && !kw.is_empty() { return Err("Struct keyword argument needs positional packing".into()); }
    if let Some(n) = arity {
        if args.len() != n { return Err(crate::exceptions::wrong_arguments(args.len(), n)); }
    }
    let value = match method {
        "inspect" | "to_s" => inspect(m, receiver, &class, &mut Vec::new(), &mut 8192)?,
        "initialize" => initialize(m, receiver, &class, args, kw)?,
        "members" => { let fields = names(m, &class)?; array(m, fields) }
        "instance_variables" => array(m, vec![]),
        "size" | "length" => Value::int(elements(m, receiver)?.len() as i64),
        "values" | "to_a" => copy_storage(m, receiver)?,
        "values_at" => values_at(m, receiver, &class, args)?,
        "[]" | "[]=" => {
            let fields = names(m, &class)?;
            let index = index(m, &args[0], &fields)?;
            slot(m, receiver, index, args.get(1).cloned())?
        }
        "to_h" => {
            let fields = names(m, &class)?;
            let mut pairs = Vec::with_capacity(fields.len());
            for (i, key) in fields.into_iter().enumerate() { pairs.push((key, slot(m, receiver, i, None)?)); }
            let capacity = pairs.len();
            crate::hash_keys::build(m, "Hash", pairs, capacity)?
        }
        "==" | "eql?" => crate::collection_equality::known(m, receiver, &args[0], method)?,
        "initialize_copy" => {
            if receiver != &args[0] {
                if matches!(args[0], Value::Dynamic { .. } | Value::Pointer { .. }) {
                    return Err("Struct copy needs a known source class".into());
                }
                if self::class(m, &args[0])?.as_ref() != Some(&class) { return Err(error("TypeError", "wrong argument class")); }
                writable(m, receiver)?;
                let values = elements(m, &args[0])?;
                replace_values(m, receiver, values)?;
            }
            receiver.clone()
        }
        _ => unreachable!(),
    };
    returning(m, value, dest)
}
