(func $span_string_data (param $p i32) (result i32)
 (if (result i32) (i32.and (local.get $p)(i32.const 4))
  (then (i32.load offset=8 (local.get $p)))
  (else (i32.add (local.get $p)(i32.const 8)))))
