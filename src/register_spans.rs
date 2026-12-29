//! Instructions that only update registers, without invoking Ruby code.
use crate::opcode::Opcode::{self, *};

pub(crate) fn pure(op: &Opcode) -> bool {
    matches!(
        op,
        Nop | Move
            | LoadSelf
            | LoadNil
            | LoadTrue
            | LoadFalse
            | LoadI0
            | LoadI1
            | LoadI2
            | LoadI3
            | LoadI4
            | LoadI5
            | LoadI6
            | LoadI7
            | LoadIM1
            | LoadI8
            | LoadI16
            | LoadI32
            | LoadINeg
            | LoadLiteral
            | LoadSymbol
            | StringLiteral
            | TextParameter
            | DecimalParameter
            | Symbol
    )
}
