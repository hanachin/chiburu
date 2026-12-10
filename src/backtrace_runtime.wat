;; Only exception transport carries tagged trace pointers. An ordinary Array
;; (including one supplied to raise) passes unchanged through backtrace_read.
;; Node fields: frame table or left child, frame count or -1, right child, cached Array.
(func $backtrace_node (param $data i32)(param $count i32)(param $tail i32)(result i32)
 (local $node i32)
 (local.set $node (call $alloc (i32.const 16)))
 (i32.store (local.get $node)(local.get $data))
 (i32.store offset=4 (local.get $node)(local.get $count))
 (i32.store offset=8 (local.get $node)(local.get $tail))
 ;; The request's bump allocator only returns fresh, zeroed memory.
 (i32.or (local.get $node)(i32.const -2147483648)))

;; Concatenation snapshots exposed Arrays. Unexposed nodes are immutable,
;; except for their cache, and can share the original sequence of frames.
(func $backtrace_snapshot (param $trace i32)(result i32)
 (local $array i32)
 (if (i32.lt_s (local.get $trace)(i32.const 0)) (then
  (local.set $array (i32.load offset=12 (i32.and (local.get $trace)(i32.const 2147483647))))
  (if (i32.eqz (local.get $array))(then (return (local.get $trace))))
  (return (call $array_clone (local.get $array)))))
 (if (local.get $trace)(then (return (call $array_clone (local.get $trace)))))
 (local.get $trace))
(func $backtrace_prefix (param $data i32)(param $count i32)(param $tail i32)(result i32)
 (call $backtrace_node (local.get $data)(local.get $count)
  (call $backtrace_snapshot (local.get $tail))))
(func $backtrace_concat (param $left i32)(param $right i32)(result i32)
 (call $backtrace_node (call $backtrace_snapshot (local.get $left))(i32.const -1)
  (call $backtrace_snapshot (local.get $right))))

;; Count cells on the first pass (out == 0), then fill the dense Array.
;; Prefix chains run as a loop, including the traces of recursive calls.
(func $backtrace_cells (param $trace i32)(param $out i32)(result i32)
 (local $node i32)(local $data i32)(local $count i32)(local $bytes i32)(local $total i32)
 (block $done (loop $next
  (br_if $done (i32.eqz (local.get $trace)))
  (if (i32.lt_s (local.get $trace)(i32.const 0)) (then
   (local.set $node (i32.and (local.get $trace)(i32.const 2147483647)))
   (local.set $data (i32.load (local.get $node)))
   (local.set $trace (i32.load offset=8 (local.get $node)))
   (local.set $count (i32.load offset=4 (local.get $node)))
   (if (i32.eq (local.get $count)(i32.const -1)) (then
    (local.set $bytes (call $backtrace_cells (local.get $data)(local.get $out)))
    (local.set $total (i32.add (local.get $total)(local.get $bytes)))
    (if (local.get $out)(then (local.set $out (i32.add (local.get $out)(local.get $bytes)))))
    (br $next)))
  ) (else
   ;; EXISTING_BACKTRACE_ARRAY
   (local.set $count (i32.load offset=4 (local.get $trace)))
   (local.set $data (i32.add (local.get $trace)(i32.const 8)))
   (local.set $trace (i32.const 0))))
  (local.set $bytes (i32.shl (local.get $count)(i32.const 2)))
  (local.set $total (i32.add (local.get $total)(local.get $bytes)))
  (if (local.get $out)(then
   ;; BEGIN_BACKTRACE_CELLS
   (memory.copy (local.get $out)(local.get $data)(local.get $bytes))
   ;; END_BACKTRACE_CELLS
   (local.set $out (i32.add (local.get $out)(local.get $bytes)))))
  (br $next)))
 (local.get $total))

(func $backtrace_read (param $trace i32)(result i32)
 (local $node i32)(local $array i32)(local $count i32)
 (if (i32.ge_s (local.get $trace)(i32.const 0))(then (return (local.get $trace))))
 (local.set $node (i32.and (local.get $trace)(i32.const 2147483647)))
 (local.set $array (i32.load offset=12 (local.get $node)))
 (if (local.get $array)(then (return (local.get $array))))
 (local.set $count (i32.shr_u (call $backtrace_cells (local.get $trace)(i32.const 0))(i32.const 2)))
 (local.set $array (call $array_new (local.get $count)))
 (i32.store offset=4 (local.get $array)(local.get $count))
 (drop (call $backtrace_cells (local.get $trace)(i32.add (local.get $array)(i32.const 8))))
 (i32.store offset=12 (local.get $node)(local.get $array))
 (local.get $array))
