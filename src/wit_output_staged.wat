;; The scratch area belongs to the reply being encoded by the request entry.
(func $wit_output_stage_chunk (param $size i32) (param $slot i32) (param $s i32) (result i32)
 (local $len i32)
 (local.set $slot (i32.add (global.get $reply_parts) (local.get $slot)))
 (local.set $len (i32.load offset=4 (local.get $s)))
 (if (i32.gt_u (local.get $len) (i32.sub (i32.const 1048576) (local.get $size)))
  (then (return (i32.const 0))))
 (i32.store (local.get $slot) (local.get $s))
 (i32.store offset=4 (local.get $slot) (local.get $len))
 (i32.add (local.get $size) (local.get $len)))
(func $wit_output_copy_staged (param $dest i32) (param $end i32)
 (local $slot i32)
 (local.set $slot (global.get $reply_parts))
 (loop $next
  (local.set $dest (call $wit_output_copy_string (local.get $dest)
    (i32.load (local.get $slot)) (i32.load offset=4 (local.get $slot))))
  (br_if $next (i32.ne
    (local.tee $slot (i32.add (local.get $slot) (i32.const 8)))
    (local.get $end)))))
