//! Shallow copies keep the original field values and dispatch initialization on the copy.
use crate::{
    builtins::Failure,
    dynamic::verify,
    machine::{Call, Machine, Step},
    state::Instance,
    value::Value,
};

fn finish_hook(m: &mut Machine, copy: Value, original: Value, target: (u64, serde_json::Value, String),
               destination: usize, keep_result: bool) -> Result<Step, Failure> {
    let (rid, saved, key) = target;
    let closure = m.saved_closure(&saved, rid, &copy, true)?;
    let call = Call { rid, receiver: copy, args: vec![original], closure, block: Value::Nil,
        entry: Some(key), keywords: vec![], destination };
    Ok(if keep_result { Step::Call(call) } else { Step::Construct(call) })
}

pub(crate) fn duplicate(
    m: &mut Machine, original: &Value, owner: &str, name: &str, args: &[Value],
    implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    if matches!(original, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Symbol(_)) {
        verify(m, owner, name, implicit)?;
        if !args.is_empty() { return Err(crate::exceptions::wrong_arguments(args.len(), 0)); }
        return crate::arrays::returning(m, original.clone(), destination);
    }
    let mut object = match original {
        Value::Local(id) if !m.state.runtime_arrays.contains_key(id) && !m.state.runtime_hashes.contains_key(id) => {
            let object = m.state.object(original)?;
            if !matches!(object.kind.as_str(), "Instance" | "Array" | "Hash" | "Struct" | "Data") {
                return Ok(None);
            }
            object.clone()
        }
        Value::Saved(id) => {
            let object = m.world.objects.get(id).ok_or("saved dup receiver missing")?;
            if object["kind"] != "Instance" {
                return Ok(None);
            }
            if m.state.forbidden_saved_reads.contains(original) {
                return Err("dup reads saved state excluded from the native body".into());
            }
            if object.as_object().is_none_or(|fields| fields.keys().any(|key| !matches!(
                key.as_str(), "id" | "kind" | "class" | "ivars" | "frozen" | "singleton_class" | "shape_id"
            ))) {
                return Err("dup requires a modeled saved Instance layout".into());
            }
            if let Some(capture) = &m.projection_capture {
                if let Some(saved) = &mut capture.borrow_mut().saved { saved.whole(original.clone()); }
            }
            let mut ivars = object["ivars"].as_object().ok_or("saved dup ivars")?.iter()
                .map(|(name, value)| Ok((name.clone(), m.world.decode(value)?)))
                .collect::<Result<indexmap::IndexMap<_, _>, String>>()?;
            if let Some(changed) = m.state.world_ivars.get(original) {
                ivars.extend(changed.iter().map(|(name, value)| (name.clone(), value.clone())));
            }
            Instance {
                class: object["class"].as_str().ok_or("saved dup class")?.into(),
                kind: "Instance".into(), ivars, data: vec![], pairs: vec![],
                hash_indexed: false,
                hash_index: None,
                default: Value::Nil, site: Default::default(),
            }
        }
        _ => return Ok(None),
    };
    if matches!(original, Value::Saved(_)) {
        if let Some(kind) = m.world.ancestor_chain(&object.class)?.iter().find(|c| matches!(c.as_str(), "Struct" | "Data")) {
            object.kind = kind.to_string();
            object.ivars.shift_remove("@__values");
            if !object.ivars.is_empty() { return Err("captured record has incompatible instance variables".into()); }
        }
    }
    if matches!(object.kind.as_str(), "Struct" | "Data") {
        object.data = vec![crate::struct_values::copy_storage(m, original)?];
    }
    let singleton = object.site.shift_remove(crate::class_objects::SINGLETON_SLOT);
    verify(m, owner, name, implicit)?;
    if !args.is_empty() {
        return Err(Failure::Ruby(Value::error("ArgumentError")));
    }
    if object.ivars.values().any(|value| crate::request_environment::shared(value).is_some()) {
        return Err("dup of a shared instance field needs an independent runtime slot".into());
    }
    crate::saved_instance::plain_layout(&m.world, &object.class, &object.kind)?;
    let class = object.class.clone();
    if name == "clone" {
        if !matches!(object.kind.as_str(), "Instance" | "Struct" | "Data") { return Ok(None); }
        if matches!(original, Value::Saved(id) if m.world.objects[id]["singleton_class"].is_string()) {
            return Err("clone of an initialized singleton requires its full method table".into());
        }
        let (copy, state) = m.state.allocate(&class, &object.kind, Default::default(), vec![]);
        m.state = state.update(&copy, |fresh| *fresh = object)?;
        if let Some(Value::Class(meta)) = singleton { crate::class_copy::singleton(m, &meta, &copy)?; }
        crate::class_copy::initialize(m, &copy, original.clone())?;
        let frozen = match original {
            Value::Local(id) => m.state.frozen.contains(id),
            Value::Saved(id) => m.world.objects[id]["frozen"] == true,
            _ => false,
        };
        if frozen || m.state.object(&copy)?.kind == "Data" { m.state = m.state.freeze(&copy)?; }
        return crate::arrays::returning(m, copy, destination);
    }
    let dup = m.world.lookup(&class, "initialize_dup", true, true, true, None)?;
    let hook = if dup.is_some() {
        dup
    } else {
        verify(m, &class, "initialize_dup", true)?;
        let copy = m.world.lookup(&class, "initialize_copy", true, true, true, None)?;
        if copy.is_none() {
            verify(m, &class, "initialize_copy", true)?;
        }
        copy
    };
    let (copy, state) = m.state.allocate(&class, &object.kind, Default::default(), vec![]);
    m.state = state.update(&copy, |fresh| *fresh = object)?;
    if m.state.object(&copy)?.kind == "Data" {
        let native = hook.as_ref().is_none_or(|(rid, _, key)| key == "Data#initialize_copy"
            && m.world.snapshot["core_methods"][key].as_u64() == Some(*rid));
        if native {
            verify(m, &class, "initialize_copy", true)?;
            m.state = m.state.freeze(&copy)?;
            return crate::arrays::returning(m, copy, destination);
        }
    }
    if let Some(target) = hook {
        return finish_hook(m, copy, original.clone(), target, destination, false).map(Some);
    }
    if m.state.object(&copy)?.kind == "Instance" {
        crate::class_copy::initialize(m, &copy, original.clone())?;
    }
    crate::arrays::returning(m, copy, destination)
}

pub(crate) fn super_hook(
    m: &mut Machine, receiver: Value, name: &str, args: &[Value], destination: usize,
) -> Result<Step, Failure> {
    let [original] = args else { return Err(Failure::Ruby(Value::error("ArgumentError"))) };
    // The implicit Kernel hook invokes initialize_copy on the actual class.
    if name == "initialize_dup" {
        let class = m.world.owner(&receiver, &m.state)?;
        if let Some(target) = m.world.lookup(&class, "initialize_copy", true, true, true, None)? {
            return finish_hook(m, receiver, original.clone(), target, destination, true);
        }
    }
    if receiver != *original {
        let copy = m.state.object(&receiver)?;
        let source_class = match original {
            Value::Local(_) => m.state.object(original)?.class.as_str(),
            Value::Saved(id) => m.world.objects[id]["class"].as_str().ok_or("saved initialize_copy class")?,
            _ => return Err(Failure::Ruby(Value::error("TypeError"))),
        };
        if m.state.frozen.contains(&receiver.local()?) {
            return Err(Failure::Ruby(Value::error("FrozenError")));
        }
        if copy.class != source_class {
            return Err(Failure::Ruby(Value::error_with_message(
                "TypeError", Value::text("initialize_copy should take same class object"),
            )));
        }
    }
    crate::arrays::returning(m, receiver, destination)?.ok_or("copy hook continuation".into())
}
