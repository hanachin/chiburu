//! Only transport monotone discovery results across the Ruby pipe.
//! Object IDs and method IDs are checked and translated by the live linker.
//! Closed bodies stay in Rust. Their source dependencies live in inputs.
pub mod inputs;
pub(crate) mod links;
use crate::{native_admission::Pass, native_arguments::Shape, projection_reads::Contracts, request_environment::Domain};
use serde::{Deserialize, Serialize};
use std::{cell::RefCell, collections::{BTreeMap, BTreeSet}, rc::{Rc, Weak}};

#[derive(Default, Serialize, Deserialize)]
struct Discovery {
    calls: BTreeSet<(u64, u64)>,
    fields: Contracts,
    #[serde(default)]
    environment: BTreeMap<u64, BTreeMap<Rc<str>, (bool, Vec<Shape>)>>,
    nested_arrays: bool,
    arrays: BTreeSet<u64>,
    boundaries: BTreeSet<u64>,
}

thread_local! {
    static RESUMED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static PENDING: RefCell<Option<serde_json::Value>> = const { RefCell::new(None) };
    static ACTIVE: RefCell<Weak<RefCell<Pass>>> = RefCell::default();
    static COMPLETED: RefCell<Discovery> = RefCell::default();
}

pub(crate) fn call(machine: &crate::machine::Machine, callee: u64) {
    if crate::world::LOAD_REQUEST.get().is_none() { return; }
    inputs::body(callee);
    if let Some(frame) = machine.stack.last() {
        COMPLETED.with_borrow_mut(|d| { d.calls.insert((frame.record.id, callee)); });
    }
}

pub(crate) fn observe(pass: &Rc<RefCell<Pass>>) {
    ACTIVE.with_borrow_mut(|active| *active = Rc::downgrade(pass));
}

impl Discovery {
    fn observe(&mut self, pass: &Pass) {
        self.fields.clone_from(&pass.fields);
        self.environment = pass.environment.iter().map(|(&id, keys)| {
            (id, keys.iter().map(|(key, &(write, domain))| {
                let errors = domain.map(|d| d.error_candidates(&pass.binding_error_shapes)).unwrap_or_default();
                (key.clone(), (write, errors))
            }).collect())
        }).collect();
    }
}

// Most programs have no reachable loader. Avoid enabling any body
// journals until a Ruby registration exists. The final extension can
// still consume previous proofs after resolving the last registration.
pub(crate) fn tracking(world: &crate::world::World) -> bool {
    RESUMED.get() || world.snapshot["constant_autoloads"].as_array().into_iter().flatten()
        .any(|row| row["resolution"] == "ruby" && row["feature_state"] != "loaded")
}

pub fn pending() -> bool {
    PENDING.with_borrow(Option::is_some)
}

pub fn suspend(load: &serde_json::Value) {
    PENDING.with_borrow_mut(|slot| {
        slot.get_or_insert_with(|| request(load));
    });
}

pub fn take_request() -> Option<serde_json::Value> {
    let pending = PENDING.take();
    if pending.is_some() {
        RESUMED.set(true);
        crate::recursive_methods::restart::extend();
        crate::machine::capture::extend();
        crate::pure_summaries::capture::extend();
    }
    pending
}

fn request(load: &serde_json::Value) -> serde_json::Value {
    COMPLETED.with_borrow_mut(|hints| {
        // A load can interrupt the very first pass. Only take requirements,
        // never a partial body, provisional types or arena-local error tags.
        if let Some(active) = ACTIVE.with_borrow(Weak::upgrade) {
            if let Ok(pass) = active.try_borrow() {
                hints.observe(&pass);
            }
        }
        serde_json::json!({"load": load, "discovery": hints})
    })
}

pub(crate) fn remember(pass: &Pass, boundaries: &BTreeSet<u64>, nested_arrays: bool) {
    if crate::world::LOAD_REQUEST.get().is_none() { return; }
    COMPLETED.with_borrow_mut(|out| {
        out.nested_arrays = nested_arrays;
        out.observe(pass);
        out.arrays.clone_from(&pass.shared_saved_arrays);
        out.boundaries.clone_from(boundaries);
    });
}

pub(crate) fn reset() {
    ACTIVE.with_borrow_mut(|active| *active = Weak::new());
    COMPLETED.with_borrow_mut(|out| *out = Discovery::default());
}

// A changed callee can remove a whole set of environment keys. Assign
// fresh tags to the remaining shapes, and let ordinary stores widen them.
fn error_domain(shapes: &mut Vec<Shape>, candidates: Vec<Shape>) -> Option<Domain> {
    let mut mask = 0;
    for shape in candidates {
        if shape.depends_on_caller() { continue; }
        let index = shapes.iter().position(|prior| *prior == shape).unwrap_or(shapes.len());
        if index >= 63 { continue; }
        if index == shapes.len() { shapes.push(shape); }
        mask |= 1 << index;
    }
    Domain::for_errors(mask)
}

pub(crate) fn restore(pass: &mut Pass, boundaries: &mut BTreeSet<u64>, nested_arrays: &mut bool) -> bool {
    if crate::world::LOAD_REQUEST.get().is_none() { return false; }
    reset();
    let Some(path) = std::env::var_os("CHIBURU_LOAD_HINTS") else { return false };
    let Ok(bytes) = std::fs::read(path) else { return false };
    let Ok(seed) = serde_json::from_slice::<Discovery>(&bytes) else { return false };
    // prepare_fields reads fresh receivers, and every store and call still
    // checks its input against the new image. Keep no exception tag indices.
    if seed.fields == Contracts::default() && seed.arrays.is_empty() && seed.boundaries.is_empty() && seed.environment.is_empty() {
        return false;
    }
    COMPLETED.with_borrow_mut(|d| d.calls = seed.calls);
    pass.fields = seed.fields;
    pass.environment = seed.environment.into_iter().map(|(id, keys)| {
        (id, keys.into_iter().map(|(key, (write, candidates))| {
            let domain = error_domain(&mut pass.binding_error_shapes, candidates);
            (key, (write, domain))
        }).collect())
    }).collect();
    if !pass.shared_saved_arrays_disabled {
        pass.shared_saved_arrays = seed.arrays;
    }
    *boundaries = seed.boundaries;
    *nested_arrays |= seed.nested_arrays;
    remember(pass, boundaries, *nested_arrays);
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shape(name: &str) -> Shape {
        Shape::Concrete {
            class: name.into(), encoding: None, frozen: false,
            message: true, trace: false, cause: None,
        }
    }

    #[test]
    fn interrupted_first_pass_exports_key_access_without_transferring_values() {
        reset();
        let active = Rc::new(RefCell::new(Pass::default()));
        observe(&active);
        let mut pass = active.borrow_mut();
        pass.binding_error_shapes = vec![shape("Unused"), shape("RuntimeError")];
        pass.environment.insert(3, BTreeMap::from([
            ("read".into(), (false, None)),
            ("count".into(), (true, Some(Domain::cursor()))),
            ("error".into(), (true, Domain::for_errors(2))),
        ]));
        drop(pass);
        let payload = request(&serde_json::json!({"name":"Next"}));
        reset();
        let decoded: Discovery = serde_json::from_value(payload["discovery"].clone()).unwrap();
        let keys = &decoded.environment[&3];
        assert_eq!(keys["read"], (false, vec![]));
        assert_eq!(keys["count"], (true, vec![]));
        assert_eq!(keys["error"], (true, vec![shape("RuntimeError")]));
        let mut shapes = vec![];
        let domain = error_domain(&mut shapes, keys["error"].1.clone()).unwrap();
        assert_eq!(domain, Domain::for_errors(1).unwrap());
        assert_eq!(shapes, vec![shape("RuntimeError")]);
        assert_eq!(error_domain(&mut shapes, vec![Shape::CallerCause]), None);
    }
}


pub fn finish(reporter: Option<crate::analysis_log::Reporter>) {
    RESUMED.set(false);
    crate::machine::capture::finish();
    crate::recursive_methods::restart::report(reporter);
    crate::pure_summaries::capture::finish(reporter);
}
