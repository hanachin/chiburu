//! Minimum partition of a set of rows with a capacity per column.
//! Pairwise compatibility is insufficient: seven singletons fit in
//! pairs but not in a single six-value domain.
use super::{Leaf, Row};
use crate::integer_limits::FINITE_LIMIT;
use std::collections::BTreeSet;

fn join(left: &Row, right: &Row) -> Option<Row> {
    left.iter().zip(right).map(|(&a, &b)| a.join(b)).collect()
}

fn capacity_bound(rows: &[Row]) -> usize {
    (0..rows[0].len()).filter_map(|i| {
        if !matches!(rows[0][i], Leaf::Cell(_)) { return None; }
        let values: BTreeSet<_> = rows.iter().flat_map(|row| {
            let Leaf::Cell(values) = row[i] else { unreachable!() };
            values
        }).collect();
        Some(values.len().div_ceil(FINITE_LIMIT))
    }).max().unwrap_or(1)
}

struct Search<'a> {
    rows: &'a [Row],
    groups: Vec<Row>,
    assignment: Vec<usize>,
    budget: &'a mut usize,
}

impl Search<'_> {
    // Group numbers follow first use. Assigning the next row to two
    // identical unions would give the same subproblem up to renaming.
    fn fit(&mut self, limit: usize) -> Option<bool> {
        let Some(row) = self.rows.get(self.assignment.len()) else { return Some(true) };
        for i in 0..self.groups.len() {
            *self.budget = self.budget.checked_sub(row.len())?;
            if self.groups[..i].contains(&self.groups[i]) { continue; }
            let Some(union) = join(&self.groups[i], row) else { continue };
            let old = std::mem::replace(&mut self.groups[i], union);
            self.assignment.push(i);
            if self.fit(limit)? { return Some(true); }
            self.assignment.pop();
            self.groups[i] = old;
        }
        if self.groups.len() < limit {
            self.assignment.push(self.groups.len());
            self.groups.push(row.clone());
            if self.fit(limit)? { return Some(true); }
            self.groups.pop();
            self.assignment.pop();
        }
        Some(false)
    }
}

/// Rows are unique and sorted. Only return a solution with a proof of
/// minimality. Never expose the best prefix on budget exhaustion.
pub(super) fn solve(rows: &[Row], budget: &mut usize) -> Option<Vec<Row>> {
    if rows.len() < 2 { return Some(rows.to_vec()); }
    let mut search = Search { rows, groups: vec![], assignment: vec![], budget };
    for limit in capacity_bound(rows)..rows.len() {
        if search.fit(limit)? {
            return Some(search.assignment.iter().map(|&i| search.groups[i].clone()).collect());
        }
    }
    Some(rows.to_vec())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set(xs: &[i64]) -> Leaf {
        let mut result = [*xs.last().unwrap(); FINITE_LIMIT];
        result[..xs.len()].copy_from_slice(xs);
        Leaf::Cell(result)
    }

    #[test]
    fn first_fit_can_require_a_third_group() {
        let rows = vec![
            vec![set(&[0, 1, 2, 3])],
            vec![set(&[0, 1, 4, 5])],
            vec![set(&[0, 2, 6, 7])],
            vec![set(&[1, 4, 8, 9])],
        ];
        let solution = solve(&rows, &mut 1000).unwrap();
        assert_eq!(solution[0], solution[2]);
        assert_eq!(solution[1], solution[3]);
        assert_ne!(solution[0], solution[1]);
        assert!(solve(&rows, &mut 1).is_none());
    }

    // Independent oracle: enumerate all feasible subsets containing
    // the first remaining row, using ordinary sets for each column.
    fn oracle(rows: &[Row], remaining: usize) -> usize {
        if remaining == 0 { return 0; }
        let mut best = remaining.count_ones() as usize;
        let mut subset = remaining;
        while subset > 0 {
            if subset.trailing_zeros() == remaining.trailing_zeros() &&
                (0..rows[0].len()).all(|c| {
                    rows.iter().enumerate().filter(|(i, _)| subset & (1 << i) != 0)
                        .flat_map(|(_, row)| match row[c] { Leaf::Cell(xs) => xs, _ => unreachable!() }).collect::<BTreeSet<_>>().len() <= FINITE_LIMIT
                })
            {
                best = best.min(1 + oracle(rows, remaining ^ subset));
                if best == 1 { break; }
            }
            subset = (subset - 1) & remaining;
        }
        best
    }

    #[test]
    fn correlated_graphs_match_exhaustive_minimum() {
        let mut seed = 41u32;
        for n in 2..=7 {
            for _ in 0..16 {
                let rows: Vec<Row> = (0..n).map(|_| (0..3).map(|_| {
                    let mut xs = [0; 3];
                    for x in &mut xs {
                        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                        *x = i64::from(seed >> 28);
                    }
                    xs.sort();
                    set(&xs)
                }).collect()).collect::<BTreeSet<_>>().into_iter().collect();
                let assignments = solve(&rows, &mut 1_000_000).unwrap();
                assert_eq!(assignments.iter().collect::<BTreeSet<_>>().len(),
                    oracle(&rows, (1 << rows.len()) - 1));
                for (row, union) in rows.iter().zip(assignments) {
                    assert_eq!(join(row, &union).as_ref(), Some(&union));
                }
            }
        }
    }
}
