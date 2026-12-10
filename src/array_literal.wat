;; Copy an immutable array of element pointers into a new Ruby array.
(func $array_from_data (param $cells i32)(param $size i32)(result i32)
 (local $out i32)
 (local.set $out (call $array_new (local.get $size)))
 (i32.store offset=4 (local.get $out)(local.get $size))
 (memory.copy (i32.add (local.get $out)(i32.const 8))(local.get $cells)
  (i32.shl (local.get $size)(i32.const 2)))
 (local.get $out))
