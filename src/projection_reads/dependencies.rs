//! The initialized heap is the common origin of all admission passes. A
//! request shadows individual fields in world_ivars. Key by object identity
//! (not access path), so aliases meet and a cycle needs no recursive walk.
use crate::{machine::Machine, value::Value};
use std::collections::{BTreeSet, HashMap};

#[derive(Debug, Clone, Default)]
pub(crate) struct Dependencies {
    objects: HashMap<Value, Access>,
    inputs: Vec<InputAccess>,
}

// Record operand positions, never the temporary IDs of a probe. Preserve
// order so reading a child establishes its path before observing its fields.
#[derive(Debug, Clone)]
struct InputAccess {
    owner: usize,
    field: String,
    child: Option<usize>,
    write: bool,
}

#[derive(Debug, Clone, Default)]
struct Access {
    whole: bool,
    reads: BTreeSet<String>,
    writes: BTreeSet<String>,
}

pub(crate) fn stable_dispatch(m: &Machine) -> bool {
    m.world.dispatch_unchanged() && !m.world.request_dispatch_changed && !m.world.request_constants_changed
        && m.world.request_classes.is_empty() && m.world.request_lexical.is_empty()
        && m.world.request_closures.is_empty() && m.world.request_singletons.is_empty()
}

// The original saved reference may already have been materialized. Only
// immutable evidence about its contents permits using it as an input again.
pub(crate) fn available(m: &Machine, value: &Value) -> bool {
    !m.state.forbidden_saved_reads.contains(value)
        && !matches!(value, Value::Saved(id) if m.shared_saved_collections.contains_key(id))
        && (!m.state.aliases.contains_key(value) || matches!(value, Value::Saved(id)
            if m.saved_unchanged(*id) && match m.resolve(value) {
                Value::Local(local) => !m.state.runtime_arrays.contains_key(&local)
                    && !m.state.runtime_hashes.contains_key(&local),
                other => !m.state.escaped_bytes.contains(&other),
            }))
}

impl Dependencies {
    pub(super) fn observe_input(&mut self, owner: usize, field: &str, child: Option<usize>, write: bool) {
        self.inputs.push(InputAccess { owner, field: field.to_owned(), child, write });
    }

    pub(crate) fn wrote_input(&self, index: usize, field: &str) -> bool {
        self.inputs.iter().any(|a| a.write && a.owner == index && a.field == field)
    }

    pub(crate) fn covered(&self, receiver: &Value, includes: impl Fn(usize, &str) -> bool) -> bool {
        self.inputs.iter().all(|a| includes(a.owner, &a.field))
            && self.objects.get(receiver).is_none_or(|access| {
                !access.whole && access.reads.iter().chain(&access.writes).all(|k| includes(0, k))
            })
    }

    // The probe operates on a private heap. Its successful reads and stores
    // are not evidence that the caller's specialized ABI provides those slots.
    // Recheck on every binding, even for identical (possibly absent) fields.
    pub(crate) fn permits_inputs(&self, m: &Machine, actuals: &[Value]) -> bool {
        self.inputs.iter().all(|access| {
            let owner = &actuals[access.owner];
            (access.write || !m.state.forbidden_saved_reads.contains(owner))
                && m.check_projected_field(owner, &access.field, access.write).is_ok()
        })
    }

    pub(crate) fn replay_inputs(&self, m: &Machine, actuals: &[Value]) {
        let Some(capture) = &m.projection_capture else { return };
        let mut capture = capture.borrow_mut();
        for access in &self.inputs {
            let child = access.child.map_or(&Value::Nil, |i| &actuals[i]);
            capture.observe(&actuals[access.owner], &access.field, child, access.write);
        }
    }

    pub(super) fn observe(&mut self, owner: &Value, field: &str, write: bool) {
        let access = self.objects.entry(owner.clone()).or_default();
        if write { access.writes.insert(field.into()); }
        else { access.reads.insert(field.into()); }
    }

    pub(crate) fn whole(&mut self, owner: Value) {
        self.objects.entry(owner).or_default().whole = true;
    }

    pub(crate) fn finish(m: &mut Machine, references: impl IntoIterator<Item = Value>) -> Option<Self> {
        let capture = m.projection_capture.take()?;
        let mut deps = capture.borrow_mut().saved.take()?;
        for owner in references {
            deps.objects.entry(owner).or_default();
        }
        Some(deps)
    }

    pub(crate) fn wrote(&self, owner: &Value, key: &str) -> bool {
        self.objects.get(owner).is_some_and(|access| access.writes.contains(key))
    }

    pub(crate) fn owners(&self) -> impl Iterator<Item = &Value> {
        self.objects.keys()
    }

    // A nested proof must leave the same guards as walking its body.
    pub(crate) fn include_saved(&mut self, other: &Self) {
        for (owner, evidence) in &other.objects {
            let access = self.objects.entry(owner.clone()).or_default();
            access.whole |= evidence.whole;
            access.reads.extend(evidence.reads.iter().cloned());
            access.writes.extend(evidence.writes.iter().cloned());
        }
    }

    pub(crate) fn permits(&self, m: &Machine) -> bool {
        self.permits_bound(m, None)
    }

    // A continuation has verified coverage of each observed receiver field.
    // Other objects must still be disjoint from the fields in the proof.
    pub(crate) fn permits_bound(&self, m: &Machine, bound: Option<&Value>) -> bool {
        self.objects.iter().all(|(owner, access)| {
            if !available(m, owner) { return false; }
            if let Some(changes) = m.state.world_ivars.get(owner) {
                // Only ordinary instances with tracked accesses can be split.
                if access.whole || !matches!(owner, Value::Saved(id) if m.world.objects[id]["kind"] == "Instance") {
                    return false;
                }
                if bound != Some(owner) && (access.reads.is_empty() && access.writes.is_empty()
                    || changes.keys().any(|key| access.reads.contains(key) || access.writes.contains(key)))
                { return false; }
            }
            access.reads.iter().all(|key| m.check_projected_field(owner, key, false).is_ok())
                && access.writes.iter().all(|key| m.check_projected_field(owner, key, true).is_ok())
        })
    }
}
