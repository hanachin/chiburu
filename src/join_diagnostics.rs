//! Bound diagnostic examples without losing counts or influencing decisions.
use serde::{ser::SerializeMap, Serialize, Serializer};
use std::collections::BTreeMap;

#[derive(Clone, Debug, Default, Serialize)]
pub struct Report {
    #[serde(serialize_with = "serialize_counts")]
    counts: crate::sealed_evidence::Snapshot<BTreeMap<(&'static str, &'static str), u64>>,
    examples: crate::sealed_evidence::Snapshot<Vec<Example>>,
}

#[cfg(test)]
mod tests {
    use super::{Report, Status};

    #[test]
    fn repeats_count_and_distinct_examples_are_capped() {
        let mut report = Report::default();
        for i in 0..40 {
            for _ in 0..2 {
                report.record((5, i), Status::KeepSeparate, "changed", &[i]);
            }
        }
        assert_eq!(report.counts[&("KeepSeparate", "changed")], 80);
        assert_eq!(report.examples.len(), 32);
        assert_eq!(report.examples[31].boundary, (5, 31));
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub(crate) enum Status {
    Joined,
    KeepSeparate,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
struct Example {
    boundary: (u64, usize),
    status: Status,
    reason: &'static str,
    path: Vec<usize>,
}

fn serialize_counts<S: Serializer>(
    counts: &BTreeMap<(&str, &str), u64>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    let mut entries = serializer.serialize_map(Some(counts.len()))?;
    for (&(status, reason), count) in counts {
        entries.serialize_entry(&format!("{status}:{reason}"), count)?;
    }
    entries.end()
}

impl Report {
    pub(crate) fn record(
        &mut self,
        boundary: (u64, usize),
        status: Status,
        reason: &'static str,
        path: &[usize],
    ) {
        let category = match status {
            Status::Joined => "Joined",
            Status::KeepSeparate => "KeepSeparate",
        };
        *self.counts.edit().entry((category, reason)).or_default() += 1;
        if self.examples.len() < 32 {
            let example = Example {
                boundary,
                status,
                reason,
                path: path.to_vec(),
            };
            if !self.examples.contains(&example) {
                self.examples.edit().push(example);
            }
        }
    }
}
