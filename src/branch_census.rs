//! Opt-in measurements at a source fork. A row covers the first uninterrupted
//! queue slice of one edge. A later fork or an existing join starts a new slice.
//! Equality of the observations is a filter for reuse, never a proof for codegen.
use crate::{ids::NodeId, machine::Machine, value::Value};
use crate::observed_shapes::{digest, value_type, Fields, Fingerprints};
use serde_json::{json, Value as Json};
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet, HashMap},
};

#[derive(Default)]
struct Reads {
    sequence: Vec<u64>,
    shapes: Fields,
    alias_pattern: Vec<u64>,
    fields: BTreeMap<String, Vec<u64>>,
    identities: HashMap<Value, usize>,
}

impl Reads {
    fn name(&mut self, value: &Value) -> u64 {
        match value {
            Value::Local(_) | Value::Dynamic { .. } => {
                let next = self.identities.len();
                let index = *self.identities.entry(value.clone()).or_insert(next);
                digest((value.class(), index))
            }
            _ => digest(value),
        }
    }
}

thread_local! { static READS: RefCell<Option<Reads>> = const { RefCell::new(None) }; }

pub(crate) struct Observation {
    key: SideKey,
    arm: Arm,
    previous: Option<Reads>,
}

impl Drop for Observation {
    fn drop(&mut self) {
        READS.with_borrow_mut(|active| *active = self.previous.take());
    }
}

pub(crate) fn observe(m: &Machine, receiver: &Value, field: &str, binding: &Value) {
    READS.with_borrow_mut(|active| {
        let Some(reads) = active else { return };
        reads.shapes.read(m, receiver, field, binding);
        let resolved = m.resolve(binding);
        let handle = reads.name(receiver);
        let alias = reads.name(&resolved);
        reads.alias_pattern.push(digest((field, handle, alias)));
        // A fixed local ID may hold different data on two branches. Include
        // its immediate Ruby fields, contents and any promoted runtime handle.
        let contents = resolved.local().ok().and_then(|id| {
            let object = m.state.heap.get(&id)?;
            Some(digest((
                &object.class, &object.kind, object.ivars.iter().collect::<Vec<_>>(),
                &object.data, &object.pairs, &object.default,
                m.state.runtime_arrays.get(&id), m.state.runtime_hashes.get(&id),
            )))
        });
        let data = digest((&resolved, contents));
        reads.sequence.push(digest((receiver, field, data)));
        reads.fields.entry(field.to_owned()).or_default().push(data);
    });
}

type Site = (u64, usize);
type SideKey = (Site, &'static str, usize);

#[derive(Default)]
struct Arm {
    live: u64,
    live_types: u64,
    exceptions: u64,
    assumptions: u64,
    reads: Reads,
    pcs: Vec<(u64, usize)>,
}

struct Finished {
    visits: u64,
    trace: u64,
    live: u64,
    live_types: u64,
    exceptions: u64,
    assumptions: u64,
    read_sequence: u64,
    aliases: u64,
    shapes: Fingerprints,
    fields: BTreeMap<String, u64>,
}

#[derive(Default)]
struct Side {
    arrivals: usize,
    completed: Vec<Finished>,
    traces: BTreeMap<u64, Vec<Site>>,
}

pub(crate) struct Census {
    sites: BTreeSet<Site>,
    pending: HashMap<NodeId, (SideKey, Arm)>,
    sides: BTreeMap<SideKey, Side>,
    cuts: BTreeMap<Site, (usize, u64)>,
    record_traces: bool,
}

impl Census {
    pub(crate) fn configured() -> Option<Self> {
        let setting = std::env::var("CHIBURU_BRANCH_CENSUS").ok()?;
        let sites = setting
            .split(',')
            .map(|site| {
                let (rid, pc) = site.trim().split_once(':')?;
                Some((rid.parse().ok()?, pc.parse().ok()?))
            })
            .collect::<Option<_>>()?;
        Some(Self {
            sites,
            pending: HashMap::new(),
            sides: BTreeMap::new(),
            cuts: BTreeMap::new(),
            record_traces: std::env::var_os("CHIBURU_BRANCH_CENSUS_TRACES").as_deref() == Some("1".as_ref()),
        })
    }

    pub(crate) fn matches(&self, site: Site) -> bool {
        self.sites.contains(&site)
    }

    pub(crate) fn cut(&mut self, site: Site, visits: u64) {
        let (count, total) = self.cuts.entry(site).or_default();
        *count += 1;
        *total += visits;
    }

    pub(crate) fn edge(&mut self, phase: &'static str, site: Site, slot: NodeId, m: &Machine) {
        if !self.matches(site) { return; }
        let mut registers = Vec::new();
        let mut types = Vec::new();
        let mut exceptions = Vec::new();
        let mut reads = Reads::default();
        for frame in &m.stack {
            let live = m.register_liveness(frame);
            let mask = live.as_ref().and_then(|set| set.at_join.get(frame.pc));
            for (i, value) in frame.registers.iter().enumerate() {
                if mask.is_none_or(|bits| bits.bit(i as u64)) {
                    let value = m.resolve(value);
                    let alias = match &value {
                        Value::Local(_) | Value::Dynamic { .. } => Some(reads.name(&value)),
                        _ => None,
                    };
                    types.push((frame.record.id, frame.pc, i, value_type(m, &value), alias));
                    registers.push((frame.record.id, frame.pc, i, value));
                }
            }
            exceptions.push(digest((frame.record.id, frame.exception_contexts.iter()
                .map(|c| (&c.interval, &c.error)).collect::<Vec<_>>(), &frame.inherited_exception,
                frame.handled.iter().collect::<Vec<_>>(), frame.flow.protection.get(frame.pc))));
        }
        let mut assumptions = m.state.assumptions.iter().map(digest).collect::<Vec<_>>();
        assumptions.sort_unstable();
        let arm = Arm {
            live: digest(registers),
            live_types: digest(types),
            exceptions: digest(exceptions),
            assumptions: digest(assumptions),
            reads,
            ..Default::default()
        };
        let key = (site, phase, m.stack.last().unwrap().pc);
        self.sides.entry(key).or_default().arrivals += 1;
        self.pending.insert(slot, (key, arm));
    }

    pub(crate) fn begin(&mut self, slot: NodeId) -> Option<Observation> {
        let (key, mut arm) = self.pending.remove(&slot)?;
        let previous = READS.with_borrow_mut(|active| active.replace(std::mem::take(&mut arm.reads)));
        Some(Observation { key, arm, previous })
    }

    pub(crate) fn end(&mut self, observation: Observation, visits: u64) {
        let arm = &observation.arm;
        let reads = READS.with_borrow_mut(|r| r.take()).unwrap_or_default();
        // Keep fingerprints after the slice ends so measuring several sites
        // does not retain their register values, object contents or PC traces.
        let summary = Finished {
            visits,
            trace: digest(&arm.pcs),
            live: arm.live,
            live_types: arm.live_types,
            exceptions: arm.exceptions,
            assumptions: arm.assumptions,
            read_sequence: digest(&reads.sequence),
            aliases: digest(&reads.alias_pattern),
            shapes: reads.shapes.keys(),
            fields: reads.fields.into_iter().map(|(name, values)| (name, digest(values))).collect(),
        };
        let side = self.sides.get_mut(&observation.key).unwrap();
        if self.record_traces {
            side.traces.entry(summary.trace).or_insert_with(|| arm.pcs.iter().take(128).copied().collect());
        }
        side.completed.push(summary);
    }

    pub(crate) fn reports(&self, names: Option<&BTreeMap<u64, String>>) -> Vec<Json> {
        self.sites.iter().map(|&site| {
            let (cuts, visits) = self.cuts.get(&site).copied().unwrap_or_default();
            let edges: Vec<_> = self.sides.range((site, "", 0)..)
                .take_while(|((found, _, _), _)| *found == site)
                .map(|((_, phase, pc), side)| side.report(phase, *pc)).collect();
            json!({
                "site": site, "method": names.and_then(|map| map.get(&site.0)),
                "cuts_finished": cuts, "pre_join_visits": visits, "edges": edges,
            })
        }).collect()
    }
}

impl Observation {
    pub(crate) fn step(&mut self, m: &Machine) {
        if let Some(frame) = m.stack.last() {
            self.arm.pcs.push((frame.record.id, frame.pc));
        }
    }
}

impl Side {
    fn report(&self, phase: &str, pc: usize) -> Json {
        let active = &self.completed;
        let groups = |key: &dyn Fn(&Finished) -> u64| {
            let mut totals = HashMap::<u64, (u64, u64)>::new();
            for a in active {
                let (sum, max) = totals.entry(key(a)).or_default();
                *sum += a.visits;
                *max = (*max).max(a.visits);
            }
            json!({
                "distinct": totals.len(),
                "repeat_visits_after_largest": totals.values().map(|(sum, max)| sum - max).sum::<u64>(),
            })
        };
        let field_names: BTreeSet<_> = active.iter().flat_map(|a| a.fields.keys()).collect();
        let fields: BTreeMap<_, _> = field_names.into_iter()
            .map(|name| (name, groups(&|a| digest(a.fields.get(name))))).collect();
        let observed = |a: &Finished| digest((a.live, a.exceptions, a.read_sequence, a.aliases, a.trace));
        let mut report = json!({
            "phase": phase,
            "successor": pc,
            "arrivals": self.arrivals,
            "resumed": active.len(),
            "visits": active.iter().map(|a| a.visits).sum::<u64>(),
            "sites": groups(&|a| a.trace),
            "live_registers": groups(&|a| a.live),
            "live_register_types": groups(&|a| a.live_types),
            "exceptions": groups(&|a| a.exceptions),
            "field_reads": groups(&|a| a.read_sequence),
            "aliases": groups(&|a| a.aliases),
            "object_layouts": groups(&|a| a.shapes.layouts),
            "field_presence": groups(&|a| a.shapes.presence),
            "field_types": groups(&|a| a.shapes.types),
            "field_types_and_aliases": groups(&|a| a.shapes.types_and_aliases),
            "shapes_with_trace": groups(&|a| digest((a.live, a.exceptions, a.shapes.types_and_aliases, a.trace))),
            "typed_inputs_with_trace": groups(&|a| digest((
                a.live_types, a.exceptions, a.shapes.types_and_aliases, a.aliases, a.trace,
            ))),
            "fields": fields,
            "same_observations": groups(&observed),
            "with_path_predicates": groups(&|a| digest((observed(a), a.assumptions))),
        });
        if !self.traces.is_empty() {
            let mut counts = BTreeMap::<_, (u64, u64)>::new();
            for row in active {
                let (visits, slices) = counts.entry(row.trace).or_default();
                *visits += row.visits;
                *slices += 1;
            }
            let mut ordered = counts.into_iter().collect::<Vec<_>>();
            ordered.sort_by_key(|&(trace, (visits, _))| (std::cmp::Reverse(visits), trace));
            report["hot_traces"] = json!(ordered.into_iter().take(8).map(|(trace, (visits, slices))| {
                json!({"visits": visits, "slices": slices, "positions": self.traces[&trace]})
            }).collect::<Vec<_>>());
        }
        report
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_repeated_visits_only_within_the_same_site_phase_and_successor() {
        fn side(arrivals: usize, samples: &[(u64, u64)]) -> Side {
            Side {
                arrivals,
                traces: BTreeMap::new(),
                completed: samples.iter().map(|&(assumptions, visits)| Finished {
                    visits, assumptions, trace: 0, live: 0, live_types: 0, exceptions: 0,
                    read_sequence: 0, aliases: 0, shapes: Fields::default().keys(),
                    fields: BTreeMap::new(),
                }).collect(),
            }
        }

        let census = Census {
            sites: [(1, 3), (1, 7)].into_iter().collect(),
            pending: HashMap::new(),
            cuts: BTreeMap::from([((1, 3), (1, 15))]),
            record_traces: false,
            sides: BTreeMap::from([
                (((1, 3), "branch", 4), side(4, &[(1, 5), (1, 7), (2, 3)])),
                (((1, 3), "branch", 9), side(1, &[(1, 4)])),
                (((1, 3), "after_join", 9), side(1, &[(1, 8)])),
                (((1, 7), "branch", 4), side(1, &[(1, 6)])),
            ]),
        };
        let report = census.reports(None);
        assert_eq!(report.len(), 2);
        assert_eq!(report[0]["pre_join_visits"], 15);
        assert_eq!(report[1]["pre_join_visits"], 0);
        let rows = report[0]["edges"].as_array().unwrap();
        assert_eq!(rows.len(), 3);
        let row = rows.iter().find(|r| r["successor"] == 4).unwrap();
        assert_eq!(row["arrivals"], 4);
        assert_eq!(row["resumed"], 3);
        assert_eq!(row["visits"], 15);
        assert_eq!(row["same_observations"]["repeat_visits_after_largest"], 8);
        assert_eq!(row["with_path_predicates"]["distinct"], 2);
        assert_eq!(row["with_path_predicates"]["repeat_visits_after_largest"], 5);
        for other in rows.iter().filter(|r| r["successor"] == 9) {
            assert_eq!(other["same_observations"]["repeat_visits_after_largest"], 0);
        }
        assert_eq!(report[1]["edges"][0]["same_observations"]["repeat_visits_after_largest"], 0);
    }
}
