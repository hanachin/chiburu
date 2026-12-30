//! Share the work limit across the pass and count branch expansions per body.
use crate::{builtins::Failure, ids::NodeId, machine::Machine};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap};

// A separately scheduled loop is charged to the enclosing proof, but
// expanding its body does not duplicate bytecode in the caller. Keep the
// per-body check independent from the pass-wide limit, including callbacks.
#[derive(Clone, Copy)]
pub(crate) struct QueueLimits {
    pub direct: u64,
    pub total: u64,
}

impl QueueLimits {
    pub(crate) fn for_machine(m: &Machine) -> Self {
        if m.source_loop.is_some() {
            return Self { direct: crate::source_while::BODY_LIMIT, total: m.node_budget };
        }
        let total = if m.at_entry() {
            m.node_budget
        } else {
            let limit = m.recursive_methods.borrow().budget;
            let window = m.request_work.as_ref().map_or(limit, |work| work.borrow().window);
            limit.min(window).max(m.node_budget)
        };
        Self { direct: m.node_budget, total }
    }
}

#[derive(Default)]
pub(crate) struct Branches {
    counts: BTreeMap<u32, usize>,
    pub(crate) total: usize,
    discovery_sites: HashMap<(u64, usize), DiscoverySite>,
    pub(crate) deferred: u64,
}

#[derive(Default)]
struct DiscoverySite {
    encounters: u64,
    revision: u64,
    visits_in_revision: u8,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum DiscoveryEdge {
    Both,
    Only(bool),
    Defer,
}

#[derive(Clone, Debug, Serialize)]
pub struct Limits {
    nodes: u64,
    work_window: Option<u64>,
    branches: usize,
    branch_scope: &'static str,
}

pub(crate) fn limits(machine: &Machine) -> Limits {
    Limits {
        nodes: machine.node_budget,
        work_window: machine.request_work.as_ref().map(|work| work.borrow().window),
        branches: machine.branch_budget,
        branch_scope: "native_function",
    }
}

impl Branches {
    /// In a disposable pass, revisit a branch when admission learns facts.
    /// Two visits in the same revision allow both outcomes to be explored.
    pub(crate) fn discovery_edge(
        &mut self, site: (u64, usize), full_forks: u64, revision: u64,
    ) -> DiscoveryEdge {
        let state = self.discovery_sites.entry(site).or_default();
        if state.revision != revision {
            state.revision = revision;
            state.visits_in_revision = 0;
        }
        if state.visits_in_revision >= 2 {
            self.deferred += 1;
            return DiscoveryEdge::Defer;
        }
        state.visits_in_revision += 1;
        state.encounters += 1;
        if state.encounters <= full_forks {
            return DiscoveryEdge::Both;
        }
        self.deferred += 1;
        DiscoveryEdge::Only(state.encounters % 2 == 0)
    }

    pub(crate) fn enter(&mut self, body: NodeId) {
        self.counts.entry(body.0).or_default();
    }

    pub(crate) fn discard(&mut self, body: NodeId) {
        self.counts.split_off(&body.0);
    }

    pub(crate) fn expand(&mut self, body: NodeId, machine: &Machine, added: usize) -> Result<(), Failure> {
        if added > 0 {
            machine.expressions.borrow_mut().runtime_branch_seen = true;
        }
        self.total += added;
        let count = self.counts.entry(body.0).or_default();
        *count += added;
        if *count > machine.branch_budget {
            return Err(Failure::Budget(format!(
                "static branch budget ({} forks, limit {}, body {}); at {}",
                *count, machine.branch_budget, body.0, stack(machine)
            )));
        }
        Ok(())
    }

    pub(crate) fn report(self, entry: NodeId) -> BTreeMap<String, usize> {
        self.counts.into_iter().map(|(id, count)| {
            let label = if id == entry.0 { "entry".into() } else { format!("region:{id}") };
            (label, count)
        }).collect()
    }
}

pub(crate) fn stack(machine: &Machine) -> String {
    machine.stack.iter().map(|frame| format!("{}:{}", frame.record.id, frame.pc))
        .collect::<Vec<_>>().join(" > ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disposable_short_method_discovery_alternates_from_its_first_fork() {
        let mut branches = Branches::default();
        assert_eq!(branches.discovery_edge((8, 4), 0, 1), DiscoveryEdge::Only(false));
        assert_eq!(branches.discovery_edge((8, 4), 0, 1), DiscoveryEdge::Only(true));
        assert_eq!(branches.deferred, 2);
    }

    #[test]
    fn discovery_alternates_only_after_two_full_forks_per_site() {
        let mut branches = Branches::default();
        let site = (8, 4);
        assert_eq!(branches.discovery_edge(site, 2, 1), DiscoveryEdge::Both);
        assert_eq!(branches.discovery_edge(site, 2, 1), DiscoveryEdge::Both);
        assert_eq!(branches.discovery_edge(site, 2, 2), DiscoveryEdge::Only(false));
        assert_eq!(branches.discovery_edge(site, 2, 2), DiscoveryEdge::Only(true));
        assert_eq!(branches.discovery_edge((9, 4), 2, 2), DiscoveryEdge::Both);
        assert_eq!(branches.discovery_edge((8, 5), 2, 2), DiscoveryEdge::Both);
        assert_eq!(branches.deferred, 2);
        assert_eq!(Branches::default().discovery_edge(site, 2, 2), DiscoveryEdge::Both);
    }

    #[test]
    fn discovery_defers_only_repeated_sites_in_the_same_revision() {
        let mut branches = Branches::default();
        assert_eq!(branches.discovery_edge((8, 4), 0, 1), DiscoveryEdge::Only(false));
        assert_eq!(branches.discovery_edge((8, 4), 0, 1), DiscoveryEdge::Only(true));
        assert_eq!(branches.discovery_edge((8, 4), 0, 1), DiscoveryEdge::Defer);
        assert_eq!(branches.discovery_edge((8, 5), 0, 1), DiscoveryEdge::Only(false));
        assert_eq!(branches.discovery_edge((8, 4), 0, 2), DiscoveryEdge::Only(false));
        assert_eq!(branches.discovery_edge((8, 4), 0, 2), DiscoveryEdge::Only(true));
        assert_eq!(branches.deferred, 6);
    }
}
