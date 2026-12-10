;; A successful plan is an encoding tag. A conflict stores both tags and a flag.
(func $join_encoding_step (param $mode i32) (param $item i32) (result i32)
 (local $current i32)
 (local.set $current (i32.load8_u offset=1 (local.get $item)))
 (if (i32.eq (local.get $mode)(local.get $current))(then (return (local.get $mode))))
 (if (call $ascii (local.get $item)) (then (return (local.get $mode))))
 (if (i32.eq (local.get $mode) (i32.const -1)) (then (return (local.get $current))))
 (i32.or (i32.const 65536)
  (i32.or (i32.shl (local.get $mode)(i32.const 8))(local.get $current))))

;; A zero separator denotes an already interleaved list of String pieces.
(func $join_encoding (param $parts i32) (param $separator i32) (result i32)
 (local $count i32) (local $i i32) (local $mode i32) (local $initial i32) (local $cell i32) (local $end i32)
 (local.set $parts (call $array_dense (local.get $parts)))
 (local.set $count (i32.load offset=4 (local.get $parts)))
 (if (local.get $separator) (then
  (if (i32.eqz (local.get $count)) (then (return (i32.const 8))))
  (local.set $initial (i32.load8_u offset=1
   (call $array_item (local.get $parts) (i32.const 0))))))
 ;; If every piece already uses the default result encoding, its bytes
 ;; cannot change the plan. Scan the dense cells without reading the bodies.
 (block $mixed
  (if (i32.and (i32.ne (local.get $separator)(i32.const 0))(i32.gt_u (local.get $count)(i32.const 1)))(then
   (br_if $mixed (i32.ne (i32.load8_u offset=1 (local.get $separator))(local.get $initial)))))
  (local.set $cell (i32.add (local.get $parts)(i32.const 8)))
  (local.set $end (i32.add (local.get $cell)(i32.shl (local.get $count)(i32.const 2))))
  (loop $check
   (if (i32.eq (local.get $cell)(local.get $end))(then (return (local.get $initial))))
   (br_if $mixed (i32.ne (i32.load8_u offset=1 (i32.load (local.get $cell)))(local.get $initial)))
   (local.set $cell (i32.add (local.get $cell)(i32.const 4)))
   (br $check)))
 (local.set $mode (i32.const -1))
 (block $done (loop $scan
  (br_if $done (i32.eq (local.get $i) (local.get $count)))
  (if (i32.and (i32.ne (local.get $separator) (i32.const 0)) (i32.ne (local.get $i) (i32.const 0)))
   (then
    (local.set $mode (call $join_encoding_step (local.get $mode) (local.get $separator)))
    (if (i32.gt_s (local.get $mode) (i32.const 8)) (then (return (local.get $mode))))))
  (local.set $mode (call $join_encoding_step (local.get $mode)
   (call $array_item (local.get $parts) (local.get $i))))
  (if (i32.gt_s (local.get $mode) (i32.const 8)) (then (return (local.get $mode))))
  (local.set $i (i32.add (local.get $i) (i32.const 1)))
  (br $scan)))
 (select (local.get $initial) (local.get $mode) (i32.eq (local.get $mode) (i32.const -1))))

(func $join_with_encoding (param $parts i32) (param $mode i32) (param $separator i32) (result i32)
 (local $result i32)
 (local.set $result (call $array_join (local.get $parts) (local.get $separator)))
 (i32.store (local.get $result) (i32.or (i32.const 3) (i32.shl (local.get $mode) (i32.const 8))))
 (local.get $result))
