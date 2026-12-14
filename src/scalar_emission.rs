//! Lower cheap, stable scalar expressions directly in their consumer.
//! The operands still use their original lazy producers.
use crate::{
    expr::{self, Encoding, Expr, Expressions, PureOp, Types},
    ids::ExprId,
    value::Value,
};

#[derive(Clone, Debug)]
pub(crate) enum Scalar {
    Truth(Value),
    Not(Value),
    IsNil(Value),
    Equal(Value, Value),
    TypeTest(Value, u16),
    EncodingIs(Value, Encoding),
    Empty(Value),
    StringTest(Value, &'static str),
    Contains(Value, Value, u8),
    IntegerCompare(Value, Value, crate::wasm_commands::Code),
    Select { test: Value, yes: Value, no: Value },
}

#[chiburu_wasm_templates::lower]
impl Scalar {
    fn from_expr(expr: &Expr) -> Option<Self> {
        Some(match expr {
            Expr::Apply { op, args } => match (op, args.as_slice()) {
                (PureOp::Truth, [value]) => Self::Truth(value.clone()),
                (PureOp::Not, [value]) => Self::Not(value.clone()),
                (PureOp::IsNil, [value]) => Self::IsNil(value.clone()),
                (PureOp::Equal, [left, right])
                    if [left, right].into_iter().all(|value| {
                        expr::types(value).is_some_and(|ty| {
                            ty.subset(Types::NIL.union(Types::BOOL).union(Types::INT).union(Types::BYTES))
                        })
                    }) => Self::Equal(left.clone(), right.clone()),
                (PureOp::Empty, [value]) => Self::Empty(value.clone()),
                (PureOp::ValidEncoding, [value]) => Self::StringTest(value.clone(), "valid_string"),
                (PureOp::AsciiOnly, [value]) => Self::StringTest(value.clone(), "ascii"),
                (op @ (PureOp::StartsWith | PureOp::EndsWith | PureOp::Include), [a, b]) => {
                    let mode = match op { PureOp::StartsWith => 0, PureOp::EndsWith => 1, _ => 2 };
                    Self::Contains(a.clone(), b.clone(), mode)
                }
                (op @ (PureOp::Less | PureOp::LessEqual | PureOp::Greater | PureOp::GreaterEqual), [a, b]) => {
                    let comparison = match op {
                        PureOp::Less => "i64.lt_s", PureOp::LessEqual => "i64.le_s",
                        PureOp::Greater => "i64.gt_s", _ => "i64.ge_s",
                    };
                    Self::IntegerCompare(a.clone(), b.clone(), comparison)
                }
                _ => return None,
            },
            Expr::TypeTest { value, accepted } => Self::TypeTest(value.clone(), *accepted),
            Expr::EncodingIs { value, encoding } => Self::EncodingIs(value.clone(), *encoding),
            Expr::Select { test, yes, no } => Self::Select {
                test: test.as_ref().clone(),
                yes: yes.clone(),
                no: no.clone(),
            },
            _ => return None,
        })
    }
}

pub(crate) struct Plan {
    inline: Vec<u8>,
}

impl Plan {
    pub(crate) fn new(arena: &Expressions, parameters: &[Vec<u32>], observes_identity: bool) -> Self {
        // Bound duplicated code and recursion during emission at every use.
        const MAX_INLINE_COST: u8 = 5;
        let mut inline = Vec::with_capacity(arena.nodes.len());
        let mut stable = vec![None; arena.nodes.len()];
        let mut cached = |index: usize| {
            *stable[index].get_or_insert_with(|| {
                let node = &arena.nodes[index];
                let id = ExprId(index as u32);
                // Match the helpers that always re-read their operand.
                parameters[index].is_empty()
                    && !matches!(node, Expr::StringFrozen { .. } | Expr::CollectionFrozen { .. })
                    && !crate::predicate_values::reads_mutable_text(
                        arena, &Value::Dynamic { id, types: Types(0) },
                    )
            })
        };
        for (index, node) in arena.nodes.iter().enumerate() {
            let id = ExprId(index as u32);
            let mut cost = 0;
            if Scalar::from_expr(node).is_some()
                && !(observes_identity && arena.frozen_strings.contains(&id))
            {
                let memoized = cached(index);
                cost = 1;
                let mut all_stable = true;
                node.visit_inputs(|value| {
                    if let Value::Dynamic { id, .. } = value {
                        let input = id.0 as usize;
                        // A producer with parameters or a mutable-text read
                        // was already evaluated at each call. Preserve that
                        // same evaluation point when expanding the predicate.
                        all_stable &= input < index && (!memoized || cached(input));
                        cost += inline.get(input).copied().unwrap_or(0);
                    }
                });
                if !all_stable || cost > MAX_INLINE_COST {
                    cost = 0;
                }
            }
            inline.push(cost);
        }
        Self { inline }
    }

    pub(crate) fn get(&self, arena: &Expressions, id: ExprId) -> Option<Scalar> {
        (self.inline[id.0 as usize] != 0)
            .then(|| Scalar::from_expr(&arena.nodes[id.0 as usize]))
            .flatten()
    }
}
