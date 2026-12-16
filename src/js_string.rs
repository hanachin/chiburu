//! Instance-local JS text storage for native AOT Host results.
use crate::wasm_commands::Code;
use crate::host::Scalar;

pub(crate) fn contains_text(kind: &Scalar) -> bool {
    match kind {
        Scalar::Bytes { utf8: true } | Scalar::D1Row | Scalar::JsonValue(_) | Scalar::JsonSymbolized => true,
        Scalar::List(item) | Scalar::Option(item) => contains_text(item),
        Scalar::Record(fields) => fields.iter().any(|(_, field)| contains_text(field)),
        Scalar::Tuple(fields) => fields.iter().any(contains_text),
        _ => false,
    }
}

#[chiburu_wasm_templates::lower]
pub(crate) fn imports() -> Code {
    r#"
(import "chiburu:text/v2" "size" (func $js_size (param i32)(result i32)))
(import "chiburu:text/v2" "write" (func $js_write (param i32 i32 i32)))
(import "chiburu:text/v2" "response-body" (func $js_response_body (param i32 i32)(result i32)))
(import "chiburu:text/v2" "characters" (func $js_chars (param i32)(result i32)))
(import "chiburu:text/v2" "decode-ref" (func $js_decode_ref (param i32 i32)(result externref)))
(import "chiburu:text/v2" "borrow-ref" (func $js_get (param i32)(result externref)))
(import "chiburu:text/v2" "spill-ref" (func $js_spill (param externref i32)(result i32)))
(import "chiburu:text/v2" "response-ref" (func $js_response_ref (param externref i32)(result i32)))
(import "wasm:js-string" "equals" (func $bi_equals (param externref externref)(result i32)))
(import "wasm:js-string" "test" (func $bi_test (param externref)(result i32)))
(import "wasm:js-string" "concat" (func $bi_concat (param externref externref)(result (ref extern))))
(import "wasm:js-string" "length" (func $bi_length (param externref)(result i32)))
(import "wasm:js-string" "charCodeAt" (func $bi_unit (param externref i32)(result i32)))
(import "wasm:js-string" "codePointAt" (func $bi_point (param externref i32)(result i32)))
(import "wasm:js-string" "substring" (func $bi_substring (param externref i32 i32)(result (ref extern))))
"#
}

#[chiburu_wasm_templates::lower]
pub(crate) fn decode_import() -> Code { r#"
(import "chiburu:text/v2" "decode" (func $js_decode (param i32 i32)(result i32)))
"# }

// A JS serializer must decode inline bytes to quote them. Perform that
// conversion only in the copy pass, once the entire tree fits. Reserve
// the original width and reject invalid text before any provider runs.
#[chiburu_wasm_templates::lower]
pub(crate) fn json_writer(js_decode: bool) -> Code {
    let text = if js_decode { r#"
   (if (local.get $p)(then
    (local.set $item (call $js_id (local.get $v)))
    (if (i32.eqz (local.get $item))(then
     (local.set $item (call $js_decode (call $js_operand (local.get $v))(local.get $count)))
     (br_if $bad (i32.eqz (local.get $item)))))
    (i32.store offset=1 (local.get $p)(i32.or (local.get $item)(i32.const 0x80000000)))))"# }
    else { r#"
   (if (local.get $p)
    (then (drop (call $put_host_text (i32.add (local.get $p)(i32.const 1))(local.get $v))))
    (else (br_if $bad (i32.eqz (call $host_text_valid (local.get $v))))))"# };
    include_str!("json_value.wat").replace(";; JSON_WRITE_TEXT", text)
}

// Convert an unproven byte span just once, before invoking the service.
// A temporary header keeps the original Ruby string and its aliases intact.
#[chiburu_wasm_templates::lower]
pub(crate) fn prepare_text() -> Code { r#"
(func $prepare_host_text (param $s i32)(result i32)(local $id i32)(local $n i32)
 (if (call $js_id (local.get $s))(then (return (local.get $s))))
 (local.set $n (i32.load offset=4 (local.get $s)))
 (local.set $id (call $js_decode (call $js_operand (local.get $s))(local.get $n)))
 (if (i32.eqz (local.get $id))(then (return (i32.const 0))))
 (call $js_header (local.get $id)(local.get $n)(i32.const 3)))
"# }

#[chiburu_wasm_templates::lower]
pub(crate) fn runtime(view_pool: bool, literal_end: usize) -> Code {
    let mut runtime = include_str!("js_string.wat")
        .replace(";; LITERAL_END", &format!("(i32.const {literal_end})"));
    runtime.push_str(include_str!("js_string_builtins.wat"));
    if view_pool {
        runtime.replace(";; JS_HEADER_SLOT", "(br_if $ready (local.tee $p (call $string_view_slot)))")
    } else {
        runtime
    }
}
#[chiburu_wasm_templates::lower]
pub(crate) fn substitution_import() -> crate::wasm_commands::Code { r#"
(import "chiburu:text/v2" "substitute-ascii" (func $js_substitute_ascii (param i32 i32)(result i32 i32 i32)))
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
  (i32.store (i32.sub (local.get $target)(i32.const 4))(i32.load (i32.sub (local.get $source)(i32.const 4))))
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
        .replace(";; JS_ASCII", "(if (local.tee $p (call $js_id (local.get $s)))(then
          (return (i32.shr_u (local.get $p)(i32.const 30)))))")
        .replace(";; JS_RETAG", "(if (call $js_id (local.get $v))(then (return
          (call $js_copy (local.get $v)
            (i32.or (i32.const 3)(i32.shl (local.get $encoding)(i32.const 8)))))))")
        .replace(";; JS_COPY", "(if (call $js_id (local.get $v))(then (return
          (call $js_copy (local.get $v)(i32.load16_u (local.get $v))))))")
        .replace(";; JS_CHARACTERS", "(if (local.tee $count (call $js_id (local.get $s)))(then
          (if (i32.and (i32.lt_u (local.get $count)(i32.const 0x40000000))
                       (i32.eq (i32.load16_u (local.get $s))(i32.const 3)))
            (then (return (call $js_chars (local.get $count)))))
          (return (i32.load offset=4 (local.get $s)))))")
        .replace(";; JS_SLICE", "(if (i32.eq (i32.load16_u (local.get $s))(i32.const 3))(then
          (if (local.tee $out (call $js_id (local.get $s)))(then
            (local.set $out (call $js_slice (local.get $out)(local.get $first)(local.get $count)(local.get $single)))
            (if (i32.eqz (local.get $out))(then (return (i32.const 0))))
            (return (call $js_header (local.get $out)(call $js_result_size (local.get $out))(i32.const 3)))))))")
        .replace(";; JS_EQUAL", "(if (i32.or (call $js_only (local.get $a))(call $js_only (local.get $b)))
          (then (return (call $js_compare (local.get $a)(local.get $b)))))")
        .replace(";; JS_CONCAT", "(if (local.tee $p (call $js_join (local.get $a)(local.get $b)))
          (then (return (call $js_header (local.get $p)(i32.add (local.get $na)(local.get $nb))(i32.const 3)))))")
}

#[chiburu_wasm_templates::lower]
pub(crate) fn request_fields(fixed: bool) -> Code {
    // Do not double the 8192-entry hash table for an open contract.
    let source = include_str!("js_request_fields.wat");
    if fixed {
        source.replace(";; STORE_REQUEST_WIDTH", "(i32.store offset=4 (local.get $cell)(local.get $width))")
            .replace(";; REQUEST_WIDTH", "(i32.load offset=4 (local.get $cell))")
    } else {
        source.replace(";; REQUEST_WIDTH", "(call $js_size (local.get $id))")
    }
}
