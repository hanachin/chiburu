//! Instance-local JS text storage for native AOT Host results.
use crate::wasm_commands::Code;
use crate::host::Scalar;

pub(crate) fn contains_text(kind: &Scalar) -> bool {
    match kind {
        Scalar::Bytes { utf8: true } | Scalar::D1Row => true,
        Scalar::List(item) | Scalar::Option(item) => contains_text(item),
        Scalar::Record(fields) => fields.iter().any(|(_, field)| contains_text(field)),
        Scalar::Tuple(fields) => fields.iter().any(contains_text),
        _ => false,
    }
}

#[chiburu_wasm_templates::lower]
pub(crate) fn imports() -> crate::wasm_commands::Code { r#"
(import "chiburu:text/v1" "size" (func $js_size (param i32)(result i32)))
(import "chiburu:text/v1" "write" (func $js_write (param i32 i32 i32)))
(import "chiburu:text/v1" "characters" (func $js_chars (param i32)(result i32)))
(import "chiburu:text/v1" "equal" (func $js_equal (param i32 i32)(result i32)))
(import "chiburu:text/v1" "trim-unchanged" (func $js_trim_unchanged (param i32 i32)(result i32)))
(import "chiburu:text/v1" "equal-bytes" (func $js_equal_bytes (param i32 i32 i32)(result i32)))
(import "chiburu:text/v1" "concat-bytes" (func $js_concat_bytes (param i32 i32 i32 i32)(result i32)))
(import "chiburu:text/v1" "slice" (func $js_slice (param i32 i64 i64 i32)(result i32)))
(import "chiburu:text/v1" "concat" (func $js_concat (param i32 i32)(result i32)))
"# }
#[chiburu_wasm_templates::lower]
pub(crate) fn runtime() -> crate::wasm_commands::Code { include_str!("js_string.wat") }
#[chiburu_wasm_templates::lower]
pub(crate) fn substitution_import() -> crate::wasm_commands::Code { r#"
(import "chiburu:text/v1" "substitute-ascii" (func $js_substitute_ascii (param i32 i32)(result i32 i32 i32)))
"# }
#[chiburu_wasm_templates::lower]
pub(crate) fn substitute() -> crate::wasm_commands::Code { r#"
 (if (local.get $ascii)(then
  (if (local.tee $out (call $js_id (local.get $s)))(then
   (call $js_substitute_ascii (local.get $out)(local.get $table))
   (local.set $width)(local.set $last)(local.set $out)
   (return (call $byte_substitution_result
    (if (result i32) (i32.lt_s (local.get $last)(i32.const 0))
     (then (local.get $s))
     (else (call $js_header (local.get $out)(local.get $width)(i32.load16_u (local.get $s)))))
    (local.get $last)))))))"# }
#[chiburu_wasm_templates::lower]
pub(crate) fn replace() -> crate::wasm_commands::Code { r#"
 (if (call $js_id (local.get $source))(then
  (i32.store (i32.sub (local.get $target)(i32.const 4))(i32.const 0x40000000))
  (i32.store offset=4 (local.get $target)(i32.load offset=4 (local.get $source)))
  (i32.store offset=8 (local.get $target)(i32.load offset=8 (local.get $source)))
  (return)))"# }

#[chiburu_wasm_templates::lower]
pub(crate) fn reader(enabled: bool) -> Code {
    let reference = if enabled { r#"
 (local.set $word (i32.load (local.get $cursor)))
 (if (i32.lt_s (local.get $word)(i32.const 0))(then
  (local.set $p (i32.and (local.get $word)(i32.const 0x7fffffff)))
  (local.set $n (call $js_size (local.get $p)))
  (if (i32.gt_u (local.get $n)(i32.const 1048576))
    (then (return (i32.const 0)(local.get $cursor)(i32.const 0))))
  (return (call $js_header (local.get $p)(local.get $n)(i32.const 3))
    (i32.add (local.get $cursor)(i32.const 4))(i32.const 1))))"# } else { Code::new() };
    include_str!("host_text_read.wat").replace(";; JS_STRING_REFERENCE", reference)
}

#[chiburu_wasm_templates::lower]
pub(crate) fn scalar_runtime(source: &Code) -> Code {
    source
        .replace(";; JS_ASCII", "(if (call $js_id (local.get $s))(then (return
          (i32.eq (i32.load offset=4 (local.get $s))(call $js_chars (call $js_id (local.get $s)))))))")
        .replace(";; JS_RETAG", "(if (call $js_id (local.get $v))(then (return
          (call $js_header (call $js_id (local.get $v))(i32.load offset=4 (local.get $v))
            (i32.or (i32.const 3)(i32.shl (local.get $encoding)(i32.const 8)))))))")
        .replace(";; JS_COPY", "(if (call $js_id (local.get $v))(then (return
          (call $js_header (call $js_id (local.get $v))(i32.load offset=4 (local.get $v))(i32.load16_u (local.get $v))))))")
        .replace(";; JS_CHARACTERS", "(if (call $js_id (local.get $s))(then
          (if (i32.eq (i32.load16_u (local.get $s))(i32.const 3))
            (then (return (call $js_chars (call $js_id (local.get $s))))))
          (return (i32.load offset=4 (local.get $s)))))")
        .replace(";; JS_VALID_UTF8", "(if (call $js_id (local.get $s))(then (return (i32.const 1))))")
        .replace(";; JS_SLICE", "(if (i32.eq (i32.load16_u (local.get $s))(i32.const 3))(then
          (if (local.tee $out (call $js_id (local.get $s)))(then
            (local.set $out (call $js_slice (local.get $out)(local.get $first)(local.get $count)(local.get $single)))
            (if (i32.eqz (local.get $out))(then (return (i32.const 0))))
            (return (call $js_header (local.get $out)(call $js_size (local.get $out))(i32.const 3)))))))")
        .replace(";; JS_EQUAL", "(if (i32.or (call $js_id (local.get $a))(call $js_id (local.get $b)))
          (then (return (call $js_compare (local.get $a)(local.get $b)))))")
        .replace(";; JS_CONCAT", "(if (local.tee $p (call $js_join (local.get $a)(local.get $b)))
          (then (return (call $js_header (local.get $p)(i32.add (local.get $na)(local.get $nb))(i32.const 3)))))")
}
