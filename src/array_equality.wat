;; Compare proven scalar arrays with the ordinary scalar equality helper.
(func $array_equal (param $left i32) (param $right i32) (result i32)
 (local $length i32) (local $index i32)
 (if (i32.eq (local.get $left) (local.get $right)) (then (return (i32.const 1))))
 (local.set $length (i32.load offset=4 (local.get $left)))
 (if (i32.ne (local.get $length) (i32.load offset=4 (local.get $right)))
  (then (return (i32.const 0))))
 (block $done (loop $next
  (br_if $done (i32.ge_u (local.get $index) (local.get $length)))
  (if (i32.eqz (call $eq
     (call $array_at (local.get $left) (i64.extend_i32_u (local.get $index)))
     (call $array_at (local.get $right) (i64.extend_i32_u (local.get $index)))))
   (then (return (i32.const 0))))
  (local.set $index (i32.add (local.get $index) (i32.const 1)))
  (br $next)))
 (i32.const 1))
