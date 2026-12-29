//! Request-local JS text storage for native AOT Host results.
//! The field intrinsics survive optimization as calls. Request GC lowering
//! replaces them with typed accesses and keeps the standard builtin ABI.
use crate::host::Scalar;
use crate::wasm_commands::Code;
use crate::wasm_compact::request_gc_enabled;

pub(crate) fn contains_text(kind: &Scalar) -> bool {
    match kind {
        Scalar::Utf8Bytes => request_gc_enabled(),
        Scalar::Bytes { utf8: true } | Scalar::StringMap(_) | Scalar::JsonValue(_) | Scalar::JsonSymbolized => true,
        Scalar::List(item) | Scalar::Option(item) => contains_text(item),
        Scalar::Record(fields) => fields.iter().any(|(_, field)| contains_text(field)),
        Scalar::Tuple(fields) => fields.iter().any(contains_text),
        _ => false,
    }
}

#[chiburu_wasm_templates::lower]
pub(crate) fn imports(response: bool) -> Code {
    let mut imports = if request_gc_enabled() {
        r#"
(import "chiburu:field/v1" "put" (func $field_put (param i32 externref i32 i32)))
(import "chiburu:field/v1" "copy" (func $field_copy (param i32 i32)))
(import "chiburu:field/v1" "characters" (func $field_chars (param i32)(result i32)))
(import "chiburu:field/v1" "get" (func $field_get (param i32)(result externref)))
(import "chiburu:field/v1" "width" (func $field_width (param i32)(result i32)))
(import "chiburu:bridge/v1" "write" (func $write_ref (param externref i32 i32)))
(import "chiburu:bridge/v1" "trim-ref" (func $trim_ref (param i32 i32 externref)(result externref)))
(import "chiburu:bridge/v1" "measure" (func $measure_ref (param externref)(result i32)))
(import "chiburu:bridge/v1" "decode-ref" (func $js_decode_ref (param i32 i32)(result externref)))
"#
    } else {
        r#"
(import "chiburu:text/v2" "trim-ref" (func $trim_ref (param i32 i32 externref)(result externref)))
(import "chiburu:text/v2" "size" (func $js_size (param i32)(result i32)))
(import "chiburu:text/v2" "write" (func $js_write (param i32 i32 i32)))
(import "chiburu:text/v2" "response-body" (func $js_response_body (param i32 i32)(result i32)))
(import "chiburu:text/v2" "characters" (func $js_chars (param i32)(result i32)))
(import "chiburu:text/v2" "decode-ref" (func $js_decode_ref (param i32 i32)(result externref)))
(import "chiburu:text/v2" "borrow-ref" (func $js_get (param i32)(result externref)))
(import "chiburu:text/v2" "spill-ref" (func $js_spill (param externref i32)(result i32)))
(import "chiburu:text/v2" "response-ref" (func $js_response_ref (param externref i32)(result i32)))
"#
    };
    if response && request_gc_enabled() {
        imports.push_str(r#"(import "chiburu:bridge/v1" "offer" (func $offer_ref (param externref i32 i32)(result i32)))"#);
    }
    imports.push_str(
        r#"
(import "wasm:js-string" "equals" (func $bi_equals (param externref externref)(result i32)))
(import "wasm:js-string" "test" (func $bi_test (param externref)(result i32)))
(import "wasm:js-string" "concat" (func $bi_concat (param externref externref)(result (ref extern))))
(import "wasm:js-string" "length" (func $bi_length (param externref)(result i32)))
(import "wasm:js-string" "charCodeAt" (func $bi_unit (param externref i32)(result i32)))
(import "wasm:js-string" "codePointAt" (func $bi_point (param externref i32)(result i32)))
(import "wasm:js-string" "substring" (func $bi_substring (param externref i32 i32)(result (ref extern))))
"#,
    );
    imports
}

#[chiburu_wasm_templates::lower]
pub(crate) fn decode_import() -> Code {
    r#"
(import "chiburu:text/v2" "decode" (func $js_decode (param i32 i32)(result i32)))
"#
}

// A JS serializer must decode inline bytes to quote them. Perform that
// conversion only in the copy pass, once the entire tree fits. Both
// passes use the same rule to distinguish references from inline bytes.
#[chiburu_wasm_templates::lower]
pub(crate) fn json_writer(js_decode: bool) -> Code {
    let text = if js_decode && request_gc_enabled() {
        r#"
   (if (i32.or (call $js_id (local.get $v))(i32.gt_u (local.get $count)(i32.const 16)))(then
    (if (local.get $p)(then
     (br_if $bad (i32.eqz (call $js_send_json
      (i32.add (local.get $p)(i32.const 1))(local.get $v)(local.get $count))))))
    (return (i32.add (local.get $count)(i32.const 5))(i32.const 5))))
   (if (local.get $p)(then
    (br_if $bad (i32.eqz (call $host_text_valid (local.get $v))))
    (drop (call $put_string (i32.add (local.get $p)(i32.const 1))(local.get $v)))))"#
    } else if js_decode {
        r#"
   (if (local.get $p)(then
    (local.set $item (call $js_id (local.get $v)))
    (if (i32.eqz (local.get $item))(then
     (local.set $item (call $js_decode (call $js_operand (local.get $v))(local.get $count)))
     (br_if $bad (i32.eqz (local.get $item)))))
    (i32.store offset=1 (local.get $p)(i32.or (local.get $item)(i32.const 0x80000000)))))"#
    } else {
        r#"
   (if (local.get $p)
    (then (drop (call $put_host_text (i32.add (local.get $p)(i32.const 1))(local.get $v))))
    (else (br_if $bad (i32.eqz (call $host_text_valid (local.get $v))))))"#
    };
    include_str!("json_value.wat").replace(";; JSON_WRITE_TEXT", text)
}

// Convert an unproven byte span just once, before invoking the service.
// A temporary header keeps the original Ruby string and its aliases intact.
#[chiburu_wasm_templates::lower]
pub(crate) fn prepare_text() -> Code {
    r#"
(func $prepare_host_text (param $s i32)(result i32)(local $id i32)(local $n i32)
 (if (call $js_id (local.get $s))(then (return (local.get $s))))
 (local.set $n (i32.load offset=4 (local.get $s)))
 (local.set $id (call $js_decode (call $js_operand (local.get $s))(local.get $n)))
 (if (i32.eqz (local.get $id))(then (return (i32.const 0))))
 (call $js_result (local.get $id)(local.get $n)(i32.const 3)))
"#
}

#[chiburu_wasm_templates::lower]
pub(crate) fn runtime(view_pool: bool, literal_end: usize, response: bool) -> Code {
    let mut runtime =
        include_str!("js_string.wat").replace(";; LITERAL_END", &format!("(i32.const {literal_end})"));
    if request_gc_enabled() {
        runtime = runtime
            .replace(";; JS_OWNER", "(i32.or (local.get $s)(i32.load offset=8 (local.get $s)))")
            .replace(
                ";; JS_SEND",
                "(call $js_send (local.get $p)(local.get $id)(i32.load offset=4 (local.get $s)))
                 (return (i32.add (local.get $p)(i32.const 4)))",
            );
        runtime.push_str(include_str!("js_string_gc.wat"));
        if response {
            runtime.push_str(r#"
(func $js_response_body (param $s i32)(param $cursor i32)(result i32)
 (call $offer_ref (call $js_get (local.get $s))(call $js_size (local.get $s))(local.get $cursor)))
(func $js_response_ref (param $text externref)(param $n i32)(result i32)
 (call $offer_ref (local.get $text)(local.get $n)(i32.const 0)))
"#);
        }
        runtime.push_str(
            "(func $js_field (param $p i32)(param $word i32)(result i32)(local.get $p))
          (func $js_result (param $s i32)(param $n i32)(param $tag i32)(result i32)(local.get $s))",
        );
    } else {
        runtime = runtime.replace(";; JS_OWNER", "(i32.load offset=8 (local.get $s))").replace(
            ";; JS_SEND",
            "(i32.store (local.get $p)(i32.or (local.get $id)(i32.const 0x80000000)))
             (return (i32.add (i32.add (local.get $p)(i32.const 4))(i32.load offset=4 (local.get $s))))",
        );
        runtime.push_str(
            "(func $js_field (param $p i32)(param $word i32)(result i32)
          (i32.and (local.get $word)(i32.const 0x7fffffff)))
          (func $js_header (param $id i32)(param $n i32)(param $tag i32)(result i32)(local $p i32)
            (local.set $p (call $js_new (local.get $n)(local.get $tag)))
            (i32.store offset=8 (local.get $p)(local.get $id))(local.get $p))
          (func $js_result (param $s i32)(param $n i32)(param $tag i32)(result i32)
            (call $js_header (local.get $s)(local.get $n)(local.get $tag)))",
        );
    }
    runtime.push_str(include_str!("js_string_builtins.wat"));
    if view_pool {
        runtime.replace(";; JS_HEADER_SLOT", "(br_if $ready (local.tee $p (call $string_view_slot)))")
    } else {
        runtime
    }
}
#[chiburu_wasm_templates::lower]
pub(crate) fn substitution_import() -> crate::wasm_commands::Code {
    if request_gc_enabled() {
        return r#"
(import "chiburu:bridge/v1" "substitute-ascii" (func $sub_ref (param externref i32 i32)(result externref i32 i32)))
"#;
    }
    r#"
(import "chiburu:text/v2" "substitute-ascii" (func $js_substitute_ascii (param i32 i32)(result i32 i32 i32)))
"#
}
#[chiburu_wasm_templates::lower]
pub(crate) fn substitute() -> crate::wasm_commands::Code {
    if request_gc_enabled() {
        return r#"
 (local $text externref)
 (if (local.get $ascii)(then
  (if (call $js_id (local.get $s))(then
   (call $sub_ref (call $field_get (local.get $s))(i32.load offset=4 (local.get $s))(local.get $table))
   (local.set $width)(local.set $last)(local.set $text)
   (local.set $out (local.get $s))
   (if (i32.ge_s (local.get $last)(i32.const 0))(then
     (local.set $out (call $js_new (local.get $width)(i32.load16_u (local.get $s))))
     (call $attach_ref (local.get $out)(local.get $text)(local.get $width))))
   (return (call $byte_substitution_result (local.get $out)(local.get $last)))))))"#;
    }
    r#"
 (if (local.get $ascii)(then
  (if (local.tee $out (call $js_id (local.get $s)))(then
   (call $js_substitute_ascii (local.get $out)(local.get $table))
   (local.set $width)(local.set $last)(local.set $out)
   (return (call $byte_substitution_result
    (if (result i32) (i32.lt_s (local.get $last)(i32.const 0))
     (then (local.get $s))
     (else (call $js_header (local.get $out)(local.get $width)(i32.load16_u (local.get $s)))))
    (local.get $last)))))))"#
}
#[chiburu_wasm_templates::lower]
pub(crate) fn replace() -> crate::wasm_commands::Code {
    let update = if request_gc_enabled() {
        "(call $field_copy (local.get $target)(local.get $source))"
    } else {
        Code::new()
    };
    let code = r#"
 (if (call $js_id (local.get $source))(then
  (i32.store (i32.sub (local.get $target)(i32.const 4))(i32.load (i32.sub (local.get $source)(i32.const 4))))
  (i32.store offset=4 (local.get $target)(i32.load offset=4 (local.get $source)))
  (i32.store offset=8 (local.get $target)(i32.load offset=8 (local.get $source)))
  ;; JS_UPDATE
  (return)))"#;
    code.replace(";; JS_UPDATE", update)
}

#[chiburu_wasm_templates::lower]
pub(crate) fn reader(enabled: bool) -> Code {
    let reference = if enabled {
        r#"
 (local.set $word (i32.load (local.get $cursor)))
 (if (i32.lt_s (local.get $word)(i32.const 0))(then
  (local.set $p (call $js_field (local.get $cursor)(local.get $word)))
  (local.set $n (call $js_size (local.get $p)))
  (if (i32.gt_u (local.get $n)(i32.const 1048576))
    (then (return (i32.const 0)(local.get $cursor)(i32.const 0))))
  (return (call $js_header (local.get $p)(local.get $n)(i32.const 3))
    (i32.add (local.get $cursor)(i32.const 4))(i32.const 1))))"#
    } else {
        Code::new()
    };
    let mut reader = include_str!("host_text_read.wat").replace(";; JS_STRING_REFERENCE", reference);
    // UTF-8 is the Ruby encoding tag, not a validity proof. A negative
    // width denotes a proven reference. Inline bytes may be malformed.
    reader.push_str(r#"
(func $read_utf8_bytes (param $cursor i32)(param $end i32)(result i32 i32 i32)
 (local $p i32)(local $n i32)
 (if (i32.ge_u (i32.sub (local.get $end)(local.get $cursor))(i32.const 4))(then
  (if (i32.lt_s (i32.load (local.get $cursor))(i32.const 0))(then
   (return (call $read_host_text (local.get $cursor)(local.get $end)))))))
 (call $read_bytes (local.get $cursor)(local.get $end))
 (i32.eqz)(if (then (return (i32.const 0)(local.get $cursor)(i32.const 0))))
 (local.set $cursor)(local.set $n)(local.set $p)
 ;; Short keys are read repeatedly by Rack. Keep the bytes next to the header.
 (call $string (local.get $p)(local.get $n))(local.get $cursor)(i32.const 1))
"#);
    reader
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
        // For ASCII the UTF-8 byte offsets and UTF-16 indices coincide,
        // even when Ruby has retagged the string as binary or US-ASCII.
        .replace(";; JS_BYTE_AT", "(if (i32.shr_u (local.tee $id (call $js_unexpanded_id (local.get $s)))(i32.const 30))(then
          (return (call $integer (i64.extend_i32_u (call $bi_unit (call $js_get (local.get $id))(i32.wrap_i64 (local.get $index))))))))")
        .replace(";; JS_BYTE_SLICE", "(if (i32.shr_u (local.tee $id (call $js_unexpanded_id (local.get $s)))(i32.const 30))(then
          (return (call $js_derived (local.get $s)
            (call $bi_substring (call $js_get (local.get $id))(i32.wrap_i64 (local.get $start))
              (i32.wrap_i64 (i64.add (local.get $start)(local.get $n))))(i32.wrap_i64 (local.get $n))))))")
        .replace(";; JS_SLICE", "(if (local.tee $out (call $js_unexpanded_id (local.get $s)))(then
          (if (i32.or (i32.shr_u (local.get $out)(i32.const 30))(i32.eq (i32.load16_u (local.get $s))(i32.const 3)))(then
            (return (call $js_slice (local.get $s)(local.get $out)(local.get $first)(local.get $count)(local.get $single)))))))")
        .replace(";; JS_EQUAL", "(if (i32.or (call $js_only (local.get $a))(call $js_only (local.get $b)))
          (then (return (call $js_compare (local.get $a)(local.get $b)))))")
        .replace(";; JS_CONCAT", "(if (local.tee $p (call $js_join (local.get $a)(local.get $b)))
          (then (return (call $js_result (local.get $p)(i32.add (local.get $na)(local.get $nb))(i32.const 3)))))")
}

#[chiburu_wasm_templates::lower]
pub(crate) fn request_fields(fixed: bool) -> Code {
    // Open contracts use one word per slot and read the width on demand.
    let source = include_str!("js_request_fields.wat");
    if fixed {
        source
            .replace(";; STORE_REQUEST_WIDTH", "(i32.store offset=4 (local.get $cell)(local.get $width))")
            .replace(";; REQUEST_WIDTH", "(i32.load offset=4 (local.get $cell))")
    } else {
        source.replace(";; REQUEST_WIDTH", "(call $js_size (local.get $id))")
    }
}
