//! Put a single-entry continuation DAG in lexical Wasm blocks. Shared
//! continuations with callers in different functions retain one function.
use crate::wasm_commands::Code;
use crate::{application::Application, cfg_sharing, plan::Node, residual_cfg::Graph};
use serde::Serialize;

// Keep the same nesting ceiling for WAT assembly. A region with shallow
// forward scopes can keep more blocks and their edge values in one function.
const MAX_BLOCK_DEPTH: usize = 63;
const MAX_REGION_BLOCKS: usize = 256;
const MAX_NATIVE_BLOCKS: usize = 4096;

pub(crate) struct Function {
    pub(crate) blocks: Vec<usize>,
    pub(crate) openings: Vec<Vec<usize>>,
}

#[derive(Serialize)]
pub struct Report {
    pub blocks: usize,
    pub functions: usize,
    pub local_edges: usize,
    pub fallthrough_edges: usize,
    pub max_block_depth: usize,
}

pub(crate) struct Layout {
    pub(crate) functions: Vec<Function>,
    pub(crate) report: Report,
    owners: Vec<Option<usize>>,
    fallthrough: Vec<Option<usize>>,
}

fn reverse_postorder(
    root: usize, live: &[usize], successors: &[Vec<usize>],
) -> Result<Vec<usize>, String> {
    let mut order = Vec::with_capacity(live.len());
    let mut state = vec![0; successors.len()];
    for start in std::iter::once(root).chain(live.iter().copied()) {
        if state[start] != 0 {
            continue;
        }
        state[start] = 1;
        let mut stack = vec![(start, successors[start].iter())];
        while let Some((id, edges)) = stack.last_mut() {
            match edges.next().copied() {
                Some(next) if state[next] == 1 =>
                    return Err("structured continuation graph contains a cycle".into()),
                Some(next) if state[next] == 0 => {
                    state[next] = 1;
                    stack.push((next, successors[next].iter()));
                }
                Some(_) => {}
                None => {
                    state[*id] = 2;
                    order.push(*id);
                    stack.pop();
                }
            }
        }
    }
    if order.len() != live.len() {
        return Err("structured continuation graph has an unlisted target".into());
    }
    order.reverse();
    Ok(order)
}

fn partition(
    order: &[usize], predecessors: &[Vec<usize>], boundaries: &[bool],
    group_limits: Option<(&[Option<usize>], &[usize])>,
) -> (Vec<Function>, Vec<Option<usize>>, usize) {
    let mut functions = Vec::<Function>::new();
    let mut owners: Vec<Option<usize>> = vec![None; predecessors.len()];
    let mut local_edges = 0;
    for &id in order {
        let incoming = &predecessors[id];
        let parent = incoming.first().and_then(|&source| owners[source]);
        let limit = group_limits.map_or(MAX_REGION_BLOCKS, |(groups, limits)| {
            limits[groups[id].expect("scheduled CFG node")]
        });
        let existing = parent.filter(|&owner| {
            !boundaries[id] && functions[owner].blocks.len() < limit
                && incoming.iter().all(|&source| {
                    owners[source] == Some(owner)
                        && group_limits.is_none_or(|(groups, _)| groups[source] == groups[id])
                })
        });
        let owner = existing.unwrap_or_else(|| {
            functions.push(Function { blocks: Vec::new(), openings: Vec::new() });
            functions.len() - 1
        });
        if existing.is_some() {
            local_edges += incoming.len();
        }
        owners[id] = Some(owner);
        functions[owner].blocks.push(id);
    }
    (functions, owners, local_edges)
}

/// Isolated request methods use a single activation for arguments. The
/// temporaries that survive a transfer are already explicit in the IR.
/// Partition only large DAGs, keeping loops in their lexical function.
pub(crate) fn native_regions(root: usize, edges: &[Vec<usize>]) -> Option<(Vec<Function>, Vec<Option<usize>>)> {
    if edges.len() <= MAX_NATIVE_BLOCKS { return None; }
    let live: Vec<_> = (0..edges.len()).collect();
    let order = reverse_postorder(root, &live, edges).ok()?;
    if order.first() != Some(&root) { return None; }
    let mut predecessors = vec![Vec::new(); edges.len()];
    for (id, successors) in edges.iter().enumerate() {
        for &next in successors { predecessors[next].push(id); }
    }
    let (parts, owners, _) = partition(&order, &predecessors, &vec![false; edges.len()], None);
    Some((parts, owners))
}

fn schedule(
    functions: &mut [Function], nodes: &[Node], predecessors: &[Vec<usize>],
    successors: &[Vec<usize>],
) -> (Vec<Option<usize>>, Vec<usize>, usize) {
    let mut fallthrough = vec![None; successors.len()];
    let mut positions = vec![0; successors.len()];
    let mut depths = Vec::with_capacity(functions.len());
    let mut fallthrough_edges = 0;
    for function in functions {
        for (position, &id) in function.blocks.iter().enumerate() {
            positions[id] = position;
        }
        let mut starts = vec![None; function.blocks.len()];
        for (position, pair) in function.blocks.windows(2).enumerate() {
            let (source, target) = (pair[0], pair[1]);
            let linear = matches!(nodes[source], Node::Branch { .. } | Node::IteratorHash { .. })
                && successors[source].iter().all(|&next| next == target)
                && predecessors[target].iter().all(|&previous| previous == source);
            if linear {
                fallthrough[source] = Some(target);
                fallthrough_edges += 1;
            } else {
                starts[position + 1] = predecessors[target].iter()
                    .map(|&previous| positions[previous]).min();
            }
        }
        function.openings = crate::cfg_regions::open_forward_scopes(starts);
        let mut depth = 0;
        let mut peak = 0;
        for (position, openings) in function.openings.iter().enumerate() {
            if position > 0 && fallthrough[function.blocks[position - 1]].is_none() {
                depth -= 1;
            }
            depth += openings.len();
            peak = peak.max(depth);
        }
        depths.push(peak);
    }
    (fallthrough, depths, fallthrough_edges)
}

#[chiburu_wasm_templates::lower]
impl Layout {
    pub(crate) fn falls_through(&self, source: usize) -> bool {
        self.fallthrough[source].is_some()
    }

    pub(crate) fn transfer(&self, source: usize, target: usize, tail: bool) -> Code {
        if tail && self.fallthrough[source] == Some(target) {
            Code::new()
        } else if self.owners[source] == self.owners[target] {
            format!("(br $to{target})")
        } else if tail {
            format!("(call $n{target})")
        } else {
            format!("(return (call $n{target}))")
        }
    }
}

pub(crate) fn structure(
    app: &Application,
    graph: &Graph,
    shared: &cfg_sharing::Layout,
) -> Result<Layout, String> {
    structure_graph(&app.plan.nodes, graph, shared.root,
        shared.live_nodes().collect(), |target| shared.canonical(target))
}

pub(crate) fn structure_graph(
    nodes: &[Node],
    graph: &Graph,
    root: usize,
    mut live: Vec<usize>,
    canonical: impl Fn(usize) -> usize,
) -> Result<Layout, String> {
    let size = graph.edges.len();
    live.sort_unstable();
    live.dedup();
    let mut boundaries = vec![false; size];
    boundaries[root] = true;
    let mut predecessors = vec![Vec::new(); size];
    let mut successors = vec![Vec::new(); size];
    for &source in &live {
        let edges = &graph.edges[source];
        if matches!(nodes[source], Node::TextResult(_) | Node::Response | Node::ArrayEach { .. }) {
            boundaries[source] = true;
        }
        for &target in &edges.next {
            let target = canonical(target);
            successors[source].push(target);
            predecessors[target].push(source);
        }
        if let Some(entry) = edges.call {
            let entry = canonical(entry);
            boundaries[entry] = true;
            successors[source].push(entry);
        }
    }
    // Schedule the residual graph in reverse postorder to keep
    // branch arms adjacent and shorten the lifetime of forward labels.
    let order = reverse_postorder(root, &live, &successors)?;
    let (mut functions, mut owners, mut local_edges) =
        partition(&order, &predecessors, &boundaries, None);
    let (mut fallthrough, mut depths, mut fallthrough_edges) =
        schedule(&mut functions, nodes, &predecessors, &successors);
    if depths.iter().any(|&depth| depth > MAX_BLOCK_DEPTH) {
        let limits: Vec<_> = depths.iter().map(|&depth| {
            if depth > MAX_BLOCK_DEPTH { MAX_BLOCK_DEPTH + 1 } else { MAX_REGION_BLOCKS }
        }).collect();
        (functions, owners, local_edges) =
            partition(&order, &predecessors, &boundaries, Some((&owners, &limits)));
        (fallthrough, depths, fallthrough_edges) =
            schedule(&mut functions, nodes, &predecessors, &successors);
    }
    let report = Report {
        blocks: order.len(),
        functions: functions.len(),
        local_edges,
        fallthrough_edges,
        max_block_depth: depths.into_iter().max().unwrap_or_default(),
    };
    Ok(Layout { functions, report, owners, fallthrough })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ids::NodeId, value::Value};

    #[test]
    fn large_native_dags_split_only_at_single_entries() {
        let mut edges: Vec<_> = (0..MAX_NATIVE_BLOCKS).map(|i| vec![i + 1]).collect();
        edges.push(vec![]);
        edges[0].push(MAX_REGION_BLOCKS + 3);
        edges[1].push(MAX_NATIVE_BLOCKS);
        let (parts, owners) = native_regions(0, &edges).unwrap();
        assert_eq!(parts[0].blocks[0], 0);
        assert!(parts.iter().all(|part| part.blocks.len() <= MAX_REGION_BLOCKS));
        for (id, targets) in edges.iter().enumerate() {
            for &dst in targets {
                if owners[id] != owners[dst] {
                    assert_eq!(parts[owners[dst].unwrap()].blocks[0], dst);
                }
            }
        }
        edges[MAX_NATIVE_BLOCKS].push(1);
        assert!(native_regions(0, &edges).is_none());
        assert!(native_regions(0, &[vec![1], vec![]]).is_none());
    }

    fn layout(edges: Vec<Vec<usize>>) -> Layout {
        let nodes: Vec<_> = edges.iter().map(|edges| match edges.as_slice() {
            [yes, no] => Node::Branch {
                test: Value::Bool(true), yes: NodeId(*yes as u32), no: NodeId(*no as u32),
            },
            [target] => Node::Jump(NodeId(*target as u32)),
            _ => Node::RegionExit(0),
        }).collect();
        let graph = Graph {
            root: 0,
            edges: edges.into_iter().map(|next| crate::residual_cfg::Edges {
                call: None, next, resume: None,
            }).collect(),
        };
        structure_graph(&nodes, &graph, 0, (0..nodes.len()).collect(), |id| id).unwrap()
    }

    #[test]
    fn shallow_diamonds_share_one_function_and_one_copy_of_each_join() {
        let mut edges = Vec::new();
        for block in (0..150).step_by(3) {
            edges.extend([vec![block + 1, block + 2], vec![block + 3], vec![block + 3]]);
        }
        edges.push(vec![]);
        let value = layout(edges);
        assert_eq!(value.functions.len(), 1);
        let order = &value.functions[0].blocks;
        assert_eq!(&order[..7], &[0, 2, 1, 3, 5, 4, 6]);
        assert_eq!(value.report.blocks, 151);
        assert!(value.report.max_block_depth < 8);
    }

    #[test]
    fn crossing_forward_labels_keep_the_nesting_limit() {
        let count = 82;
        let mut edges: Vec<_> = (0..count).map(|i| vec![i + 1, count + i]).collect();
        edges.extend((count..count * 2 - 1).map(|id| vec![id + 1]));
        edges.push(vec![]);
        let value = layout(edges);
        assert_eq!(value.report.blocks, count * 2);
        assert!(value.functions.len() > 1);
        assert!(value.report.max_block_depth <= MAX_BLOCK_DEPTH);
    }
}
