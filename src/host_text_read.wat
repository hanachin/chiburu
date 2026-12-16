(func $read_host_text (param $cursor i32)(param $end i32)(result i32 i32 i32)
 (local $p i32)(local $n i32)(local $word i32)
 (if (i32.lt_u (i32.sub (local.get $end)(local.get $cursor))(i32.const 4))
  (then (return (i32.const 0)(local.get $cursor)(i32.const 0))))
 ;; JS_STRING_REFERENCE
 (call $read_bytes (local.get $cursor)(local.get $end))
 (i32.eqz)(if (then (return (i32.const 0)(local.get $cursor)(i32.const 0))))
 (local.set $cursor)(local.set $n)(local.set $p)
 (if (i32.eqz (call $utf8 (local.get $p)(local.get $n)))
  (then (return (i32.const 0)(local.get $cursor)(i32.const 0))))
 ;; Host result frames are immutable for the lifetime of the request.
 (call $string_from_span (local.get $p)(local.get $n)(i32.const 65539))(local.get $cursor)(i32.const 1))
