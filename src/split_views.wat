;; JS references and views over Wasm bytes share independent 16-byte
;; slots. Both cursors point four bytes past the aligned slot base.
(global $string_view_next (mut i32) (i32.const @START@))
(global $string_view_end (mut i32) (i32.const @END@))
(func $string_view_slot (result i32)(local $v i32)
 (if (i32.ge_u (local.tee $v (global.get $string_view_next))(global.get $string_view_end))(then
  ;; Spill into blocks of 16 after the initial page's free space. Near
  ;; the cap let the caller fall back to an individual allocation.
  (if (i32.gt_u (global.get $heap)(i32.const 67108608))(then (return (i32.const 0))))
  (local.set $v (i32.add (call $alloc (i32.const 256))(i32.const 4)))
  (global.set $string_view_end (i32.add (local.get $v)(i32.const 256)))))
 (global.set $string_view_next (i32.add (local.get $v)(i32.const 16)))
 (local.get $v))
(func $split_view (param $s i32)(param $p i32)(param $start i32)(param $length i32)(result i32)
 (call $string_from_span (i32.add (local.get $p)(local.get $start))(local.get $length)
  (i32.load16_u (local.get $s))))
