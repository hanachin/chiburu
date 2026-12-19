;; The request allocator reserves the full frame. A pending interval belongs
;; to one RubyState and is immutable, including through a String view. The
;; final byte is already resident, so suffix tests need no bulk transfer.
(global $input_start (mut i32) (i32.const 0))
(global $input_pending (mut i32) (i32.const 0))
(func $defer_body (export "defer_body") (param $p i32)(param $n i32)(param $tail i32)
 (global.set $input_start (local.get $p))
 (global.set $input_pending (i32.sub (local.get $n)(i32.const 1)))
 (i32.store8 (i32.add (local.get $p)(global.get $input_pending))(local.get $tail)))
(func $input_missing (param $p i32)(result i32)
 (i32.lt_u (i32.sub (local.get $p)(global.get $input_start))(global.get $input_pending)))
(func $resident (param $p i32)(result i32)
 (if (call $input_missing (local.get $p))(then
  (call $materialize_body (global.get $input_start)(global.get $input_pending))
  (global.set $input_pending (i32.const 0))))
 (local.get $p))
;; Only operations that propagate a span may use string_span. Ordinary
;; consumers of a pointer must see resident bytes.
(func $string_data (param $s i32)(result i32)
 ;; An aligned header always stores its own bytes inline.
 (if (result i32) (i32.and (local.get $s)(i32.const 4))
  (then (call $resident (call $string_span (local.get $s))))
  (else (i32.add (local.get $s)(i32.const 8)))))
;; A service receives the exact WIT bytes it normally would. A pending
;; span can be copied from the private JS snapshot directly into its frame.
(func $put_host_bytes (param $p i32)(param $v i32)(result i32)
 (local $n i32)(local $src i32)
 (local.set $n (i32.load offset=4 (local.get $v)))
 (local.set $src (call $string_span (local.get $v)))
 (i32.store (local.get $p)(local.get $n))
 (local.set $p (i32.add (local.get $p)(i32.const 4)))
 (if (call $input_missing (local.get $src))
  (then (call $borrow_body (local.get $p)(local.get $src)(local.get $n)))
  (else (memory.copy (local.get $p)(local.get $src)(local.get $n))))
 (i32.add (local.get $p)(local.get $n)))
