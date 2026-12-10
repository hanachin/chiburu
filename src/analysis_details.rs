//! Optional evidence for outlined calls and spans.
use serde::Serialize;
use std::collections::BTreeMap;

#[derive(Clone, Debug, Default, Serialize)]
pub struct Details {
    outline_rejections: crate::sealed_evidence::Snapshot<BTreeMap<String, BTreeMap<&'static str, Rejection>>>,
    outline_selections: crate::sealed_evidence::Snapshot<Vec<Selection>>,
}

#[derive(Clone, Debug, Serialize)]
struct Rejection {
    irep: u64,
    reason: &'static str,
    instruction_visits: u64,
}

#[derive(Clone, Debug, Serialize)]
struct Selection {
    entry: Option<String>,
    irep: u64,
    kind: &'static str,
    inline_analysis_instruction_visits: u64,
}

impl Details {
    pub(crate) fn configured() -> Option<Self> {
        let value = std::env::var("CHIBURU_STATIC_DIAGNOSTICS").ok()?;
        matches!(value.to_ascii_lowercase().as_str(), "1" | "true" | "yes").then(Self::default)
    }

    pub(crate) fn rejection(&mut self, entry: Option<&str>, irep: u64, reason: &'static str, cost: u64, kind: &'static str) {
        let key = entry.map_or_else(|| irep.to_string(), str::to_owned);
        self.outline_rejections.edit().entry(key).or_default().insert(kind, Rejection {
            irep, reason, instruction_visits: cost,
        });
    }

    pub(crate) fn selection(&mut self, entry: Option<&str>, irep: u64, kind: &'static str, cost: u64) {
        self.outline_selections.edit().push(Selection {
            entry: entry.map(str::to_owned),
            irep,
            kind,
            inline_analysis_instruction_visits: cost,
        });
    }
}
