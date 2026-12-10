(func $string_copy (param $out i32) (param $p i32) (param $length i32)
 (block $materialized
  (br_if $materialized (i32.eqz (i32.and (local.get $p)(i32.const 4))))
  ;; CHECK_STRING_REPLACEMENT
  (br_if $materialized (i32.ge_s (i32.load offset=8 (local.get $p))(i32.const 0)))
  (return (call $init_frame_string (local.get $out)(local.get $p)(local.get $length))))
 (memory.copy (local.get $out)(call $string_data (local.get $p))(local.get $length)))
