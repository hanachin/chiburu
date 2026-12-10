//! Project the status read by Sinatra's response predicates.
use crate::{
    expr::{self, PureOp, Types},
    flow::{Flow, Record},
    ivar_getter::Reader,
    machine::{Call, Machine},
    opcode::Opcode::{self, *},
    value::Value,
};

#[derive(Clone, Debug)]
pub(crate) struct Classifier {
    informational: bool,
    drop: Option<(u64, Vec<i64>)>,
}

impl Classifier {
    pub(crate) fn prove(m: &mut Machine, call: &Call) -> Option<Self> {
        let mut lookup = |name| {
            let (id, closure, _) = m.world.lookup("Sinatra::Response", name, true, true, false, None).ok()??;
            closure.is_null().then_some(id)
        };
        let status = lookup("status")?;
        let Reader::Instance(field) = m.ivar_readers.get(&status).copied()? else { return None };
        if m.records.get(&status)?.symbols.get(field)? != "@status" {
            return None;
        }
        let entry = call.entry.as_deref()?;
        let informational = entry != "Sinatra::Response#drop_body?";
        let drop = entry != "Rack::Response::Helpers#informational?";
        let drop_id = if drop { Some(lookup("drop_body?")?) } else { None };
        let info_id = if informational { Some(lookup("informational?")?) } else { None };
        if entry == "Sinatra::Response#drop_content_info?" {
            let record = m.records.get(&call.rid)?;
            if !body(record, &["informational?", "drop_body?"], &[
                (Enter, &[0]), (SendSelfZero, &[2, 0]), (JumpIf, &[2, 3]),
                (SendSelfZero, &[2, 1]), (Return, &[2]),
            ]) || Flow::decode(record).targets.get(2) != Some(&Some(4)) {
                return None;
            }
        } else if Some(call.rid) != drop_id && Some(call.rid) != info_id {
            return None;
        }
        if let Some(id) = info_id {
            let record = m.records.get(&id)?;
            if !body(record, &["status", ">=", "<"], &[
                (Enter, &[0]), (SendSelfZero, &[2, 0]), (LoadI8, &[3, 100]),
                (Send, &[2, 1, 1]), (JumpNot, &[2, 10]), (SendSelfZero, &[2, 0]),
                (LoadI8, &[3, 200]), (Send, &[2, 2, 1]), (Return, &[2]),
            ]) || Flow::decode(record).targets.get(4) != Some(&Some(8)) {
                return None;
            }
            crate::dynamic::verify(m, "Integer", ">=", false).ok()?;
            crate::dynamic::verify(m, "Integer", "<", false).ok()?;
        }
        let drop = if let Some(id) = drop_id {
            let record = m.records.get(&id)?;
            if !body(record, &["DROP_BODY_RESPONSES", "status", "include?"], &[
                (Enter, &[0]), (GetConstant, &[2, 0]), (SendSelfZero, &[3, 1]),
                (Send, &[2, 2, 1]), (Return, &[2]),
            ]) {
                return None;
            }
            let Value::Saved(id) = m.world.resolve_constant(id, "DROP_BODY_RESPONSES", None).ok()? else {
                return None;
            };
            let array = m.world.objects.get(&id)?;
            if array["kind"] != "Array" || array["frozen"] != true
                || array.get("class").is_some_and(|class| class != "Array")
                || !array["singleton_class"].is_null()
            {
                return None;
            }
            let values = array["elements"].as_array()?;
            if values.len() > 16 { return None; }
            let values = values.iter().map(|value| {
                let value = m.world.decode(value).ok()?.small().ok()?;
                (crate::integer_limits::MINIMUM..=crate::integer_limits::MAXIMUM)
                    .contains(&i128::from(value)).then_some(value)
            }).collect::<Option<Vec<_>>>()?;
            crate::dynamic::verify(m, "Array", "include?", false).ok()?;
            if !values.is_empty() {
                crate::dynamic::verify(m, "Integer", "==", false).ok()?;
            }
            Some((id, values))
        } else {
            None
        };
        Some(Self { informational, drop })
    }

    pub(crate) fn evaluate(&self, m: &Machine, receiver: &Value) -> Option<Value> {
        if self.drop.as_ref().is_some_and(|(id, _)| {
            let saved = Value::Saved(*id);
            m.state.forbidden_saved_reads.contains(&saved)
                || m.state.world_ivars.contains_key(&saved)
                || m.resolve(&saved) != saved && !m.saved_unchanged(*id)
        }) {
            return None;
        }
        let classify = |status| self.informational && (100..200).contains(&status)
            || self.drop.as_ref().is_some_and(|(_, values)| values.contains(&status));
        let binding = m.ivar_binding(receiver, "@status").ok()?;
        if let Some((_, domain)) = crate::request_environment::shared(&binding) {
            return domain.finite_integer_predicate(classify).map(Value::Bool);
        }
        let status = crate::ivar_decimal::read(m, crate::instance_projection::slot_value(&binding).clone()).ok()?;
        let status = m.resolve(&status);
        if let Ok(status) = status.small() {
            return Some(Value::Bool(classify(status)));
        }
        if expr::types(&status) != Some(Types::INT) { return None; }
        let (status, _) = crate::instance_projection::integer_value(m, &status)?;
        let mut arena = m.expressions.borrow_mut();
        let mut compare = |op, integer| arena.apply(op, vec![status.clone(), Value::int(integer)], Types::BOOL);
        let info = self.informational.then(|| {
            (compare(PureOp::GreaterEqual, 100), compare(PureOp::Less, 200))
        });
        let tests: Vec<_> = self.drop.iter().flat_map(|(_, values)| values)
            .map(|value| compare(PureOp::Equal, *value)).collect();
        let mut drop = Value::Bool(false);
        for test in tests {
            drop = arena.select(test, Value::Bool(true), drop).ok()?;
        }
        if let Some((lower, upper)) = info {
            let info = arena.select(lower, upper, Value::Bool(false)).ok()?;
            return arena.select(info, Value::Bool(true), drop).ok();
        }
        Some(drop)
    }
}

fn body(record: &Record, symbols: &[&str], expected: &[(Opcode, &[i64])]) -> bool {
    record.nregs >= 4 && record.children.is_empty() && record.catch_handlers.is_empty()
        && record.symbols == symbols && record.instructions.len() == expected.len()
        && record.instructions.iter().zip(expected).all(|(actual, (op, args))| {
            actual.op == *op && actual.args.as_ref() == *args
                && actual.aot_jump_target.is_none() && actual.core_fixed.is_none()
                && actual.core_operation.is_none()
        })
}
