//! mruby's triangular probing over private Hash entries.
//! Keep bucket locations separate from the insertion-order list.
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Bucket {
    Empty,
    Deleted,
    Entry(usize),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Index {
    buckets: Vec<Bucket>,
}

impl Index {
    pub(crate) fn new(width: usize) -> Option<Self> {
        // Large/unknown layouts still use order-independent equality proofs.
        (width.is_power_of_two() && width <= 4096)
            .then(|| Self { buckets: vec![Bucket::Empty; width] })
    }

    pub(crate) fn probes(&self, code: u32) -> impl Iterator<Item = (usize, Bucket)> + '_ {
        let mask = self.buckets.len() - 1;
        let mut pos = code as usize & mask;
        (1..=self.buckets.len()).map(move |step| {
            let current = pos;
            pos = (pos + step) & mask;
            (current, self.buckets[current])
        })
    }

    pub(crate) fn place(&mut self, code: u32, entry: usize) {
        let position = self.probes(code).find(|&(_, cell)| cell == Bucket::Empty)
            .expect("Hash index has an empty bucket").0;
        self.buckets[position] = Bucket::Entry(entry);
    }

    pub(crate) fn delete(&mut self, entry: usize) {
        for bucket in &mut self.buckets {
            if let Bucket::Entry(index) = *bucket {
                *bucket = match index.cmp(&entry) {
                    std::cmp::Ordering::Equal => Bucket::Deleted,
                    std::cmp::Ordering::Greater => Bucket::Entry(index - 1),
                    std::cmp::Ordering::Less => *bucket,
                };
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tombstones_are_skipped_and_entry_order_stays_dense() {
        let mut index = Index::new(32).unwrap();
        index.place(31, 0);
        index.place(63, 1);
        index.place(31, 2);
        index.delete(0);
        index.place(31, 2);
        let prefix = index.probes(31).take(5).collect::<Vec<_>>();
        assert_eq!(prefix, vec![(31, Bucket::Deleted), (0, Bucket::Entry(0)),
            (2, Bucket::Entry(1)), (5, Bucket::Entry(2)), (9, Bucket::Empty)]);
    }
}
