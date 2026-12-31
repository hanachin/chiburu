//! A projected Hash is a set of named edges, never a complete table.
//! A write turns one edge into a cell owned by the original Hash. Calls
//! borrow the cell; all aliases in the caller continue to name its owner.
use super::{Demand, Path, SYMBOL_INPUT};
use crate::{
    builtins::Failure,
    machine::{Machine, Step},
    request_environment::{self as cells, Domain},
    runtime_hashes::Allocation,
    value::Value,
};

pub(crate) const OWNER: &str = "SharedSymbolHash";

impl Demand {
    pub(crate) fn symbol_store(&self) -> bool {
        self.writable && self.argument.is_none() && self.domain.is_some()
            && matches!(self.path.as_slice(), [_, field] if field.starts_with(':'))
    }
}

// Only suspend the failed arm. Reachable siblings can require other
// fields of this very same projection. The discarded arm has no result
// and therefore contributes no values to a join or following statement.
#[derive(Default)]
pub(crate) struct Stores(Option<Demand>);

impl Stores {
    pub(crate) fn suspend(&mut self, demand: Demand) -> Result<(), Failure> {
        let Some(first) = &mut self.0 else { self.0 = Some(demand); return Ok(()) };
        if !std::rc::Rc::ptr_eq(&first.token, &demand.token)
            || first.path[0] != demand.path[0] || first.record != demand.record
        {
            return Err(Failure::NeedProjection(demand));
        }
        let mut add = |key: &str, domain: Domain| {
            if key == first.path[1] {
                first.domain = first.domain.map(|d| d.union(domain));
            } else {
                first.siblings.entry(key.to_owned()).and_modify(|d| *d = d.union(domain)).or_insert(domain);
            }
        };
        add(&demand.path[1], demand.domain.expect("typed Symbol store"));
        for (key, domain) in demand.siblings { add(&key, domain); }
        Ok(())
    }

    pub(crate) fn finish(self, result: Result<(), Failure>) -> Result<(), Failure> {
        match self.0 {
            Some(first) if !matches!(result, Err(Failure::Budget(_))) => Err(Failure::NeedProjection(first)),
            _ => result,
        }
    }
}

pub(crate) fn access(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Step, Failure> {
    let (key, write) = match (name, args) {
        ("[]", [key]) => (key, None),
        ("[]=", [key, value]) => (key, Some(value)),
        _ => return Err("projected Hash requires a checked Symbol lookup or assignment".into()),
    };
    let key = crate::branch_facts::symbol(m, key).ok_or("projected Hash needs a known Symbol key")?;
    for (owner, method, private) in [
        ("Hash", name, implicit), ("Symbol", "hash", false), ("Symbol", "eql?", false),
    ] {
        crate::dynamic::verify(m, owner, method, private)?;
    }
    if m.world.lookup("Hash", name, implicit, true, false, None)?.is_some() {
        return Err("projected Hash access has a Ruby override".into());
    }
    let field = format!(":{key}");
    let slot = m.state.object(receiver)?.ivars.get(&field).cloned();
    let shared = slot.as_ref().and_then(cells::shared);
    let (value, action) = if let Some(value) = write {
        if m.state.frozen.contains(&receiver.local()?) {
            return Err("frozen projected Hash".into());
        }
        let formal = m.native_frame.as_ref().and_then(|f| f.projection.as_ref()).map(|(formal, _)| formal);
        let value = m.resolve(value);
        let Some((pointer, domain)) = shared else {
            let domain = cells::collection_store_domain(m, &value)
                .or_else(|| Domain::for_field(m, &value, &Value::Bool(true)))
                .ok_or("unrepresented projected Hash value")?;
            let formal = formal.ok_or("write to an unshared Hash key")?;
            return Err(formal.widen(receiver, &field, domain));
        };
        m.check_projected_field(receiver, &field, true)?;
        let formal = formal.cloned();
        let action = cells::write_cell(m, pointer.clone(), &value, domain, |domain| {
            formal.as_ref().map_or_else(|| "shared Hash value domain changed".into(),
                |formal| formal.widen(receiver, &field, domain))
        })?;
        (value, Some(action))
    } else {
        crate::dynamic::verify(m, "Hash", "default", false)?;
        if m.world.lookup("Hash", "default", false, true, false, None)?.is_some() {
            return Err("projected Hash default has a Ruby override".into());
        }
        m.check_projected_field(receiver, &field, false)?;
        if let Some((pointer, domain)) = shared {
            cells::read_field(m, pointer.clone(), domain)
        } else {
            if slot.is_none() && m.state.object(receiver)?.kind == SYMBOL_INPUT {
                return Err("missing projected Hash input".into());
            }
            (m.resolve(slot.as_ref().unwrap_or(&Value::Nil)), None)
        }
    };
    if action.is_none() {
        crate::arrays::returning(m, value, destination)?
    } else {
        crate::arrays::returning_with_action(m, value, destination, action)?
    }.ok_or_else(|| "missing projected Hash result".into())
}

// Rebase a write on the outer projection or learn it on the actual
// allocation. No callee-local expression ID is retained in the contract.
pub(crate) fn learn(
    m: &Machine, receiver: &Value, mut demand: Demand,
) -> Result<(u64, Vec<Path>), Failure> {
    let [name, field] = demand.path.as_slice() else { return Err("nested projected Hash write".into()) };
    let table = m.state.object(receiver)?.ivars.get(name).ok_or("missing projected Hash owner")?;
    let domain = demand.domain.ok_or("projected Hash write needs a domain")?;
    if let Some((formal, _)) = m.native_frame.as_ref().and_then(|frame| frame.projection.as_ref()) {
        if formal.contains(table) {
            let mut failure = formal.widen(table, field, domain);
            if let Failure::NeedProjection(parent) = &mut failure {
                parent.siblings = demand.siblings;
            }
            return Err(failure);
        }
    }
    let id = table.local()?;
    let mut pass = m.native_admission.borrow_mut();
    let mut paths = Vec::new();
    let siblings = std::mem::take(&mut demand.siblings);
    for (field, domain) in std::iter::once((field.clone(), domain)).chain(siblings) {
        demand.path[1] = field;
        demand.domain = Some(domain);
        let known = pass.fields.writable(demand.record).any(|p| p == &demand.path);
        if !known { pass.learn_binding(&demand)?; }
        let slot = pass.field_domains.entry(demand.record).or_default().entry(demand.path.clone()).or_default();
        *slot = Some(slot.map_or(domain, |d| d.union(domain)));
        paths.push(demand.path.clone());
    }
    Ok((id, paths))
}

pub(crate) fn prepare(
    m: &mut Machine, id: u64, record: u64, path: &Path,
) -> Result<Vec<Allocation>, Failure> {
    let written = m.native_admission.borrow().field_domains.get(&record).and_then(|p| p.get(path))
        .copied().flatten().ok_or("unbound projected Hash write")?;
    let reference = Value::Local(id);
    let object = m.state.object(&reference)?;
    if m.state.frozen.contains(&id) || m.state.runtime_hashes.contains_key(&id)
        || object.kind != OWNER && !(super::plain_symbol_keys(object, super::LIMIT) && crate::hash_keys::covers_symbol_entries(object))
        || object.site.contains_key(crate::class_objects::SINGLETON_SLOT)
    {
        return Err("projected write requires a plain writable Symbol Hash".into());
    }
    let field = path.last().ok_or("empty Hash key path")?;
    let initial = super::field_value(object, field).cloned().unwrap_or(Value::Nil);
    if let Some((pointer, current)) = cells::shared(&initial) {
        if current.union(written) == current { return Err("projected Hash type did not advance".into()); }
        m.state = m.state.write(&reference, field, cells::cell(pointer.clone(), current.union(written)))?;
        return Ok(vec![]);
    }
    let (initial, mut allocations) = cells::represented(m, &initial)?;
    let present = Value::Bool(true);
    let seed = Domain::for_field(m, &initial, &present).ok_or("unrepresented projected Hash seed")?;
    let (binding, allocation) = cells::prepare_cell(m, &initial, present, seed.union(written));
    allocations.push(allocation);
    crate::runtime_hashes::mark_escape(m, &initial);
    m.state = m.state.update(&reference, |table| {
        if table.kind == "Hash" {
            table.kind = OWNER.into();
            for (key, value) in table.pairs.drain(..) {
                let Value::Symbol(key) = key else { unreachable!() };
                table.ivars.insert(format!(":{key}"), value);
            }
            table.hash_index = None;
            table.hash_indexed = false;
        }
        table.ivars.insert(field.clone(), binding);
    })?;
    Ok(allocations)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::rc::Rc;

    #[test]
    fn suspended_stores_share_only_a_live_projection_and_hash_owner() {
        let write = Demand {
            record: 1, function: 0, token: Rc::new(()), argument: None,
            path: vec!["@a".into(), ":n".into()], writable: true, dictionary: false,
            domain: Some(Domain::cursor()), following: Vec::new(), siblings: Default::default(),
        };
        let mut batch = Stores::default();
        batch.suspend(write.clone()).unwrap();
        let mut sibling = write.clone();
        sibling.path[1] = ":x".into();
        batch.suspend(sibling.clone()).unwrap();
        let string = Domain::from(crate::expr::Encoding::Utf8);
        sibling.domain = Some(string);
        batch.suspend(sibling.clone()).unwrap();
        assert!(batch.suspend(Demand { token: Rc::new(()), ..sibling.clone() }).is_err());
        sibling.path[0] = "@b".into();
        assert!(batch.suspend(sibling).is_err());
        let Err(Failure::NeedProjection(found)) = batch.finish(Ok(())) else { panic!() };
        assert_eq!(found.path, write.path);
        assert_eq!(found.domain, write.domain);
        assert_eq!(found.siblings.len(), 1);
        assert_eq!(found.siblings[":x"], Domain::cursor().union(string));
    }
}
