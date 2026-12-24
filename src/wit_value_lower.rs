//! Lower a checked WIT schema to a bounded, two-pass Wasm encoder.
//! Each encoder returns (logical width, packed width) or (-1, 0).
//! Only inline bytes advance the destination. No shared cursor survives
//! a failed encoding or a suspended Host call.
use crate::wasm_commands::Code;
use crate::host::Scalar;
use std::collections::HashMap;


pub(crate) fn aggregate(kind: &Scalar) -> bool {
    matches!(kind, Scalar::Record(_) | Scalar::Tuple(_) | Scalar::List(_) | Scalar::Option(_) | Scalar::JsonValue(_) | Scalar::JsonFixed(_))
}

#[derive(Default)]
pub(crate) struct Encoders {
    names: HashMap<(Scalar, bool), usize>,
}

#[chiburu_wasm_templates::lower]
impl Encoders {
    pub(crate) fn encode(&mut self, kind: &Scalar, proven_utf8: bool, functions: &mut Code) -> Result<usize, String> {
        let fail = "(return (i32.const -1)(i32.const 0))";
        // A proven JSON string is a leaf at any admitted depth.
        let key = match kind {
            Scalar::JsonValue(_) if proven_utf8 => (Scalar::JsonValue(0), true),
            _ => (kind.clone(), proven_utf8),
        };
        if let Some(&id) = self.names.get(&key) {
            return Ok(id);
        }
        let mut locals = Code::new();
        let body = match kind {
            Scalar::Integer { bytes, min, max, .. } => {
                let store = match bytes {
                    1 => "i64.store8",
                    4 => "i64.store32",
                    8 => "i64.store",
                    _ => return Err("WIT integer width".into()),
                };
                locals.push_str("(local $number i64)");
                format!(
                    "{}
                     (if (i32.lt_u (local.get $limit)(i32.const {bytes}))(then {fail}))
                     (local.set $number (i64.load offset=8 (local.get $value)))
                     (if (i32.or (i64.lt_s (local.get $number)(i64.const {min}))
                                 (i64.gt_s (local.get $number)(i64.const {max})))(then {fail}))
                     (if (local.get $p)(then ({store} (local.get $p)(local.get $number))))
                     (i32.const {bytes})(i32.const {bytes})",
                    require_tag(1)
                )
            }
            Scalar::Bool => format!(
                "{}
                 (if (i32.eqz (local.get $limit))(then {fail}))
                 (if (local.get $p)(then (i32.store8 (local.get $p)(call $truth (local.get $value)))))
                 (i32.const 1)(i32.const 1)",
                require_tag(2)
            ),
            Scalar::Bytes { .. } | Scalar::Utf8Bytes => {
                locals.push_str("(local $length i32)");
                let text = matches!(kind, Scalar::Bytes { utf8: true });
                let omitted = if text { "$host_text_omitted" } else { "$host_bytes_omitted" };
                let put = if text { "$put_host_text" } else { "$put_host_bytes" };
                // The sizing pass checks every leaf before allocation. The copy
                // pass sees the same arguments with no intervening Ruby code.
                let utf8 = if text && !proven_utf8 {
                    format!(
                        "(if (i32.eqz (local.get $p))(then
                            (if (i32.eqz (call $host_text_valid (local.get $value)))(then {fail}))))"
                    )
                } else {
                    Code::new()
                };
                format!(
                    "{}
                     (local.set $length (i32.load offset=4 (local.get $value)))
                     (if (i32.lt_u (local.get $limit)(i32.const 4))(then {fail}))
                     (if (i32.gt_u (local.get $length)(i32.sub (local.get $limit)(i32.const 4)))
                       (then {fail}))
                     {utf8}
                     (if (local.get $p)(then (drop (call {put} (local.get $p)(local.get $value)))))
                     (i32.add (local.get $length)(i32.const 4))(i32.add (i32.sub (local.get $length)(call {omitted} (local.get $value)))(i32.const 4))",
                    require_tag(3)
                )
            }
            Scalar::Option(inner) => {
                if matches!(**inner, Scalar::Option(_)) {
                    return Err("WIT nested options need distinct presence tags".into());
                }
                let child = self.encode(inner, false, functions)?;
                locals.push_str("(local $size i32)(local $part i32)(local $span i32)(local $packed i32)");
                format!(
                    "(if (i32.eqz (local.get $limit))(then {fail}))
                     (if (local.get $p)(then
                       (i32.store8 (local.get $p)(i32.ne (local.get $value)(i32.const 0)))))
                     (if (i32.eqz (local.get $value))(then (return (i32.const 1)(i32.const 1))))
                     (local.set $size (i32.const 1))(local.set $span (i32.const 1))
                     {}
                     (local.get $size)(local.get $span)",
                    field(child, "(local.get $value)")
                )
            }
            Scalar::List(inner) => {
                let child = self.encode(inner, false, functions)?;
                locals.push_str("(local $count i32)(local $index i32)(local $size i32)(local $part i32)(local $span i32)(local $packed i32)");
                format!(
                    "{}
                     (if (i32.lt_u (local.get $limit)(i32.const 4))(then {fail}))
                     (local.set $count (i32.load offset=4 (local.get $value)))
                     (if (i32.gt_u (local.get $count)(i32.const 4096))(then {fail}))
                     (local.set $value (call $array_dense (local.get $value)))
                     (if (local.get $p)(then (i32.store (local.get $p)(local.get $count))))
                     (local.set $size (i32.const 4))(local.set $span (i32.const 4))
                     (block $done (loop $items
                       (br_if $done (i32.ge_u (local.get $index)(local.get $count)))
                       {}
                       (local.set $index (i32.add (local.get $index)(i32.const 1)))
                       (br $items)))
                     (local.get $size)(local.get $span)",
                    require_tag(4),
                    field(child, "(call $array_item (local.get $value)(local.get $index))")
                )
            }
            Scalar::Record(_) | Scalar::Tuple(_) => {
                let (tag, fields): (_, Vec<_>) = match kind {
                    Scalar::Record(fields) => (5, fields.iter().map(|(_, kind)| kind).collect()),
                    Scalar::Tuple(fields) => (4, fields.iter().collect()),
                    _ => unreachable!(),
                };
                locals.push_str("(local $size i32)(local $part i32)(local $span i32)(local $packed i32)");
                let mut body = require_tag(tag);
                write!(
                    body,
                    "(if (i32.ne (i32.load offset=4 (local.get $value))(i32.const {}))(then {fail}))",
                    fields.len()
                )
                .unwrap();
                for (index, kind) in fields.into_iter().enumerate() {
                    let child = self.encode(kind, false, functions)?;
                    body.push_str(&field(
                        child, &format!("(call $array_item (local.get $value)(i32.const {index}))")
                    ));
                }
                body.push_str("(local.get $size)(local.get $span)");
                body
            }
            Scalar::JsonSymbolized => return Err("Symbolized JSON is a Host output".into()),
            Scalar::JsonValue(_) if proven_utf8 => {
                locals.push_str("(local $length i32)");
                format!(
                    "{}
                     (if (i32.lt_u (local.get $limit)(i32.const 5))(then {fail}))
                     (local.set $length (i32.load offset=4 (local.get $value)))
                     (if (i32.gt_u (local.get $length)(i32.sub (local.get $limit)(i32.const 5)))
                       (then {fail}))
                     (if (local.get $p)(then
                       (i32.store8 (local.get $p)(i32.const 5))
                       (drop (call $put_host_text (i32.add (local.get $p)(i32.const 1))(local.get $value)))))
                     (i32.add (local.get $length)(i32.const 5))
                     (i32.add (i32.sub (local.get $length)(call $host_text_omitted (local.get $value)))(i32.const 5))",
                    require_tag(3)
                )
            }
            Scalar::JsonValue(depth) => format!(
                "(call $write_json_value (local.get $value)(local.get $p)(local.get $limit)(i32.const {depth}))"
            ),
            Scalar::JsonFixed(bytes) => {
                let n = bytes.len();
                let stores = bytes.iter().enumerate().map(|(offset, byte)| {
                    format!("(i32.store8 offset={offset} (local.get $p)(i32.const {byte}))")
                }).collect::<Code>();
                format!("(if (i32.lt_u (local.get $limit)(i32.const {n}))(then {fail}))
                    (if (local.get $p)(then {stores}))(i32.const {n})(i32.const {n})")
            }
            Scalar::StringMap(_) => return Err("String-keyed maps are Host outputs".into()),
        };
        let id = self.names.len();
        self.names.insert(key, id);
        writeln!(
            functions,
            "(func $wit_value_{id} (param $value i32)(param $p i32)(param $limit i32)(result i32 i32)
             {locals}{body})"
        )
        .unwrap();
        Ok(id)
    }
}

#[chiburu_wasm_templates::lower]
fn require_tag(tag: u8) -> Code {
    let fail = "(return (i32.const -1)(i32.const 0))";
    format!(
        "(if (i32.eqz (local.get $value))(then {fail}))
         (if (i32.ne (i32.and (i32.load (local.get $value))(i32.const 255))(i32.const {tag}))
           (then {fail}))"
    )
}

#[chiburu_wasm_templates::lower]
fn field(child: usize, value: impl crate::wasm_commands::Argument) -> Code {
    let fail = "(return (i32.const -1)(i32.const 0))";
    format!(
        "(call $wit_value_{child} {value}
           (select (i32.add (local.get $p)(local.get $span))(i32.const 0)(local.get $p))
           (i32.sub (local.get $limit)(local.get $size)))
         (local.set $packed)(local.set $part)
         (if (i32.lt_s (local.get $part)(i32.const 0))(then {fail}))
         (local.set $size (i32.add (local.get $size)(local.get $part)))
         (local.set $span (i32.add (local.get $span)(local.get $packed)))"
    )
}
