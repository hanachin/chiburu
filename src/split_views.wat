;; Copies and split results use the same pool of independent headers.
(global $string_view_next (mut i32) (i32.const @START@))
(global $string_view_end (mut i32) (i32.const 0))
(func $split_view (param $s i32)(param $p i32)(param $start i32)(param $length i32)(result i32)
 (call $string_from_span (i32.add (local.get $p)(local.get $start))(local.get $length)
  (i32.load16_u (local.get $s))))
