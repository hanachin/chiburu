//! Online work/span accounting for a possible fork-join implementation.
//! Each ready edge inherits the finish time of its producer. Releasing a
//! group, handler or deferred decision waits for all work completed so far.
//! Already issued siblings keep their own clock. This models control edges,
//! not speculative conflicts in the shared compiler state.
use crate::ids::NodeId;
use std::collections::HashMap;

#[derive(Clone, Copy, Default)]
struct Time {
    unlimited: u64,
    two: u64,
    four: u64,
}

impl Time {
    fn include(&mut self, time: Time) {
        self.unlimited = self.unlimited.max(time.unlimited);
        self.two = self.two.max(time.two);
        self.four = self.four.max(time.four);
    }
}

#[derive(Default)]
pub(crate) struct Span {
    ready: HashMap<NodeId, Time>,
    current: Time,
    completed: Time,
    two: [u64; 2],
    four: [u64; 4],
    charged: u64,
    segments: u64,
    barriers: u64,
    splits: u64,
    short: u64,
}

fn place(lanes: &mut [u64], after: u64, cost: u64) -> u64 {
    let first = lanes.iter_mut().min().unwrap();
    *first = (*first).max(after) + cost;
    *first
}

impl Span {
    pub(super) fn charge(&mut self, visits: u64) {
        let cost = visits - self.charged;
        if cost == 0 { return; }
        self.charged = visits;
        self.current.unlimited += cost;
        self.current.two = place(&mut self.two, self.current.two, cost);
        self.current.four = place(&mut self.four, self.current.four, cost);
        self.completed.include(self.current);
        self.segments += 1;
        if cost < 64 { self.short += 1; }
    }

    pub(super) fn publish(&mut self, slots: impl ExactSizeIterator<Item = NodeId>) {
        self.splits += u64::from(slots.len() > 1);
        for slot in slots {
            let previous = self.ready.insert(slot, self.current);
            debug_assert!(previous.is_none());
        }
    }

    pub(super) fn dispatch(&mut self, slot: NodeId) {
        self.current = self.ready.remove(&slot).expect("ready edge has a producer");
    }

    pub(super) fn barrier(&mut self) {
        self.current = self.completed;
        self.barriers += 1;
    }

    pub(crate) fn report(&mut self, work: u64, outer: u64) -> serde_json::Value {
        // Include the final segment even on refusal or capture interruption.
        self.charge(outer);
        // Only the entry queue has been decomposed into tasks. Reserve all
        // separate native solves as serial work once, outside the fork tree.
        let serial = work - outer;
        serde_json::json!({
            "work": work, "span": self.completed.unlimited + serial, "serial_native": serial,
            "two_lanes": self.completed.two + serial, "four_lanes": self.completed.four + serial,
            "segments": self.segments, "under_64": self.short,
            "fork_batches": self.splits, "barriers": self.barriers,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sibling_costs_overlap_and_the_successor_waits_for_the_last_arrival() {
        for (first, second) in [(3, 7), (7, 3)] {
            let mut span = Span::default();
            span.charge(2);
            span.publish([NodeId(1), NodeId(2)].into_iter());
            span.dispatch(NodeId(1));
            span.charge(2 + first);
            span.dispatch(NodeId(2));
            span.charge(2 + first + second);
            span.barrier();
            let report = span.report(22, 17);
            assert_eq!(report["span"], 19); // 2 + max(3,7) + 5 + 5 serial
            assert_eq!(report["two_lanes"], 19);
            assert_eq!(report["work"], 22);
        }
    }

    #[test]
    fn lane_count_limits_a_wide_batch() {
        let mut span = Span::default();
        span.publish((0..5).map(NodeId));
        for i in 0..5 {
            span.dispatch(NodeId(i));
            span.charge(u64::from(i + 1));
        }
        let report = span.report(5, 5);
        assert_eq!(report["span"], 1);
        assert_eq!(report["two_lanes"], 3);
        assert_eq!(report["four_lanes"], 2);
    }
}
