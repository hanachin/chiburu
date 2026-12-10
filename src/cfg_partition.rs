//! Refine ordered successor equivalence with predecessor splitters.
use indexmap::IndexSet;
use serde::Serialize;
use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    hash::Hash,
};

#[derive(Debug, Default, Serialize)]
pub struct Stats {
    pub initial_states: usize,
    pub predecessor_edges: usize,
    pub splitter_edge_visits: usize,
    pub state_moves: usize,
    pub splits: usize,
    pub work_items: usize,
}

pub(crate) struct Partition {
    pub(crate) colors: Vec<usize>,
    pub(crate) representatives: Vec<usize>,
    pub(crate) stats: Stats,
}

pub(crate) fn refine<T: Eq + Hash>(
    templates: &[T],
    successors: &[Vec<usize>],
) -> Result<Partition, String> {
    let len = templates.len();
    if successors.len() != len {
        return Err("CFG template and successor counts differ".into());
    }
    let mut groups = HashMap::new();
    let mut blocks: Vec<IndexSet<usize>> = Vec::new();
    let mut colors = Vec::with_capacity(len);
    let mut predecessors = vec![Vec::new(); len];
    let mut stats = Stats { initial_states: len, ..Stats::default() };
    for (source, (template, edges)) in templates.iter().zip(successors).enumerate() {
        let color = *groups.entry((template, edges.len())).or_insert_with(|| {
            blocks.push(IndexSet::new());
            blocks.len() - 1
        });
        colors.push(color);
        blocks[color].insert(source);
        for (position, &target) in edges.iter().enumerate() {
            predecessors
                .get_mut(target)
                .ok_or("invalid CFG target")?
                .push((source, position));
        }
        stats.predecessor_edges += edges.len();
    }
    let mut queue: VecDeque<_> = (0..blocks.len()).collect();
    while let Some(splitter) = queue.pop_front() {
        stats.work_items += 1;
        // Snapshot each incoming edge position before splitting any group.
        let mut positions: BTreeMap<usize, Vec<usize>> = BTreeMap::new();
        for &target in &blocks[splitter] {
            for &(source, position) in &predecessors[target] {
                positions.entry(position).or_default().push(source);
                stats.splitter_edge_visits += 1;
            }
        }
        for sources in positions.into_values() {
            let mut affected: BTreeMap<usize, IndexSet<usize>> = BTreeMap::new();
            for source in sources {
                affected.entry(colors[source]).or_default().insert(source);
            }
            for (color, selected) in affected {
                let group = &mut blocks[color];
                if selected.len() == group.len() {
                    continue;
                }
                let smaller = if selected.len() <= group.len() / 2 {
                    for member in &selected {
                        group.swap_remove(member);
                    }
                    selected
                } else {
                    let mut complement = std::mem::replace(group, selected);
                    complement.retain(|member| !group.contains(member));
                    complement
                };
                let other = blocks.len();
                for &source in &smaller {
                    colors[source] = other;
                }
                stats.state_moves += smaller.len();
                stats.splits += 1;
                blocks.push(smaller);
                queue.push_back(other);
            }
        }
    }
    let mut canonical = vec![None; blocks.len()];
    let mut representatives = Vec::with_capacity(blocks.len());
    for (source, color) in colors.iter_mut().enumerate() {
        *color = *canonical[*color].get_or_insert_with(|| {
            representatives.push(source);
            representatives.len() - 1
        });
    }
    Ok(Partition { colors, representatives, stats })
}
