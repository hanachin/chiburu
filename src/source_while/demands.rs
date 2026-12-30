//! A native body can reach the same source loop with different locals.
//! Only reuse *where to look* for loop inputs. Locations are rebound at
//! the current call. The usual ordered pass still checks every backedge,
//! and discovers further writes if another path becomes reachable.
use super::{Location, Machine, Types, Value, expr};
use crate::host_each::Changes;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, Default)]
pub(crate) struct Demands(BTreeMap<(u64, usize), Evidence>);

#[derive(Clone, Debug, Default)]
struct Evidence {
    // Schedule consumers of previously widened inputs after their
    // producers. Only register numbers survive, never a row or a type.
    carried: num_bigint::BigUint,
    cursors: BTreeSet<Owner>,
    strings: BTreeSet<u64>,
    fields: BTreeSet<(Owner, String)>,
    // Only integer widening thresholds, never a caller's concrete value.
    ranges: BTreeMap<(Owner, String), Thresholds>,
    collections: Vec<(Owner, crate::host_each::CollectionHint)>,
}

#[derive(Clone, Copy, Debug, Default)]
struct Thresholds {
    lower: Option<i64>,
    upper: Option<i64>,
}

impl Thresholds {
    fn observe(&mut self, prior: (i64, i64), next: (i64, i64)) {
        if next.0 < prior.0 {
            let bound = if next.0 < i64::from(i32::MIN) { crate::integer_limits::MINIMUM as i64 }
                else { i64::from(i32::MIN) };
            self.lower = Some(self.lower.map_or(bound, |x| x.min(bound)));
        }
        if next.1 > prior.1 {
            let bound = if next.1 > i64::from(i32::MAX) { crate::integer_limits::MAXIMUM as i64 }
                else { i64::from(i32::MAX) };
            self.upper = Some(self.upper.map_or(bound, |x| x.max(bound)));
        }
    }

    fn extend(self, current: &mut (i64, i64)) {
        if let Some(lo) = self.lower { current.0 = current.0.min(lo); }
        if let Some(hi) = self.upper { current.1 = current.1.max(hi); }
    }
}

// No Local, expression, row or frame identifier survives the activation.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct Owner {
    register: usize,
    root_class: String,
    through: Option<String>,
    class: String,
}

fn root(m: &Machine, register: usize) -> Option<u64> {
    let frame = m.stack.last()?;
    let value = if register == 0 { &frame.receiver } else { frame.registers.get(register)? };
    m.resolve(value).local().ok()
}

impl Owner {
    fn locate(m: &Machine, id: u64) -> Option<Self> {
        let class = &m.state.heap.get(&id)?.class;
        for register in 0..m.stack.last()?.record.nlocals {
            let Some(base) = root(m, register) else { continue };
            let Some(object) = m.state.heap.get(&base) else { continue };
            let through = if id == base {
                None
            } else if let Some((key, _)) = object.ivars.iter().find(|(_, v)| **v == Value::Local(id)) {
                Some(key.clone())
            } else { continue };
            return Some(Self { register, root_class: object.class.clone(), through, class: class.clone() });
        }
        None
    }

    fn bind(&self, m: &Machine) -> Option<u64> {
        let base = root(m, self.register)?;
        let object = m.state.heap.get(&base)?;
        if object.class != self.root_class { return None; }
        let id = match &self.through {
            None => base,
            Some(key) => m.resolve(object.ivars.get(key)?).local().ok()?,
        };
        (m.state.heap.get(&id)?.class == self.class && !m.state.frozen.contains(&id)).then_some(id)
    }
}

impl Demands {
    pub(super) fn prioritize(&self, rid: u64, header: usize, candidates: &mut num_bigint::BigUint) {
        if let Some(hints) = self.0.get(&(rid, header)) {
            let relevant = &*candidates & &hints.carried;
            if relevant.bits() != 0 { *candidates = relevant; }
        }
    }

    pub(super) fn widening(&mut self, m: &Machine, rid: u64, header: usize, slots: &[usize],
        fields: &[Location], prior: &[super::Operand], next: &[super::Operand])
    {
        let Some(hints) = self.0.get_mut(&(rid, header)) else { return };
        for (&register, (a, b)) in slots.iter().zip(prior.iter().zip(next)) {
            if a != b { hints.carried.set_bit(register as u64, true); }
        }
        for (field, (a, b)) in fields.iter().zip(prior.iter().zip(next).skip(slots.len())) {
            if a.types != Types::INT || b.types != Types::INT || a.integer == b.integer { continue; }
            if let (Location::Ivar(id, key), Some(from), Some(to)) = (field, a.integer, b.integer) {
                if let Some(owner) = Owner::locate(m, *id) {
                    hints.ranges.entry((owner, key.clone())).or_default().observe(from, to);
                }
            }
        }
    }

    pub(super) fn extend_integer(&self, m: &Machine, rid: u64, header: usize, field: &Location,
        current: &mut super::Operand)
    {
        if current.types != Types::INT { return; }
        let Some(hints) = self.0.get(&(rid, header)) else { return };
        let (Location::Ivar(id, key), Some(bounds)) = (field, current.integer.as_mut()) else { return };
        if let Some(owner) = Owner::locate(m, *id) {
            if let Some(hint) = hints.ranges.get(&(owner, key.clone())) { hint.extend(bounds); }
        }
    }

    // A nested recursive call may be the last branch to request a
    // shared cursor. Remember its source path, never the cell itself.
    pub(super) fn cursor(&mut self, m: &Machine, rid: u64, header: usize, id: u64) {
        if self.0.len() >= 256 && !self.0.contains_key(&(rid, header)) { return; }
        if let Some(owner) = Owner::locate(m, id) {
            self.0.entry((rid, header)).or_default().cursors.insert(owner);
        }
    }

    pub(super) fn cursors(&self, m: &Machine, rid: u64, header: usize) -> Option<Vec<super::Input>> {
        let hints = self.0.get(&(rid, header))?;
        let mut inputs = BTreeSet::new();
        for owner in &hints.cursors {
            let Some(id) = owner.bind(m) else { continue };
            if m.source_loop.as_ref().map(|p| p.first_local).or(m.suspended_loop)
                .is_some_and(|first| id < first) { continue; }
            let object = &m.state.heap[&id];
            let mut fields = object.ivars.values().filter(|v| crate::request_environment::shared(v).is_none()).peekable();
            if object.kind == "StringScanner" && object.site.is_empty() && fields.peek().is_some()
                && fields.all(|v| expr::types(&m.resolve(v)) == Some(Types::INT))
            {
                inputs.insert(super::Input::Cursor(id));
            }
        }
        (!inputs.is_empty()).then(|| inputs.into_iter().collect())
    }

    pub(super) fn observe(&mut self, m: &Machine, rid: u64, header: usize, extra: &[Location], changes: &Changes) {
        if self.0.len() >= 256 && !self.0.contains_key(&(rid, header)) { return; }
        let hints = self.0.entry((rid, header)).or_default();
        for field in extra {
            if let Location::Ivar(id, name) = field {
                if let Some(owner) = Owner::locate(m, *id) {
                    hints.fields.insert((owner, name.clone()));
                }
            }
        }
        hints.strings.extend(&changes.frozen_strings);
        if changes.has_collections() {
            hints.collections = changes.hints(m).and_then(|items| items.into_iter().map(|(id, hint)|
                Some((Owner::locate(m, id)?, hint))).collect()).unwrap_or_default();
        }
    }

    pub(super) fn rebind(&self, m: &Machine, rid: u64, header: usize, fields: &[Location], count: usize)
        -> Option<(Vec<Location>, Changes)>
    {
        let hints = self.0.get(&(rid, header))?;
        let mut changes = Changes::default();
        for (owner, hint) in &hints.collections {
            if !hint.bind(m, owner.bind(m)?, &mut changes) { return None; }
        }
        for &id in &hints.strings {
            let key = Value::Saved(id);
            if !m.state.aliases.contains_key(&key) && !m.state.forbidden_saved_reads.contains(&key)
                && m.world.objects.get(&id).is_some_and(|s| s["kind"] == "String" && s["frozen"] == true
                    && s["singleton_class"].is_null() && s.get("class").is_none_or(|c| c == "String"))
            {
                changes.frozen_strings.insert(id);
            }
        }
        let mut extra = BTreeSet::new();
        for (owner, key) in &hints.fields {
            let Some(id) = owner.bind(m) else { continue };
            let field = Location::Ivar(id, key.clone());
            if fields.contains(&field) { continue; }
            let Ok(v) = field.read(&m.state) else { continue };
            let value = m.resolve(&v);
            // A string buffer can be an alias shared by two live inputs.
            // Wait for the current body's own alias proof in that case.
            if expr::types(&value).is_some_and(|t| t.subset(Types::INT.union(Types::NIL).union(Types::BOOL)))
                && super::Operand::from_value(m, &value).is_some()
            {
                extra.insert(field);
            }
        }
        if count + extra.len() > 256 || extra.is_empty() && changes.frozen_strings.is_empty() && !changes.has_collections() { return None; }
        Some((extra.into_iter().collect(), changes))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{machine::Call, world::World};

    #[test]
    fn replay_widens_only_moving_endpoints_and_never_narrows_a_new_input() {
        let mut range = Thresholds::default();
        range.observe((0, 0), (0, 42));
        let mut incoming = (-6, 3);
        range.extend(&mut incoming);
        assert_eq!(incoming, (-6, i64::from(i32::MAX)));
        let mut wide = (1, crate::integer_limits::MAXIMUM as i64);
        range.extend(&mut wide);
        assert_eq!(wide, (1, crate::integer_limits::MAXIMUM as i64));
        range.observe((0, 0), (-1, crate::integer_limits::MAXIMUM as i64));
        range.extend(&mut incoming);
        assert_eq!(incoming, (i64::from(i32::MIN), crate::integer_limits::MAXIMUM as i64));
    }

    #[test]
    fn only_prioritize_replayed_slots_when_the_current_loop_can_suspend_them() {
        use num_bigint::BigUint;
        let mut demands = Demands::default();
        demands.0.entry((4, 3)).or_default().carried = BigUint::from(0b110u32);
        let mut safe = BigUint::from(0b101u32);
        demands.prioritize(4, 7, &mut safe);
        assert_eq!(safe, BigUint::from(0b101u32));
        demands.prioritize(4, 3, &mut safe);
        assert_eq!(safe, BigUint::from(0b100u32));
        let mut other = BigUint::from(1u32);
        demands.prioritize(4, 3, &mut other);
        assert_eq!(other, BigUint::from(1u32));
    }

    #[test]
    fn shared_counter_requests_follow_the_current_cursor_not_its_old_id() {
        let mut m = Machine::new(World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [],
            "ireps": [{"id": 1, "nregs": 4, "nlocals": 2, "ilen": 1, "instructions": [
                {"pc": 0, "op": "RETURN", "args": [0]}
            ]}]
        })).unwrap()).unwrap();
        let (root, state) = m.state.allocate("Root", "Instance", Default::default(), vec![]);
        let (a, state) = state.allocate("Cursor", "StringScanner", Default::default(), vec![]);
        let (b, state) = state.allocate("Cursor", "StringScanner", Default::default(), vec![]);
        m.state = state.write(&root, "@input", a.clone()).unwrap()
            .write(&a, "@count", Value::int(1)).unwrap()
            .write(&b, "@count", Value::int(2)).unwrap();
        m.enter(Call { rid: 1, receiver: root.clone(), args: vec![], closure: Value::Nil,
            block: Value::Nil, keywords: vec![], entry: None, destination: 1 }).unwrap();
        let mut cache = Demands::default();
        cache.cursor(&m, 1, 0, a.local().unwrap());
        m.state = m.state.write(&root, "@input", b.clone()).unwrap();
        assert_eq!(cache.cursors(&m, 1, 0).unwrap(), [super::super::Input::Cursor(b.local().unwrap())]);
        assert!(cache.cursors(&m, 1, 1).is_none());
        m.suspended_loop = Some(m.state.next_id);
        assert!(cache.cursors(&m, 1, 0).is_none());
        m.suspended_loop = None;
        m.state = m.state.write(&b, "@count", Value::text("unknown")).unwrap();
        assert!(cache.cursors(&m, 1, 0).is_none());
    }

    #[test]
    fn a_loop_hint_follows_the_current_owner_and_rechecks_snapshot_reads() {
        let mut m = Machine::new(World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [
                {"id": 3, "kind": "String", "frozen": true, "bytes": "78"}
            ],
            "ireps": [{"id": 1, "nregs": 4, "nlocals": 2, "ilen": 1, "instructions": [
                {"pc": 0, "op": "RETURN", "args": [0]}
            ]}]
        })).unwrap()).unwrap();
        let (root, state) = m.state.allocate("Root", "Instance", Default::default(), vec![]);
        let (a, state) = state.allocate("Child", "Instance", Default::default(), vec![]);
        let (b, state) = state.allocate("Child", "Instance", Default::default(), vec![]);
        m.state = state.write(&root, "@child", a.clone()).unwrap()
            .write(&a, "@count", Value::int(1)).unwrap()
            .write(&b, "@count", Value::int(2)).unwrap();
        m.enter(Call { rid: 1, receiver: root.clone(), args: vec![], closure: Value::Nil,
            block: Value::Nil, keywords: vec![], entry: None, destination: 1 }).unwrap();
        let mut cache = Demands::default();
        let mut changes = Changes::default();
        changes.frozen_strings.insert(3);
        cache.observe(&m, 1, 0, &[Location::Ivar(a.local().unwrap(), "@count".into())], &changes);
        assert!(cache.rebind(&m, 1, 0, &[], 0).unwrap().1.frozen_strings.contains(&3));
        m.state = m.state.write(&root, "@child", b.clone()).unwrap();
        m.state.forbidden_saved_reads.insert(Value::Saved(3));
        let (extra, changes) = cache.rebind(&m, 1, 0, &[], 0).unwrap();
        assert_eq!(extra, [Location::Ivar(b.local().unwrap(), "@count".into())]);
        assert_eq!(extra[0].read(&m.state).unwrap(), Value::int(2));
        assert!(changes.frozen_strings.is_empty());
        m.state = m.state.write(&b, "@count", Value::text("different")).unwrap();
        assert!(cache.rebind(&m, 1, 0, &[], 0).is_none());
    }
}
