//! Guard request-local writes to ordinary initialized instance fields.
use crate::{state::State, value::Value, world::World};

pub(crate) fn writable(world: &World, state: &State, id: u64) -> Result<(), String> {
    if state.world_ivars.contains_key(&Value::Saved(id)) {
        return Ok(());
    }
    if world.objects.get(&id).is_some_and(|object| object["frozen"] == true) {
        return Err("saved frozen Instance write".into());
    }
    readable(world, id)
}

pub(crate) fn readable(world: &World, id: u64) -> Result<(), String> {
    let object = world
        .objects
        .get(&id)
        .ok_or("saved write receiver missing")?;
    if object["kind"] != "Instance" || !object["singleton_class"].is_null() {
        return Err("saved write requires a plain Instance".into());
    }
    let fields = object.as_object().ok_or("saved write receiver fields")?;
    if fields.keys().any(|key| {
        !matches!(
            key.as_str(),
            "id" | "kind" | "class" | "ivars" | "frozen" | "shape_id"
        )
    }) {
        return Err("saved Instance has opaque native state".into());
    }
    let class = object["class"]
        .as_str()
        .ok_or("saved write receiver class")?;
    plain_layout(world, class, "Instance")
}

pub(crate) fn plain_layout(world: &World, class: &str, kind: &str) -> Result<(), String> {
    for owner in world.ancestor_chain(class)?.iter() {
        let data = &world.classes[owner];
        if !data["native_base"].is_null() || data["builtin"] == true
            && data["module"] != true
            && !matches!(owner.as_str(), "Object" | "BasicObject" | "Kernel") && owner != kind
            && !(kind == "Instance" && owner == "Numeric")
        {
            return Err(format!("ordinary {kind} storage unavailable for {owner}"));
        }
    }
    Ok(())
}
