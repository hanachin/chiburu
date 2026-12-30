//! String addition across the supported ASCII-compatible encodings.
use crate::{
    branch_facts,
    builtins::Failure,
    dynamic::verify,
    expr::{self, PureOp, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) fn add(
    m: &mut Machine,
    left: &Value,
    right: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let right_types = expr::types(right);
    if expr::types(left) != Some(Types::BYTES)
        || !matches!(right_types, Some(Types::BYTES | Types::OPTIONAL_BYTES))
    {
        return Ok(None);
    }
    if right_types == Some(Types::OPTIONAL_BYTES) {
        verify(m, "String", "+", implicit)?;
        return Ok(Some(Step::Refine { value: right.clone(), nil_test: true }));
    }
    let (left_mode, right_mode) = {
        let arena = m.expressions.borrow();
        match (arena.encoding(left), arena.encoding(right)) {
            (Some(left), Some(right)) if left != right => (left, right),
            _ => return Ok(None),
        }
    };
    verify(m, "String", "+", implicit)?;
    let mut output_mode = None;
    for (value, mode) in [(right, left_mode), (left, right_mode)] {
        if branch_facts::ascii_content(m, value) {
            output_mode = Some(mode);
            break;
        }
        if m.expressions.borrow().literal_content(value).is_some() {
            continue;
        }
        let test =
            m.expressions
                .borrow_mut()
                .apply(PureOp::AsciiOnly, vec![value.clone()], Types::BOOL);
        match branch_facts::known(m, &test) {
            Some(true) => {
                output_mode = Some(mode);
                break;
            }
            Some(false) => {}
            None => {
                return Ok(Some(Step::Refine {
                    value: test,
                    nil_test: false,
                }));
            }
        }
    }
    let Some(mode) = output_mode else {
        return Err(Failure::Ruby(crate::string_encoding::incompatible(left_mode, right_mode)));
    };
    let result = {
        let mut arena = m.expressions.borrow_mut();
        let joined = arena.apply(
            PureOp::Concat,
            vec![left.clone(), right.clone()],
            Types::BYTES,
        );
        if arena.encoding(&joined) == Some(mode) {
            joined
        } else {
            arena.encoded(joined, mode, Types::BYTES)
        }
    };
    crate::arrays::returning(m, result, destination)
}
