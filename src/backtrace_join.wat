;; An exposed backtrace can have a cached Ruby Array. Children of a trace
;; node are snapshots and are traversed without consulting their caches.
(func $backtrace_join_source (param $trace i32)(param $prefix i32)(result i32)
 (local $array i32)
 (if (i32.lt_s (local.get $trace)(i32.const 0))(then
  (local.set $array (i32.load offset=12 (i32.and (local.get $trace)(i32.const 2147483647))))
  (if (i32.eqz (local.get $array))(then (return (local.get $trace))))
  (local.set $trace (local.get $array))))
 (if (local.get $prefix)(then
  (if (i32.eq (i32.load8_u (local.get $trace))(i32.const 8))(then
   (return (i32.load offset=8 (local.get $trace)))))))
 (local.get $trace))

;; Walk contiguous frame tables and any ordinary Array suffix. Prefix
;; chains are iterative, and only concatenation needs recursion.
;; First is the first item's encoding, or -1 before any item.
;; Position carries the result of the current pass:
;; 0: uniform encoding (0 = uniform, -1 = mixed)
;; 1: mixed encoding (including the existing conflict code)
;; 2: byte length including separators
;; 3: next output byte
(func $backtrace_join_walk (param $trace i32)(param $separator i32)(param $pass i32)
 (param $position i64)(param $first i32)(result i64 i32)
 (local $node i32)(local $cell i32)(local $count i32)(local $end i32)
 (local $item i32)(local $length i32)(local $sep_length i32)(local $sep_bytes i32)
 (local $before i32)(local $cursor i32)(local $pending_separator i32)
 (local.set $sep_length (i32.load offset=4 (local.get $separator)))
 (block $done (loop $next
  (br_if $done (i32.eqz (local.get $trace)))
  (if (i32.lt_s (local.get $trace)(i32.const 0)) (then
   (local.set $node (i32.and (local.get $trace)(i32.const 2147483647)))
   (local.set $cell (i32.load (local.get $node)))
   (local.set $trace (i32.load offset=8 (local.get $node)))
   (local.set $count (i32.load offset=4 (local.get $node)))
   (if (i32.eq (local.get $count)(i32.const -1))(then
    (call $backtrace_join_walk (local.get $cell)(local.get $separator)
     (local.get $pass)(local.get $position)(local.get $first))
    (local.set $first)(local.set $position)
    (br_if $done (i32.or
     (i32.and (i32.eqz (local.get $pass))(i64.lt_s (local.get $position)(i64.const 0)))
     (i32.and (i32.eq (local.get $pass)(i32.const 1))(i64.gt_s (local.get $position)(i64.const 8)))))
    (br $next)))
  ) (else
   (local.set $trace (call $array_dense (local.get $trace)))
   (local.set $cell (i32.add (local.get $trace)(i32.const 8)))
   (local.set $count (i32.load offset=4 (local.get $trace)))
   (local.set $trace (i32.const 0))))
  (br_if $next (i32.eqz (local.get $count)))
  (local.set $end (i32.add (local.get $cell)(i32.shl (local.get $count)(i32.const 2))))
  (local.set $before (i32.ge_s (local.get $first)(i32.const 0)))
  (if (i32.eqz (local.get $before))(then
   (local.set $first (i32.load8_u offset=1 (i32.load (local.get $cell))))))
  (block $span
   (block $write (block $measure (block $mixed (block $uniform
    (br_table $uniform $mixed $measure $write (local.get $pass)))
    (if (i32.or (local.get $before)(i32.gt_u (local.get $count)(i32.const 1)))(then
     (if (i32.ne (i32.load8_u offset=1 (local.get $separator))(local.get $first))(then
      (return (i64.const -1)(local.get $first))))))
    (loop $encoding
     (if (i32.ne (i32.load8_u offset=1 (i32.load (local.get $cell)))(local.get $first))(then
      (return (i64.const -1)(local.get $first))))
     (local.set $cell (i32.add (local.get $cell)(i32.const 4)))
     (br_if $encoding (i32.ne (local.get $cell)(local.get $end))))
    (br $span))
    (loop $check
     (if (local.get $before)(then
      (local.set $position (i64.extend_i32_s (call $join_encoding_step
       (i32.wrap_i64 (local.get $position))(local.get $separator))))
      (br_if $done (i64.gt_s (local.get $position)(i64.const 8)))))
     (local.set $position (i64.extend_i32_s (call $join_encoding_step
      (i32.wrap_i64 (local.get $position))(i32.load (local.get $cell)))))
     (br_if $done (i64.gt_s (local.get $position)(i64.const 8)))
     (local.set $before (i32.const 1))
     (local.set $cell (i32.add (local.get $cell)(i32.const 4)))
     (br_if $check (i32.ne (local.get $cell)(local.get $end))))
    (br $span))
    (local.set $position (i64.add (local.get $position)
     (i64.mul (i64.extend_i32_u (local.get $sep_length))
      (i64.extend_i32_u (i32.sub (local.get $count)(i32.eqz (local.get $before)))))))
    (loop $lengths
     (local.set $position (i64.add (local.get $position)
      (i64.extend_i32_u (i32.load offset=4 (i32.load (local.get $cell))))))
     (local.set $cell (i32.add (local.get $cell)(i32.const 4)))
     (br_if $lengths (i32.ne (local.get $cell)(local.get $end))))
    (br $span))
   (local.set $cursor (i32.wrap_i64 (local.get $position)))
   (if (i32.and (i32.ne (local.get $sep_length)(i32.const 0))
                (i32.or (local.get $before)(i32.gt_u (local.get $count)(i32.const 1))))(then
    (if (i32.eqz (local.get $sep_bytes))(then
     (local.set $sep_bytes (call $string_data (local.get $separator)))))))
   (local.set $pending_separator (select (local.get $sep_length)(i32.const 0)(local.get $before)))
   (loop $copy
    (memory.copy (local.get $cursor)(local.get $sep_bytes)(local.get $pending_separator))
    (local.set $cursor (i32.add (local.get $cursor)(local.get $pending_separator)))
    (local.set $item (i32.load (local.get $cell)))
    (local.set $length (i32.load offset=4 (local.get $item)))
    (call $string_copy (local.get $cursor)(local.get $item)(local.get $length))
    (local.set $cursor (i32.add (local.get $cursor)(local.get $length)))
    (local.set $pending_separator (local.get $sep_length))
    (local.set $cell (i32.add (local.get $cell)(i32.const 4)))
    (br_if $copy (i32.ne (local.get $cell)(local.get $end))))
   (local.set $position (i64.extend_i32_u (local.get $cursor))))
  (br $next)))
 (local.get $position)(local.get $first))

(func $backtrace_join_encoding (param $prefix i32)(param $trace i32)(param $separator i32)(result i32)
 (local $first i32)(local $initial i32)(local $mode i64)
 (local.set $trace (call $backtrace_join_source (local.get $trace)(local.get $prefix)))
 (local.set $initial (if (result i32) (local.get $prefix)
  (then (i32.load8_u offset=1 (local.get $prefix))) (else (i32.const -1))))
 (call $backtrace_join_walk (local.get $trace)(local.get $separator)(i32.const 0)
  (i64.const 0)(local.get $initial))
 (local.set $first)(local.set $mode)
 (if (i32.lt_s (local.get $first)(i32.const 0))(then (return (i32.const 8))))
 (if (i64.eqz (local.get $mode))(then (return (local.get $first))))
 (local.set $mode (if (result i64) (local.get $prefix)
  (then (i64.extend_i32_s (call $join_encoding_step (i32.const -1)(local.get $prefix))))
  (else (i64.const -1))))
 (call $backtrace_join_walk (local.get $trace)(local.get $separator)(i32.const 1)
  (local.get $mode)(local.get $initial))
 (drop)(local.set $mode)
 (select (local.get $first)(i32.wrap_i64 (local.get $mode))(i64.eq (local.get $mode)(i64.const -1))))

(func $backtrace_join_text (param $prefix i32)(param $trace i32)(param $mode i32)(param $separator i32)
 (result i32)
 (local $initial i32)(local $first i32)(local $prefix_length i32)
 (local $size i64)(local $out i32)(local $dest i32)
 (local.set $trace (call $backtrace_join_source (local.get $trace)(local.get $prefix)))
 (local.set $initial (i32.const -1))
 (if (local.get $prefix)(then
  (local.set $initial (i32.load8_u offset=1 (local.get $prefix)))
  (local.set $prefix_length (i32.load offset=4 (local.get $prefix)))))
 (call $backtrace_join_walk (local.get $trace)(local.get $separator)(i32.const 2)
  (i64.extend_i32_u (local.get $prefix_length))(local.get $initial))
 (local.set $first)(local.set $size)
 (if (i64.gt_u (local.get $size)(i64.const 67108856))(then unreachable))
 (if (i32.lt_s (local.get $mode)(i32.const 0))(then
  (local.set $mode (select (local.get $first)(i32.const 8)(i32.ge_s (local.get $first)(i32.const 0))))))
 (local.set $out (call $alloc_string (i32.add (i32.wrap_i64 (local.get $size))(i32.const 8))))
 (i32.store (local.get $out)(i32.or (i32.const 3)(i32.shl (local.get $mode)(i32.const 8))))
 (i32.store offset=4 (local.get $out)(i32.wrap_i64 (local.get $size)))
 (local.set $dest (call $owned_string_data (local.get $out)))
 (if (local.get $prefix)(then
  (call $string_copy (local.get $dest)(local.get $prefix)(local.get $prefix_length))
  (local.set $dest (i32.add (local.get $dest)(local.get $prefix_length)))))
 (call $backtrace_join_walk (local.get $trace)(local.get $separator)(i32.const 3)
  (i64.extend_i32_u (local.get $dest))(local.get $initial))
 (drop)(drop)
 (local.get $out))

;; The earlier encoding guard still handles conflicts. Reuse the prefix
;; and separator already evaluated by the caller for the output.
(func $backtrace_join_checked (param $prefix i32)(param $trace i32)(param $separator i32)(result i32)
 (call $backtrace_join_text (local.get $prefix)(local.get $trace)
  (call $backtrace_join_encoding (local.get $prefix)(local.get $trace)(local.get $separator))
  (local.get $separator)))
