//! Continue discovery at the operation that needs a wider representation.
//! Active Rust and Ruby frames, pending branches and exception continuations
//! remain live. Only source boundary and field requirements enter the proof pass.
use crate::{machine::Machine, native_admission::Pass, regexp_constant_host};
use std::{cell::{Cell, RefCell}, rc::Rc};

#[derive(Clone, Debug, Default)]
pub(crate) struct Discovery(Rc<RefCell<Option<Checkpoint>>>);

#[derive(Debug)]
struct Checkpoint {
    admission: Pass,
    // Regexp definitions discovered by this suffix must not enter the release JS.
    regexp: Rc<RefCell<regexp_constant_host::Cache>>,
    original_regexp: regexp_constant_host::Cache,
    // These counters have outside owners, so cloning Pass does not isolate them.
    counters: Vec<(Rc<Cell<usize>>, usize)>,
}

impl Discovery {
    pub(crate) fn active(&self) -> bool {
        self.0.borrow().is_some()
    }

    fn start(&self, pass: &Pass, regexp: &Rc<RefCell<regexp_constant_host::Cache>>) {
        let counters = [
            pass.hash_merge_budget.as_ref().map(|(_, cell)| cell),
            pass.mixed_reference_attempts.as_ref(),
            pass.extended_continuation_joins.as_ref(),
        ].into_iter().flatten().map(|cell| (cell.clone(), cell.get())).collect();
        *self.0.borrow_mut() = Some(Checkpoint {
            admission: pass.clone(), counters, regexp: regexp.clone(), original_regexp: regexp.borrow().clone(),
        });
    }

    pub(crate) fn rollback(&self, admission: &RefCell<Pass>, keep_field_hints: bool) -> bool {
        let Some(mut saved) = self.0.borrow_mut().take() else { return false };
        if keep_field_hints {
            saved.admission.include_projection_hints(&admission.borrow());
        }
        for (cell, original) in saved.counters { cell.set(original); }
        *saved.regexp.borrow_mut() = saved.original_regexp;
        *admission.borrow_mut() = saved.admission;
        true
    }
}

pub(crate) fn continue_at_array_demand(m: &Machine) -> bool {
    let Some(resume) = &m.method_resume else { return false };
    let Some(frame) = m.stack.last() else { return false };
    resume.start(&m.native_admission.borrow(), &m.world.literal_regexp);
    m.profile_run.restart_build(frame.record.id, "resumed at nested Array demand", 0);
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nested_array_demand_continues_an_unrelated_ruby_frame() {
        use crate::{builtins::Failure, machine::{Call, Step}, runtime_hashes, value::Value, world::World};
        for enabled in [false, true] {
            let world = World::new(serde_json::json!({
                "classes": {}, "objects": [], "methods": {"Example#collect": 1},
                "ireps": [{"id": 1, "nregs": 3, "ilen": 3, "instructions": [
                    {"pc": 0, "op": "LOADI_3", "args": [1]},
                    {"pc": 1, "op": "MOVE", "args": [2, 1]},
                    {"pc": 2, "op": "RETURN", "args": [2]}
                ]}]
            })).unwrap();
            let mut machine = Machine::new(world).unwrap();
            machine.method_resume = enabled.then(Discovery::default);
            machine.enter(Call { rid: 1, receiver: Value::Nil, args: vec![], closure: Value::Nil,
                block: Value::Nil, keywords: vec![], entry: Some("Example#collect".into()), destination: 0,
            }).unwrap();
            assert!(matches!(machine.step(), Ok(Step::Continue)));
            let activation = machine.stack[0].identity.clone();
            let (child, state) = machine.state.allocate("Array", "Array", Default::default(), vec![]);
            let (outer, state) = state.allocate("Array", "Array", Default::default(), vec![child]);
            machine.state = state;
            machine.iterator_local_start = Some(0);
            let result = runtime_hashes::native_value(&mut machine, &outer);
            if enabled {
                assert_eq!(result.unwrap().1.len(), 2);
                assert!(machine.nested_array_domain());
                assert!(Rc::ptr_eq(&machine.stack[0].identity, &activation));
                assert_eq!(machine.stack[0].pc, 1);
                assert!(matches!(machine.step(), Ok(Step::Continue)));
                assert_eq!(machine.stack[0].registers[2], Value::int(3));
                assert_eq!(machine.stack[0].visits.count(0), 1);
            } else {
                assert!(matches!(result, Err(Failure::SharedArrayDomain)));
            }
        }
    }

    #[test]
    fn field_hints_keep_paths_and_only_widen_compatible_domains() {
        use crate::{expr::Encoding, native_arguments::Shape, projection_reads::Demand, request_environment::Domain};
        let key = vec!["@nested".to_string()];
        let old = Domain::cursor();
        let new = Domain::from(Encoding::Utf8);
        for same_tags in [true, false] {
            let mut verified = Pass::default();
            verified.field_domains.entry(17).or_default().insert(key.clone(), Some(old));
            let mut speculative = verified.clone();
            speculative.learn(&Demand { record: 17, function: 0, argument: None, path: key.clone(),
                writable: true, domain: None, dictionary: false, collector: None, token: Rc::new(()), following: Vec::new(), reader: None, siblings: Default::default() }).unwrap();
            speculative.field_domains.get_mut(&17).unwrap().insert(key.clone(), Some(new));
            speculative.select_binding(17, &crate::projection_reads::Capture::summary());
            if !same_tags { speculative.binding_error_shapes.push(Shape::Alternatives(Vec::new())); }
            verified.include_projection_hints(&speculative);
            assert_eq!(verified.fields.paths(17).next(), Some(&key));
            assert_eq!(verified.fields.writable(17).next(), Some(&key));
            assert_eq!(verified.field_domains[&17][&key], Some(if same_tags { old.union(new) } else { old }));
            assert!(!verified.selected(17));
            assert!(verified.binding_error_shapes.is_empty());
        }
    }

    #[test]
    fn provisional_admission_and_shared_counters_do_not_escape() {
        let count = Rc::new(Cell::new(3));
        let pass = RefCell::new(Pass::default());
        pass.borrow_mut().mixed_reference_attempts = Some(count.clone());
        let pending = Discovery::default();
        pending.start(&pass.borrow(), &Default::default());
        let sibling = pending.clone();
        pass.borrow_mut().shared_saved_arrays.insert(123);
        count.set(9);
        assert!(sibling.active());
        assert!(pending.rollback(&pass, false));
        assert!(!sibling.active());
        assert!(pass.borrow().shared_saved_arrays.is_empty());
        assert_eq!(count.get(), 3);
        assert!(!pending.rollback(&pass, false));
    }
}
