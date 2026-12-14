//! Lexical scopes for a typed, single-entry control graph.
use crate::wasm_commands::Code;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Step {
    Block(usize),
    Loop(usize),
    Case(usize),
    Close,
}

pub(crate) fn open_forward_scopes(starts: Vec<Option<usize>>) -> Vec<Vec<usize>> {
    let mut openings = vec![Vec::new(); starts.len()];
    let mut outer: Vec<(usize, usize)> = Vec::new();
    for (end, start) in starts.into_iter().enumerate() {
        let Some(mut start) = start else { continue };
        // Earlier outermost intervals are disjoint. Only the first interval
        // that ends after the new start can cross the new interval.
        let first = outer.partition_point(|&(_, previous_end)| previous_end <= start);
        if let Some(&(previous_start, _)) = outer.get(first) {
            start = start.min(previous_start);
        }
        outer.truncate(first);
        outer.push((start, end));
        openings[start].push(end);
    }
    openings
}

enum Work {
    Region { entry: usize, vertices: Vec<usize>, loop_body: bool },
    Emit(Step),
}

pub(crate) fn structure(entry: usize, edges: &[Vec<usize>]) -> Result<Vec<Step>, String> {
    if edges.is_empty() && entry == 0 {
        return Ok(Vec::new());
    }
    if entry >= edges.len() {
        return Err("invalid CFG entry".into());
    }
    let mut predecessors = vec![Vec::new(); edges.len()];
    for (from, targets) in edges.iter().enumerate() {
        for &to in targets {
            predecessors.get_mut(to).ok_or("CFG target out of range")?.push(from);
        }
    }

    let mut work = vec![Work::Region { entry, vertices: (0..edges.len()).collect(), loop_body: false }];
    let mut steps = Vec::new();
    while let Some(task) = work.pop() {
        let (head, vertices, loop_body) = match task {
            Work::Region { entry, vertices, loop_body } => (entry, vertices, loop_body),
            Work::Emit(step) => {
                steps.push(step);
                continue;
            }
        };
        let mut member = vec![false; edges.len()];
        for &id in &vertices {
            member[id] = true;
        }
        let is_backedge = |target| loop_body && target == head;

        // Finish-order DFS, ignoring backedges to the current loop header.
        let mut discovered = vec![false; edges.len()];
        let mut postorder = Vec::with_capacity(vertices.len());
        let mut dfs = vec![(head, 0)];
        discovered[head] = true;
        while let Some((id, offset)) = dfs.last_mut() {
            if let Some(&target) = edges[*id].get(*offset) {
                *offset += 1;
                if member[target] && !is_backedge(target) && !discovered[target] {
                    discovered[target] = true;
                    dfs.push((target, 0));
                }
            } else {
                postorder.push(*id);
                dfs.pop();
            }
        }
        if postorder.len() != vertices.len() {
            return Err("CFG contains unreachable cases".into());
        }

        // Reverse DFS in finish order yields SCCs in topological order.
        let mut owner = vec![usize::MAX; edges.len()];
        let mut groups = Vec::new();
        for id in postorder.into_iter().rev() {
            if owner[id] != usize::MAX {
                continue;
            }
            let group = groups.len();
            let mut nodes = Vec::new();
            let mut pending = vec![id];
            owner[id] = group;
            while let Some(node) = pending.pop() {
                nodes.push(node);
                if is_backedge(node) {
                    continue;
                }
                for &from in &predecessors[node] {
                    if member[from] && owner[from] == usize::MAX {
                        owner[from] = group;
                        pending.push(from);
                    }
                }
            }
            groups.push(nodes);
        }
        let mut starts = vec![None; groups.len()];
        let mut labels = Vec::with_capacity(groups.len());
        let mut loops = Vec::with_capacity(groups.len());
        for (group, nodes) in groups.iter().enumerate() {
            let first = nodes[0];
            let cyclic = nodes.len() > 1 || (!is_backedge(first) && edges[first].contains(&first));
            let mut label = None;
            for &node in nodes {
                let mut entered = node == entry;
                for &from in &predecessors[node] {
                    let previous = owner[from];
                    if previous == group {
                        continue;
                    }
                    entered = true;
                    if previous < group && !is_backedge(node) {
                        starts[group] = Some(starts[group].map_or(previous, |start: usize| start.min(previous)));
                    }
                }
                if entered && label.replace(node).is_some() && cyclic {
                    return Err("irreducible CFG: cycle has multiple entries".into());
                }
            }
            labels.push(label.unwrap_or(first));
            loops.push(cyclic);
        }
        let openings = open_forward_scopes(starts);
        let mut closing = vec![false; groups.len()];
        let mut region = Vec::new();
        for (position, nodes) in groups.into_iter().enumerate() {
            if closing[position] {
                region.push(Work::Emit(Step::Close));
            }
            for &end in openings[position].iter().rev() {
                region.push(Work::Emit(Step::Block(labels[end])));
                closing[end] = true;
            }
            let id = labels[position];
            if loops[position] {
                region.extend([
                    Work::Emit(Step::Loop(id)),
                    Work::Region { entry: id, vertices: nodes, loop_body: true },
                    Work::Emit(Step::Close),
                ]);
            } else {
                region.push(Work::Emit(Step::Case(id)));
            }
        }
        work.extend(region.into_iter().rev());
    }
    validate(&steps, edges)?;
    Ok(steps)
}

fn validate(steps: &[Step], edges: &[Vec<usize>]) -> Result<(), String> {
    let mut stack = Vec::new();
    let mut active = vec![false; edges.len()];
    for &step in steps {
        match step {
            Step::Block(id) | Step::Loop(id) => {
                stack.push(id);
                active[id] = true;
            }
            Step::Close => active[stack.pop().ok_or("unbalanced CFG scope")?] = false,
            Step::Case(id) => {
                if edges[id].iter().any(|&target| !active[target]) {
                    return Err("CFG destination has no lexical label".into());
                }
            }
        }
    }
    if !stack.is_empty() {
        return Err("unclosed CFG scope".into());
    }
    Ok(())
}

#[chiburu_wasm_templates::lower]
pub(crate) fn emit(
    steps: &[Step],
    mut case: impl FnMut(usize) -> Result<Code, String>,
) -> Result<Code, String> {
    let mut code = Code::new();
    for &step in steps {
        match step {
            Step::Block(id) => writeln!(code, "(block $cfg{id}").unwrap(),
            Step::Loop(id) => writeln!(code, "(loop $cfg{id}").unwrap(),
            Step::Close => code.push_str(")\n"),
            Step::Case(id) => code.push_str(&case(id)?),
        }
    }
    Ok(code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[chiburu_wasm_templates::lower]
    fn nested_loops_with_exits_have_lexical_targets() {
        // 0 is the outer header and 1 is the inner header. Case 2 can
        // return to the inner header or exit both loops to case 4.
        let edges = [vec![1, 4], vec![2, 3], vec![1, 4], vec![0], vec![]];
        let steps = structure(0, &edges).unwrap();
        let cases: Vec<_> = steps.iter().filter_map(|step| match step {
            Step::Case(id) => Some(*id),
            _ => None,
        }).collect();
        assert_eq!(cases, vec![0, 1, 2, 3, 4]);
        assert_eq!(steps.iter().filter(|step| matches!(step, Step::Loop(_))).count(), 2);
        let body = emit(&steps, |id| Ok(match id {
            0 => "(br_if $cfg4 (i32.eq (local.get 0) (local.get 2))) (br $cfg1)".into(),
            1 => "(br_if $cfg3 (i32.eq (local.get 1) (local.get 3))) (br $cfg2)".into(),
            2 => "(local.set 1 (i32.add (local.get 1) (i32.const 1))) (br $cfg1)".into(),
            3 => "(local.set 1 (i32.const 0)) (local.set 0 (i32.add (local.get 0) (i32.const 1))) (br $cfg0)".into(),
            _ => Code::new(),
        })).unwrap();
        let wasm = crate::wasm_commands::encode(&format!("(module (func (param i32 i32 i32 i32) {body}))")).unwrap();
        wasmparser::Validator::new().validate_all(&wasm).unwrap();
    }

    #[test]
    fn refuses_invalid_and_irreducible_control_graphs() {
        let irreducible = [vec![1, 2], vec![2], vec![1]];
        let nested = [vec![1, 2], vec![2, 0], vec![1, 0]];
        for graph in [irreducible, nested] {
            assert_eq!(structure(0, &graph).unwrap_err(), "irreducible CFG: cycle has multiple entries");
        }
        assert!(structure(0, &[vec![1]]).is_err());
        assert!(structure(0, &[vec![], vec![]]).is_err());
        assert_eq!(structure(0, &[vec![0]]).unwrap(),
                   vec![Step::Loop(0), Step::Case(0), Step::Close]);
    }
}
