//! Explicit read dependencies and atomic restoration of transitive functions.
//! Facts are checked, never replayed from a cached function.
use crate::{
    ids::{FunctionId, NameId},
    plan::Plan,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    rc::Rc,
};
pub use crate::fact_keys::FactSet;
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Domain {
    Set(FactSet),
    Map(BTreeMap<NameId, FactSet>),
}
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Facts(pub BTreeMap<NameId, Domain>);
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Query {
    Member(NameId),
    Whole,
    Length,
    Present(NameId),
    Entry(NameId),
    Keys,
    Includes(BTreeSet<NameId>),
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Observed {
    Bool(bool),
    Count(usize),
    Set(BTreeSet<NameId>),
    Entry(Option<FactSet>),
    Domain(Domain),
}
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Key {
    pub domain: NameId,
    pub query: Query,
}
impl Facts {
    pub fn observe(&self, key: &Key) -> Result<Observed, String> {
        let value = self.0.get(&key.domain).ok_or("missing fact domain")?;
        Ok(match (&key.query, value) {
            (Query::Member(k), Domain::Set(s)) => Observed::Bool(s.contains(k)),
            (Query::Includes(required), Domain::Set(s)) => Observed::Bool(s.includes(required)),
            (Query::Whole, v) => Observed::Domain(v.clone()),
            (Query::Length, Domain::Set(s)) => Observed::Count(s.len()),
            (Query::Length, Domain::Map(m)) => Observed::Count(m.len()),
            (Query::Present(k), Domain::Map(m)) => Observed::Bool(m.contains_key(k)),
            (Query::Entry(k), Domain::Map(m)) => Observed::Entry(m.get(k).cloned()),
            (Query::Keys, Domain::Map(m)) => Observed::Set(m.keys().copied().collect()),
            _ => return Err("fact query/domain mismatch".into()),
        })
    }
}
#[derive(Clone, Debug, Default)]
pub struct Dependencies {
    pub reads: BTreeMap<Key, Observed>,
    pub unstable: bool,
}
impl Dependencies {
    pub fn read(&mut self, facts: &Facts, key: Key) -> Result<Observed, String> {
        let value = facts.observe(&key)?;
        if self.reads.get(&key).is_some_and(|old| old != &value) {
            self.unstable = true
        }
        self.reads.insert(key, value.clone());
        Ok(value)
    }
    pub fn publish_members(
        &mut self,
        facts: &mut Facts,
        domain: NameId,
        members: BTreeSet<NameId>,
    ) -> Result<(), String> {
        let Domain::Set(s) = facts.0.get_mut(&domain).ok_or("missing fact domain")? else {
            return Err("set publication".into());
        };
        s.publish(&members);
        self.read(
            facts,
            Key {
                domain,
                query: Query::Includes(members),
            },
        )?;
        Ok(())
    }
    pub fn valid(&self, facts: &Facts) -> bool {
        !self.unstable
            && self
                .reads
                .iter()
                .all(|(key, v)| facts.observe(key).as_ref() == Ok(v))
    }
}
#[derive(Clone, Debug)]
pub struct Function {
    pub id: FunctionId,
    pub plan: Plan,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Context {
    pub scope: u64,
    pub source: [u8; 32],
    pub options: [u8; 32],
}
#[derive(Clone, Debug)]
pub struct Entry {
    pub function: Rc<Function>,
    pub context: Context,
    pub dependencies: Dependencies,
    pub calls: Vec<FunctionId>,
    template: crate::sealed_body::Template,
}
#[derive(Clone, Debug, Default)]
pub struct Cache {
    pub entries: BTreeMap<FunctionId, Entry>,
}
#[derive(Clone, Debug, Default)]
pub struct Installed {
    pub functions: BTreeMap<FunctionId, Rc<Function>>,
    pub next_loop: u32,
}
impl Cache {
    pub fn publish(
        &mut self,
        function: Function,
        context: Context,
        dependencies: Dependencies,
        facts: &Facts,
    ) -> bool {
        if !dependencies.valid(facts) {
            return false;
        }
        let calls = function.plan.callees();
        let Some(template) = crate::sealed_body::Template::snapshot(&function.plan) else {
            return false;
        };
        self.entries.insert(
            function.id,
            Entry {
                function: Rc::new(function),
                context,
                dependencies,
                calls,
                template,
            },
        );
        true
    }
    pub fn restore(
        &self,
        start: FunctionId,
        ctx: &Context,
        facts: &Facts,
        out: &mut Installed,
    ) -> bool {
        let mut found = BTreeMap::new();
        let mut pending = vec![start];
        while let Some(id) = pending.pop() {
            if found.contains_key(&id) {
                continue;
            }
            let Some(entry) = self.entries.get(&id) else {
                return false;
            };
            if &entry.context != ctx || !entry.dependencies.valid(facts) {
                return false;
            }
            found.insert(id, entry);
            pending.extend(&entry.calls)
        }
        let mut next = out.next_loop;
        let mut prepared = vec![];
        for (id, entry) in found {
            let Some(function) = entry.template.replay(&entry.function, &mut next) else {
                return false;
            };
            prepared.push((id, function));
        }
        for (id, function) in prepared {
            out.functions.insert(id, function);
        }
        out.next_loop = next;
        true
    }
}
