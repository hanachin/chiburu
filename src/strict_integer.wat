;; Kernel.Integer consumes the entire input, unlike String#to_i.
;; nil denotes invalid syntax, false denotes a magnitude outside int61.
;; Both are private results of the conversion, checked at the Ruby send.
(func $integer_space (param $c i32) (result i32)
 (i32.or (i32.eq (local.get $c)(i32.const 32))
         (i32.le_u (i32.sub (local.get $c)(i32.const 9))(i32.const 4))))
(func $parse_integer (param $v i32) (param $base i32) (param $strict i32) (result i32)
 (local $p i32)(local $end i32)(local $negative i32)(local $c i32)(local $prefix i32)
 (local $previous i32)(local $overflow i32)(local $digit i64)(local $n i64)
 (local $radix i64)(local $threshold i64)(local $remainder i64)(local $limit i64)
 (local.set $p (call $string_data (local.get $v)))
 (local.set $end (i32.add (local.get $p)(i32.load offset=4 (local.get $v))))
 (block $start (loop $leading
  (if (i32.eq (local.get $p)(local.get $end))(then (return (i32.const 0))))
  (local.set $c (i32.load8_u (local.get $p)))
  (br_if $start (i32.eqz (call $integer_space (local.get $c))))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))(br $leading)))
 (if (local.get $strict)(then (block $stop (loop $trailing
  (br_if $stop (i32.eqz (call $integer_space (i32.load8_u (i32.sub (local.get $end)(i32.const 1))))))
  (local.set $end (i32.sub (local.get $end)(i32.const 1)))(br $trailing)))))
 (local.set $negative (i32.eq (local.get $c)(i32.const 45)))
 (if (i32.or (local.get $negative)(i32.eq (local.get $c)(i32.const 43)))
  (then (local.set $p (i32.add (local.get $p)(i32.const 1)))
   (if (i32.eq (local.get $p)(local.get $end))(then (return (i32.const 0))))
   (local.set $c (i32.load8_u (local.get $p)))))
 (if (i32.eq (local.get $c)(i32.const 48))(then
  (if (i32.gt_u (i32.sub (local.get $end)(local.get $p))(i32.const 1))(then
   (local.set $c (i32.or (i32.load8_u offset=1 (local.get $p))(i32.const 32)))
   (if (i32.eq (local.get $c)(i32.const 120))(then (local.set $prefix (i32.const 16))))
   (if (i32.eq (local.get $c)(i32.const 98))(then (local.set $prefix (i32.const 2))))
   (if (i32.eq (local.get $c)(i32.const 111))(then (local.set $prefix (i32.const 8))))
   (if (i32.eq (local.get $c)(i32.const 100))(then (local.set $prefix (i32.const 10))))))
  (if (i32.lt_s (local.get $base)(i32.const 1))(then
   (local.set $base (select (local.get $prefix)(i32.const 8)(local.get $prefix)))))
  (if (i32.eq (local.get $base)(local.get $prefix))(then
   (local.set $p (i32.add (local.get $p)(i32.const 2)))))))
 (if (i32.lt_s (local.get $base)(i32.const 1))(then
  (local.set $base (select (i32.sub (i32.const 0)(local.get $base))(i32.const 10)
                           (i32.lt_s (local.get $base)(i32.const -1))))
  (if (i32.gt_u (local.get $base)(i32.const 36))(then (return (i32.const 0))))))
 (local.set $radix (i64.extend_i32_u (local.get $base)))
 (local.set $limit (i64.add (i64.const 1152921504606846975)(i64.extend_i32_u (local.get $negative))))
 (local.set $threshold (i64.div_u (local.get $limit)(local.get $radix)))
 (local.set $remainder (i64.rem_u (local.get $limit)(local.get $radix)))
 (block $done (loop $digits
  (br_if $done (i32.eq (local.get $p)(local.get $end)))
  (local.set $c (i32.load8_u (local.get $p)))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))
  (if (i32.eq (local.get $c)(i32.const 95))(then
   (if (i32.eqz (local.get $previous))(then (br_if $done (i32.eqz (local.get $strict)))(return (i32.const 0))))
   (local.set $previous (i32.const 0))(br $digits)))
  (local.set $previous (i32.const 1))
  (if (i32.le_u (i32.sub (local.get $c)(i32.const 48))(i32.const 9))
   (then (local.set $c (i32.sub (local.get $c)(i32.const 48))))
   (else
    (local.set $c (i32.sub (i32.or (local.get $c)(i32.const 32))(i32.const 97)))
    (if (i32.ge_u (local.get $c)(i32.const 26))(then (br_if $done (i32.eqz (local.get $strict)))(return (i32.const 0))))
    (local.set $c (i32.add (local.get $c)(i32.const 10)))))
  (if (i32.ge_u (local.get $c)(local.get $base))(then (br_if $done (i32.eqz (local.get $strict)))(return (i32.const 0))))
  ;; Continue checking syntax after overflow so an invalid suffix still raises ArgumentError.
  (br_if $digits (local.get $overflow))
  (local.set $digit (i64.extend_i32_u (local.get $c)))
  (if (i32.or (i64.gt_u (local.get $n)(local.get $threshold))
       (i32.and (i64.eq (local.get $n)(local.get $threshold))(i64.gt_u (local.get $digit)(local.get $remainder))))
   (then (local.set $overflow (i32.const 1)))
   (else (local.set $n (i64.add (i64.mul (local.get $n)(local.get $radix))(local.get $digit)))))
  (br $digits)))
 (if (i32.and (local.get $strict)(i32.eqz (local.get $previous)))(then (return (i32.const 0))))
 (if (local.get $overflow)(then (return (i32.const 8))))
 (call $integer (select (i64.sub (i64.const 0)(local.get $n))(local.get $n)(local.get $negative))))
