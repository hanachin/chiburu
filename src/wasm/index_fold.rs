//! Keep the accumulator and iterator position unboxed when an update
//! depends on the current position or a subscript of the same snapshot.
//! Only comparisons with loop-invariant positions are lifted to the preheader.
use super::{Code, Emitter, Expr, ExprId, Expressions, PureOp, R, Types, Value};

#[derive(Clone, Copy)]
pub(super) struct Scan {
    pub history: ExprId,
    pub packed: bool,
    pub widths: bool,
}

struct Update<'a> {
    arena: &'a Expressions,
    parameters: &'a [Vec<u32>],
    array: ExprId,
    item: ExprId,
    accumulator: ExprId,
    scan: Option<Scan>,
    targets: Vec<Value>,
    budget: usize,
}

#[chiburu_wasm_templates::lower]
impl<'a> Update<'a> {
    fn node(&self, value: &Value) -> Option<&'a Expr> {
        let Value::Dynamic { id, .. } = value else { return None };
        self.arena.nodes.get(id.0 as usize)
    }

    fn item_at(&mut self, value: &Value) -> Option<Code> {
        self.budget = self.budget.checked_sub(1)?;
        let value = match self.node(value)? {
            Expr::Encoded { value, request_input: false, .. } => value,
            _ => value,
        };
        if matches!(value, Value::Dynamic { id, .. } if *id == self.item) {
            let p = self.item.0;
            return Some(format!("(local.get $p{p})"));
        }
        let Expr::Apply { op: PureOp::ArrayAt, args } = self.node(value)? else { return None };
        let array = if matches!(args[0], Value::Dynamic { id, .. } if id == self.array) {
            // The loop already loaded rows[i]. Offsets and arbitrary signed
            // indices still use the Array subscript with Ruby bounds checks.
            if matches!(self.node(&args[1]), Some(Expr::IterationIndex { parameter, array })
                if *parameter == self.item && *array == self.array)
            {
                let p = self.item.0;
                return Some(format!("(local.get $p{p})"));
            }
            format!("(local.get $array)")
        } else {
            if self.scan.is_some_and(|s| s.widths) { return None; }
            // A layout with several columns stores a row array at each position.
            self.item_at(&args[0])?
        };
        let index = self.integer(&args[1])?;
        Some(format!("(call $array_at {array} {index})"))
    }

    fn test(&mut self, test: &Value) -> Option<Code> {
        let Expr::Apply { op, args } = self.node(test)? else { return None };
        match (op, args.as_slice()) {
            (PureOp::Not, [v]) => Some(format!("(i32.eqz {})", self.test(v)?)),
            (PureOp::IsNil, [v]) => Some(format!("(i32.eqz {})", self.item_at(v)?)),
            (PureOp::Less | PureOp::LessEqual | PureOp::Greater | PureOp::GreaterEqual, [a, b]) => {
                let (a, b) = (self.integer(a)?, self.integer(b)?);
                Some(match op {
                    PureOp::Less => format!("(i64.lt_s {a} {b})"),
                    PureOp::LessEqual => format!("(i64.le_s {a} {b})"),
                    PureOp::Greater => format!("(i64.gt_s {a} {b})"),
                    _ => format!("(i64.ge_s {a} {b})"),
                })
            }
            (PureOp::Equal, [left, right]) => {
                let cursor = matches!(self.node(left), Some(Expr::IterationIndex { .. }));
                let left = self.integer(left)?;
                let right = match right {
                    Value::Dynamic { id, types: Types::INT } if cursor && self.parameters[id.0 as usize].is_empty() => {
                        let slot = self.targets.iter().position(|t| t == right).unwrap_or_else(|| {
                            self.targets.push(right.clone());
                            self.targets.len() - 1
                        });
                        format!("(local.get $position{slot})")
                    }
                    _ => self.integer(right)?,
                };
                Some(format!("(i64.eq {left} {right})"))
            }
            _ => None,
        }
    }

    fn integer(&mut self, value: &Value) -> Option<Code> {
        self.budget = self.budget.checked_sub(1)?;
        if let Ok(n) = value.small() { return Some(format!("(i64.const {n})")); }
        let Value::Dynamic { id, types: Types::INT } = value else { return None };
        if *id == self.accumulator {
            let a = id.0;
            return Some(format!("(local.get $p{a})"));
        }
        match self.node(value)? {
            Expr::IterationIndex { parameter, array } if *parameter == self.item && *array == self.array =>
                Some(format!("(i64.extend_i32_u (local.get $i))")),
            Expr::Select { test, yes, no } => {
                let test = self.test(test)?;
                let (yes, no) = (self.integer(yes)?, self.integer(no)?);
                Some(format!("(if (result i64) {test}(then {yes})(else {no}))"))
            }
            Expr::Apply { op: PureOp::BoundedInteger { .. }, args } => self.integer(&args[0]),
            Expr::ScanRead { history: Value::Dynamic { id, .. }, position, .. } => {
                let Scan { history: slot, packed, .. } = self.scan?;
                if slot != *id { return None; }
                let h = id.0;
                let position = self.integer(position)?;
                let result = super::scan::read(&format!("(local.get $p{h})"), &position, packed);
                Some(if packed { result } else { format!("(i64.load offset=8 {result})") })
            }
            Expr::Parameter { .. } | Expr::Apply { op: PureOp::ArrayAt, .. } => {
                if self.scan.is_some_and(|s| s.widths) { return None; }
                let item = self.item_at(value)?;
                Some(format!("(i64.load offset=8 {item})"))
            }
            Expr::Apply { op: PureOp::ByteSize, args } => {
                if matches!(args[0], Value::Dynamic { id, .. } if id == self.array) {
                    return Some(format!("(i64.extend_i32_u (local.get $n))"));
                }
                // A request field used as an offset is constant throughout
                // this scan. Keep its byte length outside the inner loop.
                if self.scan.is_some() && matches!(self.node(&args[0]), Some(
                    Expr::Encoded { request_input: true, .. } | Expr::Field(_)))
                    && self.parameters[id.0 as usize].is_empty()
                {
                    let slot = self.targets.iter().position(|t| t == value).unwrap_or_else(|| {
                        self.targets.push(value.clone());
                        self.targets.len() - 1
                    });
                    return Some(format!("(local.get $position{slot})"));
                }
                let item = self.item_at(&args[0])?;
                // In a private split column 1 means an empty string. The
                // IsNil test above still sees zero for an absent element.
                if self.scan.is_some_and(|s| s.widths) {
                    Some(format!("(i64.extend_i32_u (i32.sub {item}(i32.const 1)))"))
                } else {
                    Some(format!("(i64.extend_i32_u (i32.load offset=4 {item}))"))
                }
            }
            Expr::Apply { op: op @ (PureOp::Add | PureOp::Subtract), args } => {
                let (low, high) = self.arena.integer_interval(value, 128)?;
                if i64::try_from(low).is_err() || i64::try_from(high).is_err() { return None; }
                let (a, b) = (self.integer(&args[0])?, self.integer(&args[1])?);
                Some(if *op == PureOp::Add { format!("(i64.add {a} {b})") }
                    else { format!("(i64.sub {a} {b})") })
            }
            _ => None,
        }
    }
}

#[chiburu_wasm_templates::lower]
impl Emitter<'_> {
    pub(super) fn indexed_update(&mut self, array: &Value, parameter: ExprId, accumulator: ExprId,
        scan: Option<Scan>, body: &Value, locals: &mut Code, init: &mut Code) -> R<Option<Code>>
    {
        let Value::Dynamic { id: array, .. } = *array else { return Ok(None) };
        let (body, targets) = {
            let arena = self.expressions();
            // A window can include several bounds checks and signed index
            // normalizations. Limit expanded code size even for a shared DAG.
            let budget = if scan.is_some() { 512 } else { 128 };
            let mut update = Update { arena: &arena, parameters: &self.parameters, array,
                item: parameter, accumulator, scan, targets: vec![], budget };
            let Some(code) = update.integer(body) else { return Ok(None) };
            (code, update.targets)
        };
        for (slot, target) in targets.iter().enumerate() {
            let rhs = self.integer_operand(target)?;
            locals.push_str(&format!("(local $position{slot} i64)"));
            init.push_str(&format!("(local.set $position{slot} {rhs})"));
        }
        Ok(Some(body))
    }
}
