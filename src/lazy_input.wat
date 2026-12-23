;; A span above the 64 MiB arena names bytes in this request's private
;; snapshot. It can be sliced and passed back to JS, never dereferenced.
;; All outstanding headers retain the same offsets after materialization.
(global $input_window i32 (i32.const 134217728))
(global $input_start (mut i32) (i32.const 0))
(global $input_length (mut i32) (i32.const 0))
(func $defer_body (export "defer_body") (param $n i32)(param $tail i32)(result i32)
 (if (i32.or (global.get $input_length)
      (i32.gt_u (i32.sub (local.get $n)(i32.const 1))(i32.const 1048575)))(then unreachable))
 (global.set $input_length (local.get $n))
 (i32.store8 offset=12 (global.get $request_body_header)(local.get $tail))
 (global.get $input_window))
(func $resident (param $p i32)(result i32)
 (local $off i32)(local $last i32)
 (if (i32.lt_u (local.get $p)(global.get $input_window))(then (return (local.get $p))))
 (local.set $off (i32.sub (local.get $p)(global.get $input_window)))
 (if (i32.gt_u (local.get $off)(global.get $input_length))(then unreachable))
 (if (i32.eqz (global.get $input_start))(then
  ;; Single-byte suffix tests and empty end slices need no bulk transfer.
  (local.set $last (i32.sub (global.get $input_length)(i32.const 1)))
  (if (i32.ge_u (local.get $off)(local.get $last))(then
   (return (i32.add (i32.add (global.get $request_body_header)(i32.const 12))
                    (i32.sub (local.get $off)(local.get $last))))))
  (global.set $input_start (call $alloc (global.get $input_length)))
  (call $materialize_body (global.get $input_start)(global.get $input_length))))
 (i32.add (global.get $input_start)(local.get $off)))
;; Only operations that propagate a span may use string_span. Ordinary
;; consumers of a pointer must see resident bytes.
(func $string_data (param $s i32)(result i32)
 ;; An aligned header always stores its own bytes inline.
 (if (result i32) (i32.and (local.get $s)(i32.const 4))
  (then (call $resident (call $string_span (local.get $s))))
  (else (i32.add (local.get $s)(i32.const 8)))))
;; The private JS snapshot remains valid after materialization. Use the
;; original body bounds, so reading another argument between the measuring
;; and writing passes cannot change this field's representation.
(func $host_bytes_omitted (param $v i32)(result i32)
 (local $offset i32)(local $length i32)(local $n i32)
 (if (call $js_id (local.get $v))(then (return (i32.const 0))))
 (local.set $offset (i32.sub (call $string_span (local.get $v))(global.get $input_window)))
 (local.set $length (global.get $input_length))
 (if (i32.ge_u (local.get $offset)(local.get $length))(then (return (i32.const 0))))
 (local.set $n (i32.load offset=4 (local.get $v)))
 (select (local.get $n)(i32.const 0)(i32.le_u (local.get $n)(i32.sub (local.get $length)(local.get $offset)))))
(func $put_host_bytes (param $p i32)(param $v i32)(result i32)
 (local $n i32)
 (if (local.tee $n (call $host_bytes_omitted (local.get $v)))(then
  (i32.store (local.get $p)(i32.or (local.get $n)(i32.const 0x80000000)))
  (call $borrow_body (local.get $p)(call $string_span (local.get $v))(local.get $n))
  (return (i32.add (local.get $p)(i32.const 4)))))
 (call $put_string (local.get $p)(local.get $v)))
