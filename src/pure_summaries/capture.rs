//! Source proofs have no expression IDs, so they can survive changes to
//! the arena and native function order. Keep the normal admission and
//! saved-object checks at every use, including the first after a load.
use super::{Argument, Proof, Signature};
use crate::{load_hints::inputs::{self, Evidence, Inputs}, value::Value, world::World};
use std::{cell::RefCell, collections::HashMap, rc::Rc};

pub(super) type NarrowKey = (u64, Argument, Vec<Argument>);

#[derive(Debug)]
pub(super) struct Source {
    inputs: Inputs,
    evidence: Evidence,
    visits: u64,
}

impl Source {
    pub(super) fn record<T>(world: &World, rid: u64, visits: &mut u64, evaluate: impl FnOnce(&mut u64) -> T, success: impl FnOnce(&T) -> bool)
        -> (T, Option<Rc<Self>>)
    {
        if !CACHE.with_borrow(|c| c.enabled) { return (evaluate(visits), None); }
        let before = *visits;
        inputs::start(rid, usize::MAX);
        let result = evaluate(visits);
        let inputs = inputs::finish();
        if !success(&result) { return (result, None); }
        let evidence = inputs.observe(world).ok();
        (result, evidence.map(|evidence| Rc::new(Self { inputs, evidence, visits: *visits - before })))
    }

    fn valid(&self, world: &World) -> bool {
        self.inputs.observe(world).is_ok_and(|next| self.evidence.check(&next).is_ok())
    }

    pub(super) fn forward(source: Option<&Rc<Self>>) {
        if let Some(source) = source { source.inputs.forward(); } else { inputs::opaque(); }
    }
}

#[derive(Default)]
struct Image {
    narrow: HashMap<NarrowKey, (Value, Rc<Source>)>,
    independent: HashMap<Signature, Proof>,
}

#[derive(Default)]
struct Cache {
    enabled: bool,
    prior: Image,
    current: Image,
    hits: usize,
    saved: u64,
}

thread_local! {
    static CACHE: RefCell<Cache> = RefCell::default();
}

pub(crate) fn enable(enabled: bool) {
    CACHE.with_borrow_mut(|cache| cache.enabled = enabled);
}

pub(crate) fn extend() {
    CACHE.with_borrow_mut(|cache| {
        cache.prior = std::mem::take(&mut cache.current);
    });
}

pub(crate) fn restored() -> bool { CACHE.with_borrow(|cache| cache.hits != 0) }

pub(crate) fn finish(reporter: Option<crate::analysis_log::Reporter>) {
    let cache = CACHE.take();
    if let Some(reporter) = reporter.filter(|_| cache.hits > 0) {
        reporter.event("capture_source_proofs", serde_json::json!({
            "restored": cache.hits, "instruction_visits_saved": cache.saved,
        }));
    }
}

pub(super) fn narrow(world: &World, key: &NarrowKey) -> Option<(Value, Rc<Source>)> {
    CACHE.with_borrow_mut(|cache| {
        if !cache.enabled { return None; }
        let (value, source) = cache.prior.narrow.remove(key)?;
        if !source.valid(world) { return None; }
        cache.hits += 1;
        cache.saved += source.visits;
        Some((value, source))
    })
}

pub(super) fn save_narrow(key: &NarrowKey, value: &Value, source: &Rc<Source>) {
    CACHE.with_borrow_mut(|cache| {
        if cache.current.narrow.len() < 512 {
            cache.current.narrow.insert(key.clone(), (value.clone(), source.clone()));
        }
    });
}

pub(super) fn independent(world: &World, key: &Signature) -> Option<Proof> {
    CACHE.with_borrow_mut(|cache| {
        if !cache.enabled { return None; }
        let proof = cache.prior.independent.remove(key)?;
        if !proof.source.as_ref()?.valid(world) { return None; }
        cache.hits += 1;
        cache.saved += proof.visits;
        Some(proof)
    })
}

pub(super) fn save_independent(key: &Signature, proof: &Proof) {
    if proof.source.is_none() { return; }
    CACHE.with_borrow_mut(|cache| {
        if cache.current.independent.len() < super::PROBE_KEYS {
            cache.current.independent.insert(key.clone(), proof.clone());
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_folded_call_validates_its_reads_and_propagates_them_to_the_caller() {
        let image = |n| World::new(json!({
            "objects":[{"id":10,"ivars":{"@n":n}}], "classes":{}, "ireps":[{"id":1},{"id":2}]
        })).unwrap();
        let world = image(1);
        let key = (1, Argument::Saved(10), vec![]);
        enable(true);
        let (_, proof) = Source::record(&world, 1, &mut 0, |visits| {
            let _ = world.objects.get(&10);
            *visits += 4;
        }, |_| true);
        save_narrow(&key, &Value::int(1), &proof.unwrap());
        extend();
        inputs::start(2, 0);
        let (value, proof) = narrow(&image(1), &key).unwrap();
        Source::forward(Some(&proof));
        let parent = inputs::finish();
        assert!(parent.objects.contains(&10));
        assert!(parent.records.contains(&1));
        save_narrow(&key, &value, &proof);
        extend();
        assert!(narrow(&image(2), &key).is_none());
        finish(None);
    }
}
