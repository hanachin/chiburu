;; Port of compiler/ruby/chiburu/lib/string_web_aot.wat.
;; String data and slices use the shared native String storage ABI.
(func $web_string_slice (param $s i32)(param $start i32)(param $length i32)(result i32)
 (call $string_from_span (i32.add (call $string_data (local.get $s))(local.get $start))
  (local.get $length)(i32.load16_u (local.get $s))))

;; mruby's character count groups a UTF-8 lead byte and its continuations
;; even when they encode an invalid Unicode scalar.
(func $web_trim_span (param $start i32)(param $end i32)(param $count i32)(result i32)
 (local $p i32)(local $next i32)(local $limit i32)(local $lead i32)
 (local.set $p (local.get $start))
 (block $done (loop $characters
  (br_if $done (i32.or (i32.eqz (local.get $count))(i32.eq (local.get $p)(local.get $end))))
  (local.set $lead (i32.load8_u (local.get $p)))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))
  (local.set $count (i32.sub (local.get $count)(i32.const 1)))
  (block $invalid
   (br_if $invalid (i32.gt_u (i32.sub (local.get $lead)(i32.const 192))(i32.const 55)))
   (local.set $next (local.get $p))
   (local.set $limit (i32.add (local.get $p)(i32.add (i32.const 1)
    (i32.add (i32.ge_u (local.get $lead)(i32.const 224))(i32.ge_u (local.get $lead)(i32.const 240))))))
   (br_if $invalid (i32.gt_u (local.get $limit)(local.get $end)))
   (loop $continuations
    (br_if $invalid (i32.ne (i32.and (i32.load8_u (local.get $next))(i32.const 192))(i32.const 128)))
    (local.set $next (i32.add (local.get $next)(i32.const 1)))
    (br_if $continuations (i32.lt_u (local.get $next)(local.get $limit))))
   (local.set $p (local.get $next)))
  (br $characters)))
 (i32.sub (local.get $p)(local.get $start)))

(func $web_string_trim (param $s i32)(param $mode i32)(result i32)
 (local $data i32)(local $start i32)(local $end i32)(local $length i32)
 ;; JS_TRIM
 (local.set $data (call $string_data (local.get $s)))
 (local.set $end (i32.load offset=4 (local.get $s)))
 (if (i32.and (local.get $mode)(i32.const 1))(then
  (block $left_done (loop $left
   (br_if $left_done (i32.eq (local.get $start)(local.get $end)))
   (br_if $left_done (i32.eqz (call $space
    (i32.load8_u (i32.add (local.get $data)(local.get $start))))))
   (local.set $start (i32.add (local.get $start)(i32.const 1)))
   (br $left)))))
 (if (i32.and (local.get $mode)(i32.const 2))(then
  (block $right_done (loop $right
   (br_if $right_done (i32.eq (local.get $start)(local.get $end)))
   (br_if $right_done (i32.eqz (call $trim_byte
    (i32.load8_u (i32.sub (i32.add (local.get $data)(local.get $end))(i32.const 1))))))
   (local.set $end (i32.sub (local.get $end)(i32.const 1)))
   (br $right)))))
 (local.set $length (i32.sub (local.get $end)(local.get $start)))
 ;; Copying trim passes the byte count as a character count in mruby.
 (if (i32.and (i32.eq (i32.load16_u (local.get $s))(i32.const 3))
      (i32.and (i32.ne (i32.and (local.get $mode)(i32.const 4))(i32.const 0))
       (i32.ne (local.get $end)(i32.load offset=4 (local.get $s)))))(then
  (local.set $length (call $web_trim_span (i32.add (local.get $data)(local.get $start))
   (i32.add (local.get $data)(i32.load offset=4 (local.get $s)))(local.get $length)))))
 (call $web_string_slice (local.get $s)(local.get $start)(local.get $length)))

;; The Ruby methods compare a character slice with the pattern. The byte
;; comparison is enough when the pattern ends on a character boundary.
(func $web_string_edge_matches (param $s i32)(param $p i32)(param $suffix i32)(result i32)
 (local $size i32)(local $start i32)
 (if (i32.eqz (call $contains (local.get $s)(local.get $p)(local.get $suffix)))
  (then (return (i32.const 0))))
 (if (call $ascii (local.get $p))(then (return (i32.const 1))))
 (if (i32.ne (i32.load16_u (local.get $s))(i32.load16_u (local.get $p)))
  (then (return (i32.const 0))))
 (if (i32.or (i32.ne (i32.load16_u (local.get $s))(i32.const 3))(call $valid_string (local.get $p)))
  (then (return (i32.const 1))))
 (local.set $size (call $characters (local.get $p)))
 (if (local.get $suffix)(then
  (local.set $start (i32.sub (call $characters (local.get $s))(local.get $size)))
  (if (i32.lt_s (local.get $start)(i32.const 0))(then (return (i32.const 0))))))
 (call $eq (local.get $p)
  (call $char_slice (local.get $s)(i64.extend_i32_u (local.get $start))
   (i64.extend_i32_u (local.get $size))(i32.const 0))))

(func $web_string_delete_edge (param $s i32)(param $p i32)(param $suffix i32)(result i32)
 (local $n i32)(local $removed i32)
 (local.set $n (i32.load offset=4 (local.get $s)))
 (if (call $web_string_edge_matches (local.get $s)(local.get $p)(local.get $suffix))
  (then (local.set $removed (i32.load offset=4 (local.get $p)))))
 (call $web_string_slice (local.get $s)
  (select (i32.const 0)(local.get $removed)(local.get $suffix))
  (i32.sub (local.get $n)(local.get $removed))))
