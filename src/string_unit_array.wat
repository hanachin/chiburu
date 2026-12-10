;; mode 0 reads bytes, 1 makes character views, and 2 decodes codepoints.
(func $string_units (param $s i32)(param $mode i32)(result i32)
 (local $left i32)(local $p i32)(local $tag i32)(local $out i32)
 (local $count i32)(local $unit i32)(local $item i32)(local $number i32)
 (local.set $left (i32.load offset=4 (local.get $s)))
 (local.set $p (call $string_data (local.get $s)))
 (local.set $tag (i32.load16_u (local.get $s)))
 (local.set $out (call $array_new (local.get $left)))
 (block $done (loop $next
  (br_if $done (i32.eqz (local.get $left)))
  (local.set $unit (i32.const 1))
  (if (local.get $mode)(then
   (local.set $unit (call $string_unit_width (local.get $p)(local.get $left)(local.get $tag)))))
  (if (result i32) (i32.eq (local.get $mode)(i32.const 1))
   (then (call $string_from_span (local.get $p)(local.get $unit)(local.get $tag)))
   (else
    (local.set $number (i32.load8_u (local.get $p)))
    (if (local.get $mode)(then
     (local.set $number (call $string_unit_code (local.get $p)(local.get $unit)(local.get $tag)))
     (if (i32.lt_s (local.get $number)(i32.const 0))(then (return (i32.const 0))))))
    (call $integer (i64.extend_i32_u (local.get $number)))))
  (local.set $item)
  (call $array_put (local.get $out)(local.get $count)(local.get $item))
  (local.set $count (i32.add (local.get $count)(i32.const 1)))
  (local.set $left (i32.sub (local.get $left)(local.get $unit)))
  (local.set $p (i32.add (local.get $p)(local.get $unit)))
  (br $next)))
 (i32.store offset=4 (local.get $out)(local.get $count))
 (local.get $out))
