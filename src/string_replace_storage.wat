;; size includes the original eight-byte tag and length. Long owned bodies
;; share one allocation with the header, but start after the pointer slot.
(func $alloc_string (param $size i32) (result i32)
 (local $slot i32)
 (if (i32.le_u (local.get $size)(i32.const 12)) (then
  (local.set $slot (call $alloc (i32.const 16)))
  (i32.store (local.get $slot)(i32.const -2147483648))
  (return (i32.add (local.get $slot)(i32.const 4)))))
 (if (i32.gt_u (local.get $size)(i32.const 67108848))(then unreachable))
 (local.set $slot (call $alloc (i32.add (local.get $size)(i32.const 8))))
 (i32.store offset=12 (local.get $slot)(i32.add (local.get $slot)(i32.const 16)))
 (i32.add (local.get $slot)(i32.const 4)))
;; The builder has already allocated this header and never needs lazy data.
(func $owned_string_data (param $p i32) (result i32)
 (if (result i32) (call $string_embedded (local.get $p))
  (then (i32.add (local.get $p)(i32.const 8)))
  (else (i32.load offset=8 (local.get $p)))))
