// Compare lexical structure against a separate dominance-based reducibility test.
#[allow(dead_code)]
#[path = "../src/cfg_regions.rs"]
mod cfg_regions;
use cfg_regions::{structure, Step};

fn reachable(edges: &[Vec<usize>], entry: usize, omit: usize) -> u32 {
    let mut seen = 0;
    let mut pending = vec![entry];
    while let Some(id) = pending.pop() {
        if id != omit && seen & (1 << id) == 0 {
            seen |= 1 << id;
            pending.extend(&edges[id]);
        }
    }
    seen
}

fn acyclic_without_backedges(edges: &[Vec<usize>], entry: usize) -> bool {
    let n = edges.len();
    let without: Vec<_> = (0..n).map(|id| reachable(edges, entry, id)).collect();
    let forward: Vec<Vec<_>> = edges.iter().enumerate().map(|(id, targets)|
        targets.iter().copied().filter(|&target| without[target] & (1 << id) != 0).collect()
    ).collect();
    forward.iter().enumerate().all(|(id, targets)| targets.iter().all(|&next|
        reachable(&forward, next, n) & (1 << id) == 0
    ))
}

fn audit(steps: &[Step], edges: &[Vec<usize>], entry: usize) {
    let mut cases = Vec::new();
    let mut scope = Vec::new();
    let mut targets = vec![None; steps.len()];
    for (position, step) in steps.iter().enumerate() {
        match *step {
            Step::Block(id) | Step::Loop(id) => scope.push((position, id)),
            Step::Close => {
                let (begin, id) = scope.pop().unwrap();
                targets[begin] = Some((if matches!(steps[begin], Step::Loop(_)) { begin + 1 } else { position + 1 }, id));
            }
            Step::Case(id) => cases.push(id),
        }
    }
    assert_eq!(cases[0], entry);
    cases.sort_unstable();
    assert!(cases.into_iter().eq(0..edges.len()));
    for &(position, id) in targets.iter().flatten() {
        let next = steps[position..].iter().find_map(|step| match step {
            Step::Case(id) => Some(*id),
            _ => None,
        });
        assert_eq!(next, Some(id));
    }
}

fn main() {
    let mut checked = 0;
    let mut reducible = 0;
    for n in 1..=4 {
        for mask in 0..1u32 << (n * n) {
            let edges: Vec<Vec<_>> = (0..n).map(|id|
                (0..n).filter(|&target| mask & (1 << (id * n + target)) != 0).collect()
            ).collect();
            for entry in 0..n {
                let expected = reachable(&edges, entry, n) == (1 << n) - 1
                    && acyclic_without_backedges(&edges, entry);
                let steps = structure(entry, &edges);
                assert_eq!(steps.is_ok(), expected, "{edges:?} at {entry}: {steps:?}");
                if let Ok(steps) = steps {
                    audit(&steps, &edges, entry);
                    reducible += 1;
                }
                checked += 1;
            }
        }
    }
    println!("{checked} graphs checked, {reducible} reducible");
}
