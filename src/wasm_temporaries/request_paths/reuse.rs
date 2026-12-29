//! A one-visit query observes only its caller closure. Within that
//! projection, unrelated calls are identity. Match functions by the
//! paths from the request entry, independently of names and ordinals.
use super::{Event, Function, Graph, RequestPaths};

#[derive(Default)]
pub(crate) struct Proofs {
    root: usize,
    functions: Vec<Option<Function>>,
    callers: Vec<usize>,
    results: Vec<Option<bool>>,
}

impl Proofs {
    fn matching(&self, paths: &RequestPaths, graph: &Graph<'_>) -> Vec<Option<usize>> {
        let mut candidates = vec![None; paths.functions.len()];
        let mut matches = vec![0; paths.functions.len()];
        candidates[paths.root] = Some(self.root);
        // A matched caller can nominate the old target at each call
        // position. Every edge must agree, including repeated calls.
        // A split loses incoming edges and a merge gains or mixes them.
        // This makes the correspondence one-to-one by induction.
        for &id in &paths.order {
            let Some(old) = candidates[id] else { continue };
            let current = paths.functions[id].as_ref().unwrap();
            let Some(prior) = self.functions[old].as_ref() else {
                candidates[id] = None;
                continue;
            };
            if matches[id] != graph.functions[id].callers.len()
                || matches[id] != self.callers[old]
                || current.edges != prior.edges
            {
                candidates[id] = None;
                continue;
            }
            for (new, old) in current.events.iter().zip(&prior.events) {
                if let (Event::Call(child), Event::Call(before)) = (*new, *old) {
                    let child = child as usize;
                    if paths.rank[child].is_none() || child == paths.root {
                        continue;
                    }
                    if *candidates[child].get_or_insert(before as usize) == before as usize {
                        matches[child] += 1;
                    }
                }
            }
        }
        candidates
    }

    pub(super) fn prepare(&mut self, paths: &mut RequestPaths, graph: &Graph<'_>, queries: &[usize]) {
        let mut hits = 0;
        if !self.functions.is_empty() {
            let matched = self.matching(paths, graph);
            for &id in queries {
                if let Some(result) = matched[id].and_then(|old| self.results[old]) {
                    paths.once[id] = Some(result);
                    hits += 1;
                }
            }
        }
        paths.prepare_once(graph, queries.to_vec());
        self.root = paths.root;
        // Retain just the caller closure of the queries. A callee outside
        // it contributes the identity for every lane. If it acquires a
        // relevant call next time, matching will miss at that edge.
        let mut needed = vec![false; paths.functions.len()];
        for &id in queries {
            needed[id] = true;
        }
        for &id in paths.order.iter().rev() {
            if needed[id] && id != paths.root {
                for &caller in &graph.functions[id].callers {
                    needed[caller] = true;
                }
            }
        }
        self.functions = std::mem::take(&mut paths.functions);
        for (entry, keep) in self.functions.iter_mut().zip(needed) {
            if !keep {
                *entry = None;
            } else if let Some(f) = entry {
                // Projection can leave storage for the entire original body.
                f.events.shrink_to_fit();
            }
        }
        self.callers = graph.functions.iter().map(|f| f.callers.len()).collect();
        self.results = vec![None; self.functions.len()];
        // Record only the actual path queries, not the preliminary
        // ownership facts supplied by the caller.
        for &id in queries {
            self.results[id] = paths.once[id];
        }
        if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
            eprintln!("edit wasm proofs {hits}/{}", queries.len());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wasm_temporaries::{recursive, request_activations, request_paths::shared_activations};
    use wast::{core::ModuleKind, parser, Wat};

    fn prove(cache: &mut Proofs, declarations: &str, code: &str) -> bool {
        let source = format!(
            r#"(module
            (global $used (mut i32) (i32.const 0))
            {declarations}
            (func (export "wit_call") (param $x i32) (result i32 i32 i32)
             (if (global.get $used) (then (return (i32.const 1) (i32.const 0) (i32.const 0))))
             (global.set $used (i32.const 1))
             {code}
             (i32.const 0) (i32.const 0) (i32.const 0)))"#
        );
        let buffer = parser::ParseBuffer::new(&source).unwrap();
        let Wat::Module(module) = parser::parse::<Wat>(&buffer).unwrap() else {
            unreachable!()
        };
        let ModuleKind::Text(fields) = &module.kind else {
            unreachable!()
        };
        let graph = Graph::new(fields).unwrap();
        let (owned, mut once, _) = request_activations(fields, &graph, &recursive(&graph.functions));
        let id = graph.function_ids["join"];
        let mut paths = RequestPaths::new(fields, &graph, &owned, &once).unwrap();
        let expected = paths.at_most_once(&graph, id);
        shared_activations(fields, &graph, &owned, &mut once, Some(cache));
        assert_eq!(once[id], expected);
        once[id]
    }

    #[test]
    fn caller_paths_survive_renumbering_but_not_new_calls_or_loops() {
        let mut cache = Proofs::default();
        let either = "(if (local.get $x) (then (call $a)) (else (call $b)))";
        let both = "(call $a) (call $b)";
        let first = "(func $join) (func $a (call $join)) (func $b (call $join))";
        let moved =
            "(func $b (call $join)) (func $other) (func $a (drop (i32.const 2)) (call $join)) (func $join)";
        assert!(prove(&mut cache, first, either));
        assert!(prove(&mut cache, moved, either));
        assert!(!prove(&mut cache, moved, both));
        assert!(prove(&mut cache, first, either));
        assert!(!prove(
            &mut cache,
            first,
            &format!("(loop $l {either} (br_if $l (local.get $x)))")
        ));
        assert!(prove(&mut cache, first, either));
        let duplicate = first.replace("$a (call", "$a (call $join) (call");
        assert!(!prove(&mut cache, &duplicate, either));
        assert!(prove(&mut cache, moved, either));
    }
}
