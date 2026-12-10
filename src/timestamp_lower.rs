//! Wire layout and scalar bounds for the typed timestamp operations.
use crate::host::{Invocation, Scalar};

pub(crate) const OWNER: &str = "Host::Timestamp";
pub(crate) const FORMAT_OWNER: &str = "Host::DateFormat";
pub(crate) const CALENDAR_LIMIT: i64 = 8_640_000_000_000;

pub(crate) fn output_kind(owner: &str, operation: &str, field: &str, kind: Scalar) -> Scalar {
    let (min, max) = match (owner, operation, field) {
        (OWNER, "now", "nanoseconds") => (0, 999_999_999),
        (OWNER, "local-epoch", _) => (-CALENDAR_LIMIT, CALENDAR_LIMIT),
        (OWNER, "local-offset", _) => (-86_399, 86_399),
        (OWNER, "local-dst", _) => (0, 1),
        _ => return kind,
    };
    let Scalar::Integer { bytes, signed, .. } = kind else {
        return kind;
    };
    Scalar::Integer { bytes, signed, min, max }
}

/// The shared Host decoder checks pointer, length and status before reading.
/// Timestamp operations additionally require the exact fixed record width.
pub(crate) fn success_width(call: &Invocation) -> Option<usize> {
    match (call.owner.as_str(), call.name.as_str()) {
        (OWNER, "now") => Some(12),
        (OWNER, "local-epoch") => Some(8),
        (OWNER, "local-offset" | "local-dst") => Some(4),
        _ => None,
    }
}

pub(crate) fn empty_request(call: &Invocation) -> bool {
    call.owner == OWNER && call.name == "now"
}
