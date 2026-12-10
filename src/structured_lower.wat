;; Keep the split elements' String pointers. The source dense Array is fresh.
(func $runtime_share_byte_array (param $source i32)(result i32)
 (local $out i32)(local $index i32)(local $count i32)
 (local.set $source (call $array_dense (local.get $source)))
 (local.set $count (i32.load offset=4 (local.get $source)))
 (local.set $out (call $runtime_shared_array_new))
 (block $done (loop $each
  (br_if $done (i32.eq (local.get $index)(local.get $count)))
  (call $runtime_shared_array_push (local.get $out)
   (call $array_item (local.get $source)(local.get $index)))
  (local.set $index (i32.add (local.get $index)(i32.const 1)))
  (br $each)))
 (local.get $out))

;; Scan in Ruby order for both size and encoding, then copy once. A zero
;; result is handled by the source operation's exceptional continuation.
(func $runtime_shared_array_join (param $array i32)(param $separator i32)(result i32)
 (local $count i32)(local $index i32)(local $item i32)(local $length i32)
 (local $mode i32)(local $first i32)(local $total i64)(local $out i32)(local $at i32)
 (local.set $array (call $array_dense (i32.load offset=8 (local.get $array))))
 (local.set $count (i32.load offset=4 (local.get $array)))
 (local.set $first (i32.const -1))
 (block $measured (loop $measure
  (br_if $measured (i32.eq (local.get $index)(local.get $count)))
  (if (local.get $index)(then
   (local.set $mode (call $runtime_join_mode (local.get $mode)(local.get $separator)))
   (local.set $total (i64.add (local.get $total)
    (i64.extend_i32_u (i32.load offset=4 (local.get $separator)))))))
  (local.set $item (call $array_item (local.get $array)(local.get $index)))
  (if (i32.and (i32.eqz (local.get $index))(i32.eqz (local.get $item)))
   (then (local.set $first (i32.const 8))))
  (if (local.get $item)(then
   (if (i32.lt_s (local.get $first)(i32.const 0))
    (then (local.set $first (i32.load8_u offset=1 (local.get $item)))))
   (local.set $mode (call $runtime_join_mode (local.get $mode)(local.get $item)))
   (local.set $total (i64.add (local.get $total)
    (i64.extend_i32_u (i32.load offset=4 (local.get $item)))))))
  (if (i32.lt_s (local.get $mode)(i32.const 0))(then (return (i32.const 0))))
  (if (i64.gt_u (local.get $total)(i64.const 1048576))(then (return (i32.const 0))))
  (local.set $index (i32.add (local.get $index)(i32.const 1)))
  (br $measure)))
 (local.set $out (call $alloc_string (i32.add (i32.const 8)(i32.wrap_i64 (local.get $total)))))
 (local.set $mode (if (result i32) (local.get $mode)
  (then (i32.and (local.get $mode)(i32.const 15)))
  (else (select (local.get $first)(i32.const 8) (i32.ge_s (local.get $first)(i32.const 0))))))
 (i32.store (local.get $out)(i32.or (i32.const 3)(i32.shl (local.get $mode)(i32.const 8))))
 (i32.store offset=4 (local.get $out)(i32.wrap_i64 (local.get $total)))
 (local.set $at (call $owned_string_data (local.get $out)))
 (local.set $index (i32.const 0))
 (block $copied (loop $copy
  (br_if $copied (i32.eq (local.get $index)(local.get $count)))
  (if (local.get $index)(then
   (local.set $length (i32.load offset=4 (local.get $separator)))
   (memory.copy (local.get $at)(call $string_data (local.get $separator))(local.get $length))
   (local.set $at (i32.add (local.get $at)(local.get $length)))))
  (local.set $item (call $array_item (local.get $array)(local.get $index)))
  (if (local.get $item)(then
   (local.set $length (i32.load offset=4 (local.get $item)))
   (call $string_copy (local.get $at)(local.get $item)(local.get $length))
   (local.set $at (i32.add (local.get $at)(local.get $length)))))
  (local.set $index (i32.add (local.get $index)(i32.const 1)))
  (br $copy)))
 (local.get $out))

;; The first non-ASCII fragment determines the encoding. Keep a separate
;; bit for that fact so UTF-8 and an all-ASCII prefix stay distinguishable.
(func $runtime_join_mode (param $mode i32)(param $item i32)(result i32)
 (local $next i32)
 (if (i32.lt_s (local.get $mode)(i32.const 0))(then (return (local.get $mode))))
 (if (call $ascii (local.get $item))(then (return (local.get $mode))))
 (local.set $next (i32.or (i32.const 16)(i32.load8_u offset=1 (local.get $item))))
 (if (result i32) (i32.or (i32.eqz (local.get $mode))(i32.eq (local.get $mode)(local.get $next)))
  (then (local.get $next))
  (else (i32.const -1))))
