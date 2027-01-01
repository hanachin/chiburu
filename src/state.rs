pub(crate) mod snapshot;

use crate::value::Value;
use indexmap::IndexMap;
use serde::{Deserialize, Serialize};
use std::rc::Rc;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Instance {
    pub class: String,
    pub kind: String,
    pub ivars: IndexMap<String, Value>,
    pub data: Vec<Value>,
    pub pairs: Vec<(Value, Value)>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub hash_indexed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) hash_index: Option<Rc<crate::hash_index::Index>>,
    pub default: Value,
    pub site: IndexMap<String, Value>,
}
/// Branches copy trie nodes frequently. Share the Values stored in those
/// nodes so each copy holds pointers instead of copying two full enums.
#[derive(Clone, Debug, Eq, Serialize, Deserialize, Default)]
#[serde(transparent)]
pub struct SharedValues(
    im_rc::HashMap<Rc<Value>, Rc<Value>>,
    #[serde(skip, default = "all_buckets")] u64,
);

// The filter is not part of the state. Deserialized maps can always fall
// back to exact lookup, as can buckets left set by remove or retain.
fn all_buckets() -> u64 { u64::MAX }

impl PartialEq for SharedValues {
    fn eq(&self, other: &Self) -> bool { self.0 == other.0 }
}

impl SharedValues {
    // Register resolution runs before each instruction. Rule out missing
    // keys without hashing a whole composite value. Collisions only cost
    // a lookup; the map is still authoritative for every match.
    fn bucket(key: &Value) -> u64 {
        let bit = match key {
            Value::Saved(id) => id % 16,
            Value::Local(id) => 16 + id % 16,
            Value::Dynamic { id, .. } => 32 + u64::from(id.0 % 24),
            Value::Sequence(_) => 56,
            Value::Record(..) => 57,
            Value::Block { .. } => 58,
            Value::Bytes(_) => 59,
            Value::Nil => 60,
            Value::Integer(_) => 61,
            Value::Symbol(_) => 62,
            _ => 63,
        };
        1 << bit
    }

    pub(crate) fn ptr_eq(&self, other: &Self) -> bool {
        self.0.ptr_eq(&other.0)
    }

    /// Translate adjacent exits under one fixed renaming. Persistent maps
    /// share most entries even when their roots differ. Reuse the previous
    /// image, remove vanished keys and write only actual changes. Revisit
    /// every live pair so the caller still validates its expression IDs.
    pub(crate) fn remap(&self, previous: Option<(&Self, &Self)>, rename: impl Fn(Value) -> Value) -> Self {
        let Some((old, image)) = previous.filter(|(old, _)| !old.is_empty()) else {
            return self.iter().map(|(k, v)| (rename(k.clone()), rename(v.clone()))).collect();
        };
        if old.ptr_eq(self) { return image.clone(); }
        let mut next = image.clone();
        for k in old.keys() {
            if !self.contains_key(k) { next.remove(&rename(k.clone())); }
        }
        for (key, value) in self.iter() {
            let key = rename(key.clone());
            let value = rename(value.clone());
            if next.get(&key) != Some(&value) { next.insert(key, value); }
        }
        next
    }

    pub fn insert(&mut self, key: Value, value: Value) -> Option<Value> {
        thread_local! {
            static TRUE: Rc<Value> = Rc::new(Value::Bool(true));
            static FALSE: Rc<Value> = Rc::new(Value::Bool(false));
            static NIL: Rc<Value> = Rc::new(Value::Nil);
        }
        let value = match value {
            Value::Nil => NIL.with(Clone::clone),
            Value::Bool(true) => TRUE.with(Clone::clone),
            Value::Bool(false) => FALSE.with(Clone::clone),
            value => Rc::new(value),
        };
        self.1 |= Self::bucket(&key);
        self.0.insert(Rc::new(key), value).map(Rc::unwrap_or_clone)
    }

    pub fn get(&self, key: &Value) -> Option<&Value> {
        if self.1 & Self::bucket(key) == 0 { return None; }
        self.0.get(key).map(Rc::as_ref)
    }

    pub fn contains_key(&self, key: &Value) -> bool {
        self.get(key).is_some()
    }

    pub fn values(&self) -> impl Iterator<Item = &Value> {
        self.0.values().map(Rc::as_ref)
    }

    pub fn remove(&mut self, key: &Value) -> Option<Value> {
        self.0.remove(key).map(Rc::unwrap_or_clone)
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn clear(&mut self) {
        self.0.clear();
        self.1 = 0;
    }

    pub fn iter(&self) -> impl Iterator<Item = (&Value, &Value)> {
        self.0.iter().map(|(key, value)| (key.as_ref(), value.as_ref()))
    }

    pub fn keys(&self) -> impl Iterator<Item = &Value> {
        self.0.keys().map(Rc::as_ref)
    }

    pub fn retain(&mut self, mut keep: impl FnMut(&Value, &Value) -> bool) {
        self.0.retain(|key, value| keep(key, value));
    }
}

impl FromIterator<(Value, Value)> for SharedValues {
    fn from_iter<T: IntoIterator<Item = (Value, Value)>>(items: T) -> Self {
        let mut result = Self::default();
        for (key, value) in items {
            result.insert(key, value);
        }
        result
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct State {
    /// Saved objects changed by the caller cannot be read from the frozen
    /// snapshot while analyzing an isolated native function.
    #[serde(skip)]
    pub(crate) forbidden_saved_reads: snapshot::Exclusions,
    pub heap: im_rc::HashMap<u64, Rc<Instance>>,
    #[serde(default)]
    pub runtime_arrays: im_rc::HashMap<u64, Value>,
    #[serde(skip)]
    pub(crate) array_contents: crate::array_contents::Contents,
    #[serde(default)]
    pub runtime_hashes: im_rc::HashMap<u64, Value>,
    pub next_id: u64,
    pub code: im_rc::Vector<crate::sealed_code::Instruction>,
    pub env: im_rc::HashMap<Value, Value>,
    pub env_presence: im_rc::HashMap<Value, Value>,
    #[serde(default)]
    pub capture_cells: im_rc::HashMap<u64, Value>,
    #[serde(default)]
    pub capture_slots: im_rc::HashMap<(u64, usize), u64>,
    #[serde(default)]
    pub captures: im_rc::HashMap<u64, u64>,
    #[serde(default)]
    pub world_ivars: im_rc::HashMap<Value, IndexMap<String, Value>>,
    pub aliases: SharedValues,
    #[serde(skip)]
    pub(crate) exception_pointers: im_rc::HashMap<Value, Value>,
    #[serde(skip)]
    pub(crate) exception_causes: im_rc::HashMap<Value, Value>,
    pub assumptions: SharedValues,
    pub frozen: im_rc::HashSet<u64>,
    pub frozen_bytes: im_rc::HashSet<Value>,
    #[serde(default)]
    pub frozen_arrays: im_rc::HashSet<Value>,
    // Expressions below this frontier already existed when a shared
    // string could last have been modified on this path.
    #[serde(skip)]
    pub(crate) string_write_end: usize,
    pub escaped_bytes: im_rc::HashSet<Value>,
    pub escaped_arrays: im_rc::HashSet<u64>,
}
impl State {
    pub fn allocate(
        &self,
        class: &str,
        kind: &str,
        ivars: IndexMap<String, Value>,
        data: Vec<Value>,
    ) -> (Value, Self) {
        let mut out = self.clone();
        let id = out.next_id;
        out.next_id += 1;
        out.heap.insert(
            id,
            Rc::new(Instance {
                class: class.into(),
                kind: kind.into(),
                ivars,
                data,
                pairs: vec![],
                hash_indexed: false,
                hash_index: None,
                default: Value::Nil,
                site: IndexMap::new(),
            }),
        );
        (Value::Local(id), out)
    }
    pub fn object(&self, v: &Value) -> Result<&Instance, String> {
        self.object_ref(v).map(Rc::as_ref)
    }
    pub(crate) fn object_ref(&self, v: &Value) -> Result<&Rc<Instance>, String> {
        let id = v.local()?;
        if self.runtime_arrays.contains_key(&id) {
            return Err("runtime Array cannot be read as a static object".into());
        }
        if self.runtime_hashes.contains_key(&id) {
            return Err("runtime Hash cannot be read as a static object".into());
        }
        let object = self.heap.get(&id).ok_or("unknown request object")?;
        if object.site.contains_key(crate::staged_call::PRIVATE_TABLE) {
            return Err("request observes a partially evaluated table".into());
        }
        if object.site.contains_key(crate::hash_keys::PROBE_INTERRUPTED) {
            return Err("operation needs an interrupted Hash index".into());
        }
        if object.site.contains_key(crate::hash_keys::REBUILDING) {
            return Err("Hash access during index rebuild needs its in-place storage".into());
        }
        Ok(object)
    }
    pub fn update(&self, v: &Value, f: impl FnOnce(&mut Instance)) -> Result<Self, String> {
        let id = v.local()?;
        if self.runtime_arrays.contains_key(&id) {
            return Err("runtime Array cannot be updated as a static object".into());
        }
        if self.runtime_hashes.contains_key(&id) {
            return Err("runtime Hash cannot be updated as a static object".into());
        }
        let previous = self.heap.get(&id).ok_or("unknown request object")?;
        if previous.site.contains_key(crate::staged_call::PRIVATE_TABLE) {
            return Err("request modifies a partially evaluated table".into());
        }
        let mut out = self.clone();
        let object = Rc::make_mut(out.heap.get_mut(&id).ok_or("unknown request object")?);
        f(object);
        if previous.hash_index.as_ref().zip(object.hash_index.as_ref()).is_some_and(|(a, b)| Rc::ptr_eq(a, b))
            && (previous.pairs.len() != object.pairs.len()
                || previous.pairs.iter().zip(&object.pairs).any(|(left, right)| left.0 != right.0))
        {
            // Generic bulk edits do not preserve bucket positions.
            object.hash_index = None;
        }
        if object.kind == "Hash" && object.pairs.len() > crate::hash_keys::INLINE_CAPACITY {
            object.hash_indexed = true;
        }
        Ok(out)
    }
    pub fn write(&self, v: &Value, name: &str, value: Value) -> Result<Self, String> {
        self.update_ivars(v, [(name, value)])
    }

    pub fn update_ivars(
        &self,
        v: &Value,
        additions: impl IntoIterator<Item = (impl AsRef<str>, Value)>,
    ) -> Result<Self, String> {
        self.update(v, |object| {
            for (name, value) in additions {
                let name = name.as_ref();
                if object.class == "Host::Rack::Input" && matches!(name, "@position" | "@bytes") {
                    object.site.shift_remove("bounded_input_cursor");
                    if name == "@bytes" {
                        object.site.shift_remove("canonical_request_resource");
                    }
                }
                object.ivars.insert(name.into(), value);
            }
        })
    }

    pub fn bind_env(&mut self, key: Value, value: Value, present: bool) {
        self.env.insert(key.clone(), value);
        self.env_presence.insert(key, Value::Bool(present));
    }

    pub fn assume(&mut self, test: Value, truth: bool) {
        self.assumptions.insert(test, Value::Bool(truth));
    }

    pub fn emit(&mut self, value: Value) {
        self.code.push_back(value.into());
    }

    /// Spill into the current path's frame. The persistent heap copies shared
    /// nodes on write, so forks retain their own register snapshots.
    pub(crate) fn spill_registers(&mut self, frame: &Value, registers: &[Value]) -> Result<(), String> {
        let object = self.object_ref(frame)?;
        if object.kind != "Frame" {
            return Err("register spill needs a frame".into());
        }
        if object.data != registers {
            let id = frame.local()?;
            let target = Rc::make_mut(self.heap.get_mut(&id).expect("validated frame"));
            target.data.clear();
            target.data.extend_from_slice(registers);
        }
        Ok(())
    }

    /// Avoid copying the entire register vector for every SETUPVAR.
    /// Branches still detach their shared frame on the first changed slot.
    pub(crate) fn write_frame_slot(
        &mut self, frame: &Value, index: usize, value: Value,
    ) -> Result<(), String> {
        let object = self.object_ref(frame)?;
        if object.kind != "Frame" {
            return Err("upvar needs a frame".into());
        }
        if object.data.get(index).ok_or("upvar slot")? != &value {
            let target = self.heap.get_mut(&frame.local()?).expect("validated frame");
            Rc::make_mut(target).data[index] = value;
        }
        Ok(())
    }

    pub fn replace_data(&self, v: &Value, data: Vec<Value>) -> Result<Self, String> {
        self.update(v, |o| o.data = data)
    }
    pub fn freeze(&self, v: &Value) -> Result<Self, String> {
        let mut out = self.clone();
        out.frozen.insert(v.local()?);
        Ok(out)
    }
    pub(crate) fn resolve_alias<'a>(&'a self, original: &'a Value) -> &'a Value {
        let mut value = original;
        if let Some(alias) = self.aliases.get(original) {
            value = alias;
            // A single replacement cannot walk a cycle. Allocate the seen
            // set only when a second alias edge is present.
            if let Some(mut next) = self.aliases.get(value) {
                let mut seen = std::collections::HashSet::from([original]);
                while seen.insert(value) {
                    value = next;
                    let Some(alias) = self.aliases.get(value) else { break };
                    next = alias;
                }
            }
        }
        value
    }

    pub fn put_alias(&self, key: Value, value: Value) -> Result<Self, String> {
        if self.escaped_bytes.contains(&key) {
            return Err("mutation of escaped String".into());
        };
        let mut out = self.clone();
        out.aliases.insert(key, value);
        Ok(out)
    }
    pub fn project(&self, roots: &[Value], entry: &Self, handler: bool) -> Self {
        self.project_with(roots, entry, handler, &mut Default::default())
    }
    pub(crate) fn project_with(
        &self,
        roots: &[Value],
        entry: &Self,
        handler: bool,
        references: &mut crate::reference_scan::Scan,
    ) -> Self {
        // All caller identities are already live. With no other entries to
        // keep or remove, walking roots cannot affect an ordinary projection.
        if !handler
            && self.heap.len() <= entry.heap.len()
            && (self.heap.ptr_eq(&entry.heap) || self.heap.keys().all(|id| entry.heap.contains_key(id)))
            && self.runtime_arrays.keys().all(|id| entry.heap.contains_key(id))
            && self.runtime_hashes.keys().all(|id| entry.heap.contains_key(id))
            && self.frozen.iter().all(|id| entry.heap.contains_key(id))
        {
            let mut out = self.clone();
            out.next_id = out.heap.keys().copied().max().map_or(0, |id| id + 1);
            return out;
        }
        let mut live = crate::reference_scan::Live::new(self.heap.len());
        let mut todo = Vec::new();
        for r in roots {
            references.value(r, &mut todo)
        }

        todo.extend(self.captures.values().copied());
        for v in self.capture_cells.values() {
            references.value(v, &mut todo)
        }
        for (key, ivars) in &self.world_ivars {
            references.value(key, &mut todo);
            for value in ivars.values() {
                references.value(value, &mut todo)
            }
        }
        for (k, v) in self.env.iter().chain(self.env_presence.iter()).chain(self.aliases.iter()) {
            references.value(k, &mut todo);
            references.value(v, &mut todo)
        }
        // The side tables describe edges *from* exception identities.
        // A callback-private rescue must not retain the exception just
        // because its cause was set. Caller objects are already roots.
        // A runtime pointer may be shared, so keep its edges as before.
        for (k, v) in self.exception_pointers.iter().chain(self.exception_causes.iter()) {
            if matches!(k, Value::Local(id) if !entry.heap.contains_key(id)) { continue; }
            references.value(k, &mut todo);
            references.value(v, &mut todo)
        }
        for instruction in &self.code {
            references.instruction(instruction, &mut todo);
        }
        for v in self.frozen_bytes.iter().chain(self.frozen_arrays.iter())
            .chain(self.escaped_bytes.iter())
        {
            references.value(v, &mut todo)
        }
        todo.extend(self.escaped_arrays.iter().copied());
        if !handler {
            for (k, v) in self.assumptions.iter() {
                references.value(k, &mut todo);
                references.value(v, &mut todo)
            }
        }
        // All caller identities are roots. Visit their outgoing edges in
        // heap order, without hashing every ID to find its object again.
        // Keep even caller IDs missing in the exit (e.g. bookkeeping roots).
        for &id in entry.heap.keys() { live.insert(id); }
        if !entry.heap.is_empty() {
            for (id, object) in &self.heap {
                if live.contains(id) {
                    references.object(object, &mut todo);
                }
            }
            for (id, value) in self.runtime_arrays.iter().chain(self.runtime_hashes.iter()) {
                if live.contains(id) { references.value(value, &mut todo); }
            }
        }
        while let Some(id) = todo.pop() {
            if !live.insert(id) {
                continue;
            };
            if let Some(o) = self.heap.get(&id) {
                references.object(o, &mut todo);
            }
            for value in self.runtime_arrays.get(&id).into_iter().chain(self.runtime_hashes.get(&id)) {
                references.value(value, &mut todo);
            }
            for edges in [&self.exception_pointers, &self.exception_causes] {
                if !edges.is_empty() {
                    if let Some(value) = edges.get(&Value::Local(id)) {
                        references.value(value, &mut todo);
                    }
                }
            }
        }
        let mut out = self.clone();
        // A continuation usually drops a few temporaries from a large
        // shared caller heap. Keep the persistent trie and its unchanged
        // branches, computing the allocation cursor in the same traversal.
        let mut next_id = 0;
        out.heap.retain(|id, _| {
            if !live.contains(id) { return false; }
            next_id = next_id.max(*id + 1);
            true
        });
        out.runtime_arrays.retain(|id, _| live.contains(id));
        out.runtime_hashes.retain(|id, _| live.contains(id));
        out.next_id = next_id;
        out.frozen.retain(|id| live.contains(id));
        for edges in [&mut out.exception_pointers, &mut out.exception_causes] {
            edges.retain(|key, _| !matches!(key, Value::Local(id) if !live.contains(id)));
        }
        if handler {
            out.assumptions = self
                .assumptions
                .iter()
                .filter(|(k, v)| {
                    let mut refs = vec![];
                    references.value(k, &mut refs);
                    references.value(v, &mut refs);
                    refs.iter().all(|n| live.contains(n))
                })
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect()
        }
        out
    }
}


#[cfg(test)]
mod register_spill_tests {
    use super::*;

    #[test]
    fn private_exception_links_follow_only_retained_identities() {
        let entry = State::default();
        let make = |s: &State| s.allocate("RuntimeError", "ExceptionIdentity", Default::default(), vec![]);
        let (outer, state) = make(&entry);
        let (middle, state) = make(&state);
        let (inner, mut state) = make(&state);
        state.exception_causes.insert(outer.clone(), middle.clone());
        state.exception_causes.insert(middle.clone(), inner.clone());
        state.exception_pointers.insert(inner.clone(), Value::Saved(42));
        assert_eq!(state.project(&[], &entry, false), entry);
        assert_eq!(state.project(&[outer.clone()], &entry, false), state);
        let rescued = state.project(&[middle.clone()], &entry, true);
        assert!(!rescued.exception_causes.contains_key(&outer));
        assert_eq!(rescued.exception_causes.get(&middle), Some(&inner));
        assert!(rescued.exception_pointers.contains_key(&inner));
        assert_eq!(rescued.heap.len(), 2);

        let (_, caller) = make(&entry);
        assert_eq!(state.project(&[], &caller, false), state);
        state.exception_causes.insert(Value::Saved(4), outer);
        assert_eq!(state.project(&[], &entry, false), state);
    }

    #[test]
    fn remapped_branches_share_only_matching_facts() {
        let shift = |v: Value| match v { Value::Local(i) => Value::Local(i + 10), v => v };
        let old: SharedValues = (0..80).map(|i| (Value::Local(i), Value::Local(i + 1))).collect();
        let image = old.remap(None, shift);
        let mut branch = old.clone();
        branch.remove(&Value::Local(0));
        branch.insert(Value::Local(1), Value::Nil);
        branch.insert(Value::Local(90), Value::Bool(true));
        let result = branch.remap(Some((&old, &image)), shift);
        assert_eq!(result, branch.remap(None, shift));
        assert_eq!(result.get(&Value::Local(10)), None);
        assert_eq!(image.get(&Value::Local(10)), Some(&Value::Local(11)));
        assert_eq!(result.get(&Value::Local(11)), Some(&Value::Nil));
        assert_eq!(result.get(&Value::Local(100)), Some(&Value::Bool(true)));
        assert!(old.remap(Some((&old, &image)), shift).ptr_eq(&image));
    }

    #[test]
    fn shared_value_filter_never_substitutes_for_equality() {
        let mut map = SharedValues::default();
        let key = Value::Sequence(Rc::new(vec![Value::Saved(17)]));
        map.insert(key.clone(), Value::Saved(1));
        map.insert(Value::Saved(1), Value::Nil);
        assert_eq!(map.get(&Value::Saved(17)), None);
        let mut fork = map.clone();
        fork.insert(Value::Saved(17), Value::Bool(true));
        fork.remove(&Value::Saved(1));
        assert_eq!(fork.get(&Value::Saved(17)), Some(&Value::Bool(true)));
        assert_eq!(map.get(&Value::Saved(1)), Some(&Value::Nil));
        assert_eq!(fork.get(&key), Some(&Value::Saved(1)));
        fork.retain(|_, _| false);
        assert_eq!(fork, SharedValues::default());
        fork.insert(Value::Nil, Value::Bool(true));
        let json = serde_json::to_value(&fork).unwrap();
        let restored: SharedValues = serde_json::from_value(json).unwrap();
        assert_eq!(restored, fork);
        assert_eq!(restored.get(&Value::Nil), Some(&Value::Bool(true)));
    }

    #[test]
    fn captured_slot_detaches_only_on_change() {
        let (frame, original) = State::default().allocate(
            "Frame", "Frame", IndexMap::new(), vec![Value::Nil, Value::int(1)],
        );
        let mut branch = original.clone();
        branch.write_frame_slot(&frame, 1, Value::int(1)).unwrap();
        assert!(Rc::ptr_eq(original.object_ref(&frame).unwrap(), branch.object_ref(&frame).unwrap()));
        branch.write_frame_slot(&frame, 1, Value::int(2)).unwrap();
        let detached = Rc::as_ptr(branch.object_ref(&frame).unwrap());
        branch.write_frame_slot(&frame, 1, Value::int(3)).unwrap();
        assert_eq!(detached, Rc::as_ptr(branch.object_ref(&frame).unwrap()));
        assert_eq!(original.object(&frame).unwrap().data[1], Value::int(1));
        assert_eq!(branch.object(&frame).unwrap().data, [Value::Nil, Value::int(3)]);
        assert!(branch.write_frame_slot(&frame, 2, Value::Nil).is_err());
    }

    #[test]
    fn register_spills_keep_forked_frames_and_other_objects() {
        let (frame, original) = State::default().allocate(
            "Frame", "Frame", IndexMap::new(), vec![Value::Nil, Value::int(1)],
        );
        let (other, original) = original.allocate("Array", "Array", IndexMap::new(), vec![]);
        let mut branch = original.clone();
        let unchanged = branch.object_ref(&frame).unwrap().clone();
        branch.spill_registers(&frame, &[Value::Nil, Value::int(1)]).unwrap();
        assert!(Rc::ptr_eq(branch.object_ref(&frame).unwrap(), &unchanged));
        branch.spill_registers(&frame, &[Value::Nil, Value::int(2)]).unwrap();
        assert_eq!(original.object(&frame).unwrap().data[1], Value::int(1));
        assert_eq!(branch.object(&frame).unwrap().data[1], Value::int(2));
        assert!(Rc::ptr_eq(original.object_ref(&other).unwrap(), branch.object_ref(&other).unwrap()));
    }
}
