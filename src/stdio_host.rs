//! Admission and argument checks for the generated stdio.write facade.
use crate::{
    builtins::Failure,
    expr::{self, Expr, Types},
    machine::{Machine, Step},
    value::Value,
};

pub(crate) const MAX_WRITE_BYTES: i64 = 1_048_572;

pub(crate) fn check(
    m: &mut Machine,
    owner: &str,
    args: &[Value],
    block: &Value,
) -> Result<Option<Step>, Failure> {
    let Some(contracts) = &mut m.contracts else {
        return Ok(None);
    };
    if contracts
        .source_method(&mut m.world, owner, "write")
        .is_err()
    {
        // An ordinary Ruby override follows the normal source method path.
        return Ok(None);
    }
    let [value] = args else {
        return Err("stdio write requires one String and no block".into());
    };
    if *block != Value::Nil {
        return Err("stdio write requires one String and no block".into());
    }
    if m.world
        .decode(&m.world.classes["Object"]["constants"]["Host"])?
        != Value::Class("Host".into())
        || m.world
            .decode(&m.world.classes["Host"]["constants"]["Stdio"])?
            != Value::Class("Host::Stdio".into())
    {
        return Err("stdio Host constant binding changed".into());
    }
    if m.world
        .lookup(owner, "__wit_write", true, true, false, None)?
        .is_some()
    {
        return Err("typed stdio primitive overridden".into());
    }
    match expr::types(value) {
        Some(Types::BYTES) => return Ok(None),
        Some(types) if types.contains(Types::BYTES) => {
            let test = m.expressions.borrow_mut().intern(
                Expr::TypeTest {
                    value: value.clone(),
                    accepted: 8,
                },
                Types::BOOL,
            );
            return Ok(Some(Step::Refine {
                value: test,
                nil_test: false,
            }));
        }
        None => {
            if matches!(
                value,
                Value::Pointer { .. }
                    | Value::Record(..)
                    | Value::Sequence(_)
                    | Value::Transfer { .. }
            ) {
                return Err("stdio write needs a represented String or known non-String".into());
            }
            let class = m.world.owner(value, &m.state)?;
            if m.world
                .ancestors(&class)?
                .iter()
                .any(|owner| owner == "String")
            {
                return Err("stdio write needs represented String bytes".into());
            }
        }
        Some(_) => {}
    }
    Err(Failure::Ruby(Value::error("TypeError")))
}
