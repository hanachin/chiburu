//! Thread literal jumps, retaining a loop for every cycle of empty jumps.

pub(crate) fn destinations(jumps: &[Option<usize>]) -> Vec<usize> {
    let mut result: Vec<_> = jumps.iter().enumerate()
        .map(|(index, target)| target.is_none().then_some(index))
        .collect();
    let mut visited = vec![None; jumps.len()];
    for start in 0..jumps.len() {
        let mut current = start;
        let mut path = Vec::new();
        while result[current].is_none() && visited[current] != Some(start) {
            visited[current] = Some(start);
            path.push(current);
            current = jumps[current].expect("unresolved CFG jump");
        }
        let end = result[current].unwrap_or(current);
        for label in path {
            result[label] = Some(end);
        }
    }
    result.into_iter().map(Option::unwrap).collect()
}

#[cfg(test)]
mod tests {
    use super::destinations;

    #[test]
    fn threads_jumps_without_erasing_divergence() {
        assert_eq!(
            destinations(&[Some(1), Some(2), Some(1), Some(4), None, Some(0)]),
            [1, 1, 1, 4, 4, 1],
        );
    }
}
