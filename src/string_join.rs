//! Join a known list of text fragments with a balanced expression tree.
use crate::{
    builtins::Failure,
    expr::{Expr, Expressions, PureOp, Types},
    machine::{Completion, Machine, Step},
    value::Value,
};

pub(crate) fn build(
    arena: &mut Expressions,
    mut values: Vec<Value>,
    separator: &Value,
) -> Result<Value, String> {
    if values.is_empty() {
        return Ok(arena.fresh_copy(Value::text("")));
    }
    if values.len() == 1 {
        return Ok(arena.fresh_copy(values.pop().expect("one join item")));
    }
    let pieces = separated(values, separator);
    compatible(arena, &pieces)?;
    Ok(concatenate(arena, pieces))
}

fn separated(values: Vec<Value>, separator: &Value) -> Vec<Value> {
    let mut pieces = Vec::with_capacity(values.len().saturating_mul(2));
    for (index, value) in values.into_iter().enumerate() {
        if index != 0 {
            pieces.push(separator.clone());
        }
        pieces.push(value);
    }
    pieces
}

pub(crate) fn compatible(arena: &Expressions, pieces: &[Value]) -> Result<(), String> {
    // The encoding of one possibly non-ASCII piece may be determined at
    // runtime. Only a second such piece can make this join incompatible.
    let mut modes = pieces
        .iter()
        .filter(|piece| !arena.ascii_known(piece))
        .map(|piece| arena.non_ascii_encoding(piece));
    if let Some(first) = modes.next() {
        for next in modes {
            match (first, next) {
                (Some(a), Some(b)) if a == b => {}
                (Some(_), Some(_)) => return Err("join text needs compatible encodings".into()),
                _ => return Err("join text needs an encoding".into()),
            }
        }
    }
    Ok(())
}

fn concatenate(arena: &mut Expressions, mut pieces: Vec<Value>) -> Value {
    // Keep the depth logarithmic for long source backtraces.
    while pieces.len() > 1 {
        let mut pairs = pieces.into_iter();
        let mut next = Vec::with_capacity(pairs.len().div_ceil(2));
        while let Some(left) = pairs.next() {
            next.push(if let Some(right) = pairs.next() {
                arena.apply(PureOp::Concat, vec![left, right], Types::BYTES)
            } else {
                left
            });
        }
        pieces = next;
    }
    pieces.pop().expect("a nonempty join has a result")
}

/// A flat list of exact Strings has no coercion callbacks. Inserting
/// or trimming ASCII slashes cannot hide or create a NUL.
pub(crate) fn path(
    m: &mut Machine, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let inputs = if let [array @ Value::Local(_)] = args {
        let Ok(object) = m.state.object(array) else { return Ok(None) };
        if object.kind != "Array" || object.class != "Array" { return Ok(None); }
        object.data.clone()
    } else {
        args.to_vec()
    };
    if !(2..=32).contains(&inputs.len()) { return Ok(None); }
    let mut pieces = Vec::with_capacity(inputs.len());
    for input in &inputs {
        let value = m.resolve(input);
        if crate::expr::types(&value) != Some(Types::BYTES) { return Ok(None); }
        pieces.push(value);
    }
    {
        let arena = m.expressions.borrow();
        if pieces.iter().all(|piece| arena.literal_bytes(piece).is_some()) { return Ok(None); }
    }
    if crate::reflection::core_extension_body(m, "SingletonClass:File", "join", implicit)?.is_none() {
        return Ok(None);
    }
    let mut path = pieces[0].clone();
    let mut checked = false;
    for (index, part) in pieces.iter().enumerate().skip(1) {
        // An incompatible pair raises before any later path component
        // is examined. Check NULs up to this pair before that exception.
        let guard = !crate::branch_facts::compatible_strings(m, &path, part);
        if guard {
            if !checked { check_path_bytes(m, &path)?; }
            check_path_bytes(m, part)?;
            check_concat(m, &path, part)?;
        }
        checked = guard;
        let mut arena = m.expressions.borrow_mut();
        let args = vec![path, part.clone()];
        path = if index + 1 == pieces.len() {
            arena.apply(PureOp::PathJoin, args, Types::BYTES)
        } else {
            // Prefixes are private. Keep their IDs stable when a guard
            // refines this call. Only the final String has Ruby identity.
            arena.intern(Expr::Apply { op: PureOp::PathJoin, args }, Types::BYTES)
        };
    }
    if checked { return crate::arrays::returning(m, path, destination); }
    let (test, error) = path_guard(m, &path);
    Ok(Some(Step::Checked {
        success_alias: None, test, result: path, failure: Completion::Raise(error), destination,
    }))
}

fn path_guard(m: &Machine, path: &Value) -> (Value, Value) {
    let mut arena = m.expressions.borrow_mut();
    let invalid = arena.apply(PureOp::Include, vec![path.clone(), Value::text("\0")], Types::BOOL);
    let test = arena.apply(PureOp::Not, vec![invalid], Types::BOOL);
    (test, Value::error_with_message("ArgumentError", Value::text("string contains null byte")))
}

fn check_path_bytes(m: &Machine, path: &Value) -> Result<(), Failure> {
    let (test, error) = path_guard(m, path);
    match crate::branch_facts::known(m, &test) {
        Some(true) => Ok(()),
        Some(false) => Err(Failure::Ruby(error)),
        None => Err(Failure::Refine(test)),
    }
}

pub(crate) fn checked(
    m: &mut Machine,
    values: Vec<Value>,
    separator: &Value,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    let mut pieces = separated(values, separator);
    // The reference accumulates into an empty UTF-8 String from left to right.
    pieces.insert(0, Value::text(""));
    let mut arena = m.expressions.borrow_mut();
    if compatible(&arena, &pieces).is_ok() {
        let value = if pieces.len() == 1 {
            arena.fresh_copy(pieces.pop().unwrap())
        } else {
            concatenate(&mut arena, pieces)
        };
        drop(arena);
        return crate::arrays::returning(m, value, destination);
    }
    let pieces = arena.intern(Expr::ArrayLiteral { items: pieces }, Types::ARRAY);
    let (encoding, test, failure) = encoding_guard(&mut arena, vec![pieces.clone()]);
    let result = arena.apply(PureOp::JoinWithEncoding, vec![pieces, encoding], Types::BYTES);
    Ok(Some(Step::Checked {
        success_alias: None, test, result, failure, destination,
    }))
}

pub(crate) fn checked_dense(
    m: &mut Machine, array: Value, separator: &Value, destination: usize,
) -> Result<Option<Step>, Failure> {
    let mut arena = m.expressions.borrow_mut();
    let (encoding, test, failure) = encoding_guard(&mut arena, vec![array.clone(), separator.clone()]);
    let result = arena.apply(PureOp::JoinWithEncoding, vec![array, encoding, separator.clone()], Types::BYTES);
    Ok(Some(Step::Checked { success_alias: None, test, result, failure, destination }))
}

pub(crate) fn checked_concat(
    arena: &mut Expressions, left: Value, right: Value, destination: usize,
) -> Step {
    let (test, failure) = concat_guard(arena, &left, &right);
    let result = arena.apply(PureOp::Concat, vec![left, right], Types::BYTES);
    Step::Checked { success_alias: None, test, result, failure, destination }
}

pub(crate) fn check_concat(m: &Machine, left: &Value, right: &Value) -> Result<(), Failure> {
    let (test, failure) = concat_guard(&mut m.expressions.borrow_mut(), left, right);
    match crate::branch_facts::known(m, &test) {
        Some(true) => Ok(()),
        Some(false) => match failure {
            Completion::Raise(error) => Err(Failure::Ruby(error)),
            _ => unreachable!("String encoding guard raises an exception"),
        },
        None => Err(Failure::Refine(test)),
    }
}

fn concat_guard(arena: &mut Expressions, left: &Value, right: &Value) -> (Value, Completion) {
    let encoding = arena.apply(PureOp::ConcatEncoding, vec![left.clone(), right.clone()], Types::INT);
    encoding_check(arena, encoding)
}

fn encoding_guard(arena: &mut Expressions, arguments: Vec<Value>) -> (Value, Value, Completion) {
    let encoding = arena.apply(PureOp::JoinEncoding, arguments, Types::INT);
    let (test, failure) = encoding_check(arena, encoding.clone());
    (encoding, test, failure)
}

fn encoding_check(arena: &mut Expressions, encoding: Value) -> (Value, Completion) {
    let test = arena.apply(
        PureOp::LessEqual, vec![encoding.clone(), Value::int(8)], Types::BOOL,
    );
    let message = arena.apply(PureOp::JoinEncodingError, vec![encoding.clone()], Types::BYTES);
    let failure = Completion::Raise(Value::error_with_message("Encoding::CompatibilityError", message));
    (test, failure)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::expr::Expr;

    #[test]
    fn join_accepts_one_string_with_a_runtime_encoding() {
        let mut arena = Expressions::default();
        let unknown = arena.fresh(
            Expr::Parameter {
                encoding: None,
                valid: false,
                pair: None,
                private_pair: false,
            },
            Types::BYTES,
        );
        let separator = Value::text(",");
        let copy = build(&mut arena, vec![unknown.clone()], &separator).unwrap();
        let Value::Dynamic { id, .. } = copy else {
            panic!("join must allocate a copy")
        };
        assert_eq!(
            arena.nodes[id.0 as usize],
            Expr::Copy {
                value: unknown.clone()
            }
        );
        assert!(build(
            &mut arena,
            vec![Value::text("prefix"), unknown.clone()],
            &separator
        )
        .is_ok());
        assert!(build(&mut arena, vec![unknown.clone(), unknown], &separator).is_err());
    }
}
