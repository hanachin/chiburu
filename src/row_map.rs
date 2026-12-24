//! A wire record whose entries become a fresh Ruby string-keyed Hash.
//! Field names are for the JS writer. Wasm only needs physical order,
//! active alternatives, and the per-request bit for this operation.
use crate::expr::Types;
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RowMap {
    pub tag: Option<String>,
    pub payloads: Vec<Payload>,
    pub variants: Vec<Variant>,
    pub flag: u32,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Payload {
    pub kind: Kind,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind { S64, String, Bytes, Bool }

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Variant { Nil, Bool(bool), Field(usize) }

impl RowMap {
    pub(crate) fn parse(value: &serde_json::Value) -> Result<Self, String> {
        let map: Self = serde_json::from_value(value.clone()).map_err(|e| format!("invalid row map: {e}"))?;
        if !(1..=256).contains(&map.variants.len())
            || (map.tag.is_none() && map.variants.as_slice() != [Variant::Field(0)])
            || map.variants.iter().any(|v| matches!(v, Variant::Field(i) if *i >= map.payloads.len()))
            || (map.flag != 0 && (!map.flag.is_power_of_two() || map.flag == 1))
        {
            return Err("invalid row map variant or flag".into());
        }
        Ok(map)
    }

    pub(crate) fn value_types(&self) -> Types {
        // Even when all present values have one type, [] can miss.
        self.variants.iter().fold(Types::NIL, |types, variant| {
            types.union(match variant {
                Variant::Nil => Types::NIL,
                Variant::Bool(_) => Types::BOOL,
                Variant::Field(i) => match self.payloads[*i].kind {
                    Kind::S64 => Types::INT,
                    Kind::String | Kind::Bytes => Types::BYTES,
                    Kind::Bool => Types::BOOL,
                },
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn lookup_includes_misses_but_only_selected_payloads() {
        let mut layout = json!({
            "tag":"type", "payloads":[{"kind":"bool"},{"kind":"s64"},{"kind":"string"}],
            "variants":[1,null,1], "flag":4,
        });
        assert_eq!(RowMap::parse(&layout).unwrap().value_types(), Types::NIL.union(Types::INT));
        layout["variants"] = json!([false,2,true]);
        assert_eq!(RowMap::parse(&layout).unwrap().value_types(),
                   Types::NIL.union(Types::BOOL).union(Types::BYTES));
        layout["variants"] = json!([3]);
        assert!(RowMap::parse(&layout).is_err());
    }

    #[test]
    fn a_layout_uses_one_non_query_bit_or_public_wit() {
        for (flag, valid) in [(0u32,true), (1,false), (3,false), (4,true), (1<<31,true)] {
            let layout = json!({"tag":null,"payloads":[{"kind":"bytes"}],"variants":[0],"flag":flag});
            assert_eq!(RowMap::parse(&layout).is_ok(), valid);
        }
    }
}
