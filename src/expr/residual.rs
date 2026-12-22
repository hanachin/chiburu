//! The movable subset of the expression arena, parameterized by operand
//! location. The original instruction must have completed without a checked
//! edge. In particular, replay cannot create a Host read, raise or allocate.
use super::{Expr, Expressions, PureOp, Types, Value};

#[derive(Debug)]
pub(crate) enum Scalar<T> {
    Apply(PureOp, Vec<T>, Types),
    Select { test: T, yes: T, no: T },
}

impl Expr {
    pub(crate) fn residual<T>(
        &self, types: Types, mut bind: impl FnMut(&Value) -> Option<T>,
    ) -> Option<Scalar<T>> {
        use PureOp::*;
        match self {
            Self::Select { test, yes, no } => Some(Scalar::Select {
                test: bind(test)?, yes: bind(yes)?, no: bind(no)?,
            }),
            Self::Apply { op, args } => {
                // Predicate inputs may have had their path-local type erased.
                // Recover only types determined by the operator itself.
                let result = match op {
                    Add | Subtract | Multiply | BoundedInteger { .. } | KnownIntegers(_)
                    | ByteSize | CharacterLength | CountByte(_) => Types::INT,
                    Greater | GreaterEqual | Less | LessEqual | Not | Equal | Truth | IsNil
                    | Empty | AsciiOnly | ValidEncoding | StartsWith | EndsWith | Include => Types::BOOL,
                    _ => return None,
                };
                if types != Types(0) && types != result { return None; }
                Some(Scalar::Apply(*op, args.iter().map(bind).collect::<Option<_>>()?, result))
            }
            _ => None,
        }
    }
}

impl<T> Scalar<T> {
    pub(crate) fn instantiate(&self, arena: &mut Expressions, resolve: impl Fn(&T) -> Value) -> Value {
        match self {
            Self::Apply(op, args, result) => arena.apply(*op, args.iter().map(resolve).collect(), *result),
            Self::Select { test, yes, no } => arena.select(resolve(test), resolve(yes), resolve(no))
                .expect("verified scalar operands"),
        }
    }
}
