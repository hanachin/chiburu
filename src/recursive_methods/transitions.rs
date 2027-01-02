//! Replay discarded iterations of a recursive body. Each entry maps one
//! observed input to the next result, starting at bottom. Seeding a cycle
//! with its previous fixed point could admit a larger solution.
//! Only the summary and heap effects cross arenas. The worklist still builds
//! and checks every published plan with this pass's functions and expressions.
use super::{BodyConditions, BodyReads, Function, Kind, Machine, Registry, Summary, Value, restart};
use crate::{heap_strings, native_admission};
use std::{cell::{Cell, RefCell}, collections::{BTreeMap, BTreeSet}, rc::Rc};

const MAX_TRANSITIONS: usize = 32;

#[derive(Debug, Default)]
pub(super) struct Cache {
    previous: Vec<Transition>,
    current: Vec<Transition>,
}

impl Cache {
    pub(super) fn advance(&mut self) {
        // Keep a successful transfer available through any number of
        // restarts, including passes which did not reach this method.
        self.current.append(&mut self.previous);
        self.current.truncate(MAX_TRANSITIONS);
        std::mem::swap(&mut self.current, &mut self.previous);
    }

    pub(super) fn publish(&mut self, candidates: Vec<Transition>, registry: &Registry) {
        for mut item in candidates {
            if self.current.len() == MAX_TRANSITIONS { break; }
            let f = &registry.functions[item.input.function.id];
            if let Some(body) = f.body.as_ref().filter(|_| f.passes > item.input.function.passes) {
                item.publication = Rc::downgrade(body);
                self.current.push(item);
            }
        }
    }
}

// Summary constants and exact results use literals, argument positions or
// snapshot identities. Collection provenance and projected children can
// carry private allocation or expression identities.
fn portable(s: &Summary) -> bool {
    s.hash_keys.is_none() && s.array_shape.as_ref().is_none_or(|shape| shape.scalar_only())
        && s.heap_regions.is_none() && s.throws.cases().next().is_none()
        && matches!(s.constant, None | Some(Value::Nil | Value::Bool(_) | Value::Integer(_)))
}

pub(super) fn eligible(m: &Machine, id: usize) -> bool {
    let registry = m.recursive_methods.borrow();
    let f = &registry.functions[id];
    f.lexical.is_none() && f.saved_arrays.is_empty() && !f.environment && f.projection.is_none() && f.receiver_kind.is_none()
        && f.assignment.is_none() && !f.string_producer && !f.value_producer
        && matches!(f.receiver, Value::Saved(_) | Value::Class(_))
        && f.active_exception.is_none()
        && portable(&f.summary) && f.cell_demands == Default::default()
        && !f.kinds.iter().any(|k| matches!(k, Kind::Exception(_) | Kind::ExceptionArray(_) | Kind::FreshHeap(..)))
        && m.restart_reuse.is_some() && crate::projection_reads::dependencies::stable_dispatch(m)
        && !m.method_resume.as_ref().is_some_and(|d| d.active())
        // Plain calls search in order by exact argument kinds. Only an
        // earlier specialization with the same kinds can intercept this
        // self-edge (e.g. with a different snapshot exclusion contract).
        && !registry.functions[..id].iter().any(|other| other.rid == f.rid && other.kinds == f.kinds)
}

#[derive(Debug)]
struct Input {
    journal: Option<crate::load_hints::inputs::Inputs>,
    function: Function,
    options: restart::Options,
    strings: (bool, bool, bool, bool),
    world: Rc<serde_json::Value>,
    source: im_rc::HashMap<u64, Rc<serde_json::Value>>,
    admission: native_admission::Pass,
    speculation: restart::Speculation,
}

#[derive(Debug)]
pub(super) struct Transition {
    input: Input,
    publication: std::rc::Weak<crate::plan::Plan>,
    effect: Rc<Effect>,
}

#[derive(Clone, Debug)]
struct Effect {
    reads: restart::Reads,
    before: heap_strings::Facts,
    after: heap_strings::Facts,
    writes: Option<BTreeSet<heap_strings::Slot>>,
    result: Summary,
    visits: u64,
}

pub(super) struct Capture {
    input: Input,
    outer: Option<Rc<RefCell<BTreeMap<u64, bool>>>>,
    admission: Option<Rc<RefCell<BTreeSet<u64>>>>,
    array: Option<Rc<Cell<bool>>>,
    visits: u64,
}

fn strings(m: &Machine) -> (bool, bool, bool, bool) {
    let arena = m.expressions.borrow();
    (arena.shared_string_writes, arena.shared_string_retags, arena.pin_string_copies, arena.shared_collection_freeze)
}

impl Capture {
    pub(super) fn start(m: &mut Machine, id: usize, reads: &mut BodyReads) -> Self {
        reads.writes = Some(Default::default());
        let function = m.recursive_methods.borrow().functions[id].clone();
        let rid = function.rid;
        let admission = m.native_admission.borrow();
        let journal = crate::load_hints::inputs::active().then(|| {
            crate::load_hints::inputs::start(rid, id);
            crate::load_hints::inputs::Inputs::default()
        });
        let input = Input {
            journal,
            function, options: restart::Options::for_body(m), strings: strings(m),
            world: m.world.snapshot.clone(), source: m.world.records.clone(),
            admission: admission.clone(), speculation: restart::Speculation::capture(&admission),
        };
        Self {
            input, visits: m.recursive_methods.borrow().visits,
            outer: m.restart_reads.replace(Default::default()),
            admission: m.restart_admission_reads.replace(Rc::new(RefCell::new(BTreeSet::from([rid])))),
            array: m.restart_array_domain_read.replace(Default::default()),
        }
    }

    pub(super) fn finish(mut self, m: &mut Machine) -> (Self, restart::Reads) {
        if self.input.journal.is_some() {
            self.input.journal = Some(crate::load_hints::inputs::finish());
        }
        let reads = restart::Reads::recorded(m);
        m.restart_reads = self.outer.take();
        m.restart_admission_reads = self.admission.take();
        m.restart_array_domain_read = self.array.take();
        reads.forward(m);
        (self, reads)
    }

    pub(super) fn retain(
        mut self, m: &Machine, registry: &Registry, before: &BodyConditions, body: &BodyReads,
        reads: restart::Reads,
    ) -> Option<Transition> {
        let initial = &mut self.input;
        let id = initial.function.id;
        let f = &registry.functions[id];
        let s = &f.summary;
        let admission = m.native_admission.borrow();
        if initial.journal.as_ref().is_some_and(|j| !j.external.is_empty() || !j.pending.is_empty())
            || body.unstable || body.published_call || body.projected_inline || body.pending.len() != 1
            || !body.pending.get(&id).is_some_and(|read| read.matches(&initial.function))
            || before.functions.len() != registry.functions.len() || before.rejected != registry.rejected_projections.len()
            || !m.heap_strings.borrow().includes(&before.heap)
            || f.cell_demands != Default::default() || !f.forwarded_stores.is_empty()
            || !initial.speculation.seal(&admission) || !initial.admission.same_inputs(&admission)
            || initial.admission.revision != admission.revision || initial.admission.dirty != admission.dirty
            || restart::admission_flags(&initial.admission) != restart::admission_flags(&admission)
            || m.method_resume.as_ref().is_some_and(|d| d.active()) || !portable(s)
        {
            return None;
        }
        let effect = Effect {
            reads, before: before.heap.clone(), after: m.heap_strings.borrow().clone(),
            writes: if body.heap.is_empty() { body.writes.clone() } else { None },
            result: s.clone(), visits: registry.visits - self.visits,
        };
        Some(Transition { input: self.input, publication: Default::default(), effect: Rc::new(effect) })
    }
}

pub(super) fn restore(m: &Machine, id: usize) -> bool {
    let cache = m.restart_reuse.as_ref().unwrap().borrow();
    let mut registry = m.recursive_methods.borrow_mut();
    let f = &mut registry.functions[id];
    for transition in &cache.transitions.previous {
        let i = &transition.input;
        let t = &transition.effect;
        let admission = m.native_admission.borrow();
        if !restart::same_contract(&i.function, f) || i.function.summary != f.summary
            || i.options != restart::Options::for_body(m)
            || !Rc::ptr_eq(&i.world, &m.world.snapshot) || !i.source.ptr_eq(&m.world.records)
            || i.strings != strings(m)
            || i.admission.recursive_byte_sharing_used && !admission.recursive_byte_sharing_used
            || !i.speculation.accounted_for(&admission)
            || !admission.satisfies_transfer(&i.admission, &t.reads.admission, i.journal.as_ref())
            || t.reads.discovered.iter().any(|(rid, v)| m.discovered_native_methods.contains(rid) != *v)
        {
            continue;
        }
        let mut heap = m.heap_strings.borrow_mut();
        if let Some(writes) = &t.writes {
            if !heap.replay_stores(&t.before, &t.after, writes) { continue; }
        } else if *heap == t.before {
            *heap = t.after.clone();
        } else { continue; }
        // The omitted open self-edge enforces the original exclusion contract.
        crate::load_hints::inputs::inherit(i.journal.as_ref());
        f.snapshot_reads.include(None);
        f.summary = t.result.clone();
        t.reads.forward(m);
        m.profile_run.restart_build(f.rid, "restored recursive transition", t.visits);
        registry.reuse.transition_hits += 1;
        registry.reuse.transition_visits += t.visits;
        registry.reuse.instruction_visits_saved += t.visits;
        registry.reuse.restored_group_visits += t.visits;
        return true;
    }
    false
}

// A group replay skips the iterations that would have prepared the next
// pass. Save only the transfer and its reads, with no arena, world, or
// pass-local function ID. The containing group validates the source reads.
#[derive(Debug)]
pub(super) struct SavedStep {
    offset: usize,
    initial: Summary,
    options: restart::Options,
    strings: (bool, bool, bool, bool),
    journal: crate::load_hints::inputs::Inputs,
    effect: Rc<Effect>,
}

impl SavedStep {
    pub(super) fn relink(&mut self, links: &crate::load_hints::links::Links) -> Result<(), &'static str> {
        self.journal.translate(links)?;
        let effect = Rc::make_mut(&mut self.effect);
        effect.reads.relink(links)?;
        effect.before.relink(links)?;
        effect.after.relink(links)?;
        if let Some(writes) = &mut effect.writes {
            *writes = writes.iter().map(|s| s.relink(links)).collect::<Result<_, _>>()?;
        }
        Ok(())
    }
}

impl Cache {
    pub(super) fn steps(&self, functions: &[Function]) -> Vec<SavedStep> {
        self.current.iter().filter_map(|step| {
            let i = &step.input;
            let offset = i.function.id.checked_sub(functions[0].id)?;
            let body = functions.get(offset)?.body.as_ref()?;
            let journal = i.journal.as_ref()?;
            if step.publication.as_ptr() != Rc::as_ptr(body) || journal.opaque
                || !journal.projections.is_empty() { return None; }
            Some(SavedStep {
                offset, initial: i.function.summary.clone(), options: i.options.clone(), strings: i.strings,
                journal: journal.clone(), effect: step.effect.clone(),
            })
        }).collect()
    }

    // Only install on the next pass's candidate list. restore() still checks
    // the actual input summary, heap and admission facts at the point of use.
    pub(super) fn install_steps(&mut self, steps: &[SavedStep], m: &Machine, registry: &Registry,
        pass: &native_admission::Pass, first: usize)
    {
        for step in steps {
            if self.current.len() >= MAX_TRANSITIONS { break; }
            let mut function = registry.functions[first + step.offset].clone();
            let publication = Rc::downgrade(function.body.as_ref().expect("restored body"));
            function.body = None;
            function.proof = None;
            function.summary = step.initial.clone();
            let input = Input {
                function, options: step.options.clone(), strings: step.strings, journal: Some(step.journal.clone()),
                world: m.world.snapshot.clone(), source: m.world.records.clone(), admission: pass.clone(),
                speculation: restart::Speculation::capture(pass),
            };
            self.current.push(Transition { input, publication, effect: step.effect.clone() });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_published_steps_follow_a_group_and_replay_from_the_observed_input() {
        let mut m = Machine::new(crate::world::World::new(serde_json::json!({
            "classes": {}, "methods": {}, "objects": [], "ireps": []
        })).unwrap()).unwrap();
        let mut f = restart::test_function();
        let pass = native_admission::Pass::default();
        let step = Transition {
            publication: Default::default(),
            input: Input {
                function: f.clone(), options: restart::Options::for_body(&m), strings: strings(&m),
                journal: Some(Default::default()), world: m.world.snapshot.clone(), source: m.world.records.clone(),
                admission: pass.clone(), speculation: restart::Speculation::capture(&pass),
            },
            effect: Rc::new(Effect {
                reads: restart::Reads { representations: None, admission: BTreeSet::new(), discovered: BTreeMap::new(), array_domain: false },
                before: Default::default(), after: Default::default(), writes: None,
                result: Summary { types: 1, ..Default::default() }, visits: 12,
            }),
        };
        f.passes = 2;
        f.body = Some(Rc::new(Default::default()));
        let mut registry = Registry::default();
        registry.functions.push(f.clone());
        let mut cache = Cache::default();
        cache.publish(vec![step], &registry);
        let saved = cache.steps(&registry.functions);
        assert_eq!(saved.len(), 1);
        registry.functions[0].body = Some(Rc::new(Default::default()));
        assert!(cache.steps(&registry.functions).is_empty());

        f.id = 1;
        f.summary.types = 3;
        registry.functions.push(f);
        let mut next = Cache::default();
        next.install_steps(&saved, &m, &registry, &pass, 1);
        next.advance();
        let reuse = Rc::new(RefCell::new(super::super::RestartCache::default()));
        reuse.borrow_mut().transitions = next;
        m.restart_reuse = Some(reuse);
        let mut input = restart::test_function();
        input.summary.types = 2;
        m.recursive_methods.borrow_mut().functions.push(input);
        assert!(!restore(&m, 0));
        m.recursive_methods.borrow_mut().functions[0].summary.types = 0;
        assert!(restore(&m, 0));
        assert_eq!(m.recursive_methods.borrow().functions[0].summary.types, 1);
        assert!(!restore(&m, 0));
    }
}
