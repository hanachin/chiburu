;; Each bucket stores a 16-bit String address and an 8-bit result.
;; Only the low three bytes of the initially zero scratch word are written.
;; Read them before any guest call. The scratch address never escapes.
(func $finite_string_index_passive
 (param $key i32)(param $offset i32)(param $mask i32)(result i32)
 (local $slot i32)(local $cell i32)
 (if (i32.eqz (local.get $key)) (then (return (i32.const -1))))
 (if (i32.ne (i32.load8_u (local.get $key)) (i32.const 3)) (then (return (i32.const -1))))
 (local.set $slot (i32.and (local.get $mask)
   (call $hash (call $string_data (local.get $key)) (i32.load offset=4 (local.get $key)))))
 (block $miss
  (loop $next
   (memory.init $finite_lookup_tables (global.get $finite_lookup_scratch)
    (i32.add (local.get $offset) (i32.mul (local.get $slot) (i32.const 3))) (i32.const 3))
   (br_if $miss (i32.eqz (local.tee $cell (i32.load (global.get $finite_lookup_scratch)))))
   (if (call $eq (local.get $key) (i32.and (local.get $cell) (i32.const 65535)))
    (then (return (i32.shr_u (local.get $cell) (i32.const 16)))))
   (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (local.get $mask)))
   (br $next)))
 (i32.const -1))
