//! Suspend only the paths that require a new store representation.
//! Recheck every store against the new contract on replay.
use crate::{
    builtins::Failure,
    heap_regions::Regions,
    projection_reads::Demand,
    request_environment::Domain,
};

// Only suspend the failed arm. Reachable siblings can require other
// fields of this very same projection. The discarded arm has no result
// and therefore contributes no values to a join or following statement.
#[derive(Default)]
pub(crate) enum Stores {
    #[default]
    Empty,
    Fields(Box<Demand>),
    Collector(u64, Box<Regions>),
}

impl Stores {
    pub(crate) fn suspend(&mut self, demand: Demand) -> Result<(), Failure> {
        let first = match self {
            Self::Empty => { *self = Self::Fields(Box::new(demand)); return Ok(()) }
            Self::Fields(first) => first,
            Self::Collector(..) => return Err(Failure::NeedProjection(demand)),
        };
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

    pub(crate) fn collector(&mut self, owner: u64, next: Box<Regions>) -> Result<(), Failure> {
        match self {
            Self::Empty => *self = Self::Collector(owner, next),
            Self::Collector(id, prior) if *id == owner => {
                let Some(merged) = prior.combine_collectors(&next) else {
                    return Err(Failure::NeedHashPromotion(owner, Some(next)));
                };
                **prior = merged;
            }
            _ => return Err(Failure::NeedHashPromotion(owner, Some(next))),
        }
        Ok(())
    }

    pub(crate) fn pending(&self) -> bool {
        !matches!(self, Self::Empty)
    }

    pub(crate) fn finish(self, result: Result<(), Failure>) -> Result<(), Failure> {
        if matches!(result, Err(Failure::Budget(_))) { return result; }
        match self {
            Self::Empty => result,
            Self::Fields(first) => Err(Failure::NeedProjection(*first)),
            Self::Collector(id, contract) => Err(Failure::NeedHashPromotion(id, Some(contract))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::rc::Rc;

    #[test]
    fn suspended_stores_share_only_a_live_projection_and_hash_owner() {
        let write = Demand {
            record: 1, function: 0, token: Rc::new(()), argument: None,
            path: vec!["@a".into(), ":n".into()], writable: true, dictionary: false, collector: None,
            domain: Some(Domain::cursor()), following: Vec::new(), reader: None, siblings: Default::default(),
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
