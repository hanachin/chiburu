;; A Fetch stream is optional. Raw WIT calls always use the validated body
;; in the frame. Only the HTTP adapter arms this flag on a fresh RubyState.
(global $stream_pending (mut i32) (i32.const 0))
(func $defer_stream (export "defer_stream")
 (global.set $stream_pending (i32.const 1)))
(func $input_body (result i32)
 (local $p i32)(local $n i32)
 (if (global.get $stream_pending)(then
  (global.set $stream_pending (i32.const 0))
  ;; JSPI resumes with a span allocated from this same state's bump pointer.
  (call $fetch_body)
  (local.set $n)(local.set $p)
  (if (i32.or (i32.gt_u (local.get $p)(global.get $heap))
              (i32.gt_u (local.get $n)(i32.sub (global.get $heap)(local.get $p))))(then unreachable))
  (i32.store offset=4 (global.get $request_body_header)(local.get $n))
  (i32.store offset=8 (global.get $request_body_header)(local.get $p))))
 (global.get $request_body_header))
