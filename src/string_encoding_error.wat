(func $join_encoding_name (param $mode i32) (param $utf8 i32) (param $binary i32) (param $ascii i32) (result i32)
 (select (local.get $utf8)
  (select (local.get $binary) (local.get $ascii) (i32.eq (local.get $mode) (i32.const 4)))
  (i32.eqz (local.get $mode))))

(func $join_encoding_error (param $plan i32) (param $prefix i32) (param $and i32)
 (param $utf8 i32) (param $binary i32) (param $ascii i32) (result i32)
 (call $concat
  (call $concat
   (call $concat (local.get $prefix) (call $join_encoding_name
    (i32.and (i32.shr_u (local.get $plan) (i32.const 8)) (i32.const 255))
    (local.get $utf8) (local.get $binary) (local.get $ascii)))
   (local.get $and))
  (call $join_encoding_name (i32.and (local.get $plan) (i32.const 255))
   (local.get $utf8) (local.get $binary) (local.get $ascii))))
