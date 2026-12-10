//! String argument domains for independently checked native signatures.
use crate::expr::Types;
use serde::Serialize;

#[derive(Serialize)]
pub struct Argument {
    function: usize,
    argument: usize,
    classes: Vec<&'static str>,
    nonnull: bool,
}

impl Argument {
    pub(crate) fn bytes(function: usize, argument: usize, types: Types) -> Option<Self> {
        if types == Types(0) || !types.subset(Types::OPTIONAL_BYTES) {
            return None;
        }
        let mut classes = Vec::with_capacity(2);
        if types.contains(Types::NIL) {
            classes.push("NilClass");
        }
        if types.contains(Types::BYTES) {
            classes.push("String");
        }
        Some(Self { function, argument, classes, nonnull: types == Types::BYTES })
    }
}

#[derive(Serialize)]
pub struct Report {
    basis: &'static str,
    nonnull_parameters: usize,
    parameters: Vec<Argument>,
}

pub(crate) fn report(parameters: Vec<Argument>) -> Report {
    let nonnull_parameters = parameters.iter().filter(|arg| arg.nonnull).count();
    Report { basis: "source-proved classes in each stable native signature", nonnull_parameters, parameters }
}

/// A call whose type widens may use a different specialization, while a
/// published body retains the exact String classes it consumed.
pub(crate) fn accepts(formal: Types, actual: Option<Types>) -> bool {
    formal.subset(Types::OPTIONAL_BYTES)
        && actual.is_some_and(|actual| actual != Types(0) && actual.subset(formal))
}
