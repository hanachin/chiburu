;; Shared by VM wrappers and AOT callers. Preconditions: n in {1,2,4,8},
;; pointer has n valid bytes. Raw i64 bits; no Ruby lookup or allocation.
(func $binary_integer_store (param $p i32) (param $n i32) (param $big i32) (param $bits i64)
 (local $i i32)
 (loop $bytes
  (i32.store8 (i32.add (local.get $p) (local.get $i))
   (i32.wrap_i64 (i64.shr_u (local.get $bits)
    (i64.extend_i32_u (i32.mul (select (i32.sub (i32.sub (local.get $n) (i32.const 1)) (local.get $i)) (local.get $i) (local.get $big)) (i32.const 8))))))
  (local.set $i (i32.add (local.get $i) (i32.const 1)))
  (br_if $bytes (i32.lt_u (local.get $i) (local.get $n)))))
(func $binary_integer_load (param $p i32) (param $n i32) (param $big i32) (param $signed i32) (result i64)
 (local $i i32) (local $bits i64) (local $shift i64)
 (loop $bytes
  (local.set $bits (i64.or (local.get $bits)
   (i64.shl (i64.extend_i32_u (i32.load8_u (i32.add (local.get $p) (local.get $i))))
    (i64.extend_i32_u (i32.mul (select (i32.sub (i32.sub (local.get $n) (i32.const 1)) (local.get $i)) (local.get $i) (local.get $big)) (i32.const 8))))))
  (local.set $i (i32.add (local.get $i) (i32.const 1)))
  (br_if $bytes (i32.lt_u (local.get $i) (local.get $n))))
 (local.set $shift (i64.extend_i32_u (i32.sub (i32.const 64) (i32.mul (local.get $n) (i32.const 8)))))
 (if (result i64) (local.get $signed)
  (then (i64.shr_s (i64.shl (local.get $bits) (local.get $shift)) (local.get $shift)))
  (else (local.get $bits))))
