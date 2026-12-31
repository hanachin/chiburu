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

pub(crate) fn access(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Step, Failure> {
    let (key, write) = match (name, args) {
        ("[]", [key]) => (key, None),
        ("[]=", [key, value]) => (key, Some(value)),
        _ => return Err("projected Hash requires a checked Symbol lookup or assignment".into()),
    };
    let key = if let Some(name) = crate::branch_facts::symbol(m, key) {
        name
    } else {
        let choices = crate::branch_facts::symbol_choices(m, key)
            .ok_or("projected Hash needs a known Symbol key")?;
        if choices.len() > 1 { return Err(Failure::Refine(choices[0].0.clone())); }
        choices[0].1.clone()
    };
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
        if let Some(outer) = super::collectors::frozen_input(m, &value) { return Err(outer); }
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
    let siblings = demand.siblings.take().unwrap_or_default();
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
    // A literal can still belong to the initialization snapshot. Bind it
    // on the owning path so aliases keep the same mutable Ruby object.
    let initial = m.materialize(&initial)?;
    let (initial, mut allocations) = cells::represented(m, &initial).map_err(|failure| match failure {
        Failure::Refusal(reason) => Failure::Refusal(format!("projected Hash {field}: {reason}")),
        error => error,
    })?;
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
