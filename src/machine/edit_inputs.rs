//! Domain of each editable function, including specializations whose
//! Boolean result is discarded before emission. The editor must check
//! arithmetic for those calls too: an overflow would be observable.
use std::{cell::RefCell, collections::BTreeMap};

use crate::{
    expr::Expressions,
    integer_limits::{MAXIMUM, MINIMUM},
    value::Value,
};

type Interval = (i64, i64);
type Inputs = BTreeMap<u32, [Interval; 2]>;

// Like the analysis worklist, the collection belongs to the compiler
// thread. A CLI invocation analyzes a single input, including load retries.
thread_local! {
    static INPUTS: RefCell<Inputs> = const { RefCell::new(BTreeMap::new()) };
}

pub(super) fn observe(key: u32, arena: &Expressions, values: &[Value; 2]) {
    let bounds = values.each_ref().map(|v| {
        let (low, high) = arena.integer_interval(v, 64).unwrap_or((MINIMUM, MAXIMUM));
        if low < MINIMUM || high > MAXIMUM || low > high {
            (MINIMUM as i64, MAXIMUM as i64)
        } else {
            (low as i64, high as i64)
        }
    });
    INPUTS.with_borrow_mut(|all| {
        let previous = all.entry(key).or_insert(bounds);
        for ((low, high), (a, b)) in previous.iter_mut().zip(bounds) {
            *low = (*low).min(a);
            *high = (*high).max(b);
        }
    });
}

pub fn snapshot() -> Inputs {
    INPUTS.with_borrow(Clone::clone)
}
