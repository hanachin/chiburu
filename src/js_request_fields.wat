(func $request_value_next (param $p i32)(param $end i32)(param $cell i32)(result i32)
 (local $word i32)(local $width i32)
 (if (i32.lt_u (i32.sub (local.get $end)(local.get $p))(i32.const 4))(then (return (i32.const 0))))
 (local.set $word (i32.load (local.get $p)))
 (if (i32.lt_s (local.get $word)(i32.const 0))(then
  ;; A missing reference returns -1, outside the unsigned frame limit.
  (local.set $width (call $js_size (call $js_field (local.get $p)(local.get $word))))
  (if (i32.gt_u (local.get $width)(i32.const 1048576))(then (return (i32.const 0))))
  ;; STORE_REQUEST_WIDTH
  (return (i32.add (local.get $p)(i32.const 4)))))
 (call $request_next (local.get $p)(local.get $end)))
(func $request_text_header (param $p i32)(param $encoding i32)(param $cell i32)(result i32)
 (local $id i32)
 (local.set $id (call $js_field (local.get $p)(i32.load (local.get $p))))
 (call $js_header (local.get $id)
  ;; REQUEST_WIDTH
  (i32.or (i32.const 3)(i32.shl (local.get $encoding)(i32.const 8)))))
(func $request_value_equals (param $p i32)(param $expected i32)(param $n i32)(param $cell i32)(result i32)
 (local $size i32)(local $id i32)
 (local.set $size (i32.load (local.get $p)))
 (if (i32.lt_s (local.get $size)(i32.const 0))(then
   (local.set $id (call $js_field (local.get $p)(local.get $size)))
   (if (i32.ne
      ;; REQUEST_WIDTH
      (local.get $n))(then (return (i32.const 0))))
   (return (call $js_equal_bytes (local.get $id)(i32.sub (i32.const 0)(local.get $expected))(local.get $n)))))
 (if (i32.ne (local.get $size)(local.get $n))(then (return (i32.const 0))))
 (call $equal_bytes (i32.add (local.get $p)(i32.const 4))(local.get $expected)(local.get $n)))
