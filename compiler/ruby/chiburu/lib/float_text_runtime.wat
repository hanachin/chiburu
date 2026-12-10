;; Exact binary64 round-trip interval conversion. Unsigned integers use 40
;; little-endian 32-bit limbs (1280 bits). All finite binary64 intermediates
;; fit below 1140 bits. Helpers neither allocate nor call guest/Host code.
;; One 1024-byte workspace is shared by these synchronous, non-reentrant calls.
(global $vm_float_workspace (mut i32) (i32.const 0))
(func $vm_decimal_set (param $p i32) (param $x i64)
 (memory.fill (local.get $p) (i32.const 0) (i32.const 160)) (i64.store (local.get $p) (local.get $x)))
(func $vm_decimal_mul (param $p i32) (param $m i64)
 (local $i i32) (local $carry i64) (local $x i64)
 (loop $limbs
  (local.set $x (i64.add (i64.mul (i64.extend_i32_u (i32.load (i32.add (local.get $p) (i32.mul (local.get $i) (i32.const 4))))) (local.get $m)) (local.get $carry)))
  (i32.store (i32.add (local.get $p) (i32.mul (local.get $i) (i32.const 4))) (i32.wrap_i64 (local.get $x)))
  (local.set $carry (i64.shr_u (local.get $x) (i64.const 32)))
  (local.set $i (i32.add (local.get $i) (i32.const 1))) (br_if $limbs (i32.lt_u (local.get $i) (i32.const 40))))
 (if (i64.ne (local.get $carry) (i64.const 0)) (then unreachable)))
(func $vm_decimal_shift (param $p i32) (param $bits i32)
 (local $i i32) (local $q i32) (local $r i32) (local $j i32) (local $x i64)
 (local.set $q (i32.shr_u (local.get $bits) (i32.const 5))) (local.set $r (i32.and (local.get $bits) (i32.const 31))) (local.set $i (i32.const 40))
 (loop $limbs
  (local.set $i (i32.sub (local.get $i) (i32.const 1))) (local.set $j (i32.sub (local.get $i) (local.get $q))) (local.set $x (i64.const 0))
  (if (i32.ge_s (local.get $j) (i32.const 0)) (then
   (local.set $x (i64.shl (i64.extend_i32_u (i32.load (i32.add (local.get $p) (i32.mul (local.get $j) (i32.const 4))))) (i64.extend_i32_u (local.get $r))))
   (if (i32.and (i32.ne (local.get $r) (i32.const 0)) (i32.gt_s (local.get $j) (i32.const 0))) (then
    (local.set $x (i64.or (local.get $x) (i64.shr_u (i64.extend_i32_u (i32.load (i32.add (local.get $p) (i32.mul (i32.sub (local.get $j) (i32.const 1)) (i32.const 4))))) (i64.extend_i32_u (i32.sub (i32.const 32) (local.get $r))))))))))
  (i32.store (i32.add (local.get $p) (i32.mul (local.get $i) (i32.const 4))) (i32.wrap_i64 (local.get $x))) (br_if $limbs (local.get $i))))
(func $vm_decimal_compare (param $a i32) (param $b i32) (result i32)
 (local $i i32) (local $x i32) (local $y i32) (local.set $i (i32.const 40))
 (loop $limbs
  (local.set $i (i32.sub (local.get $i) (i32.const 1)))
  (local.set $x (i32.load (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 4)))))
  (local.set $y (i32.load (i32.add (local.get $b) (i32.mul (local.get $i) (i32.const 4)))))
  (if (i32.ne (local.get $x) (local.get $y)) (then (return (select (i32.const -1) (i32.const 1) (i32.lt_u (local.get $x) (local.get $y))))))
  (br_if $limbs (local.get $i))) (i32.const 0))
(func $vm_decimal_sub (param $a i32) (param $b i32)
 (local $i i32) (local $borrow i64) (local $x i64) (local $y i64)
 (loop $limbs
  (local.set $x (i64.extend_i32_u (i32.load (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 4))))))
  (local.set $y (i64.add (i64.extend_i32_u (i32.load (i32.add (local.get $b) (i32.mul (local.get $i) (i32.const 4))))) (local.get $borrow)))
  (i32.store (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 4))) (i32.wrap_i64 (i64.sub (local.get $x) (local.get $y))))
  (local.set $borrow (i64.extend_i32_u (i64.lt_u (local.get $x) (local.get $y))))
  (local.set $i (i32.add (local.get $i) (i32.const 1))) (br_if $limbs (i32.lt_u (local.get $i) (i32.const 40)))))
(func $vm_decimal_add (param $out i32) (param $a i32) (param $b i32)
 (local $i i32) (local $carry i64) (local $x i64)
 (loop $limbs
  (local.set $x (i64.add (local.get $carry) (i64.add (i64.extend_i32_u (i32.load (i32.add (local.get $a) (i32.mul (local.get $i) (i32.const 4))))) (i64.extend_i32_u (i32.load (i32.add (local.get $b) (i32.mul (local.get $i) (i32.const 4))))))))
  (i32.store (i32.add (local.get $out) (i32.mul (local.get $i) (i32.const 4))) (i32.wrap_i64 (local.get $x)))
  (local.set $carry (i64.shr_u (local.get $x) (i64.const 32)))
  (local.set $i (i32.add (local.get $i) (i32.const 1))) (br_if $limbs (i32.lt_u (local.get $i) (i32.const 40)))))
(func $vm_float_copy_digits (param $out i32) (param $digits i32) (param $start i32) (param $count i32)
 (local $i i32)
 (loop $digits (if (i32.lt_u (local.get $i) (local.get $count)) (then
  (i32.store8 (i32.add (local.get $out) (local.get $i)) (i32.add (i32.const 48) (i32.load8_u (i32.add (local.get $digits) (i32.add (local.get $start) (local.get $i))))))
  (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $digits)))))
(func $vm_float_render (param $digits i32) (param $n i32) (param $k i32) (param $negative i32) (param $out i32) (result i64)
 (local $j i32) (local $point i32) (local $exponent i32)
 (if (local.get $negative) (then (i32.store8 (local.get $out) (i32.const 45)) (local.set $j (i32.const 1))))
 (local.set $point (i32.add (local.get $k) (i32.const 1)))
 (if (i32.or (i32.lt_s (local.get $k) (i32.const -4)) (i32.and (i32.ge_s (local.get $k) (i32.const 15)) (i32.ge_s (local.get $point) (local.get $n)))) (then
  (call $vm_float_copy_digits (i32.add (local.get $out) (local.get $j)) (local.get $digits) (i32.const 0) (i32.const 1))
  (i32.store8 (i32.add (local.get $out) (i32.add (local.get $j) (i32.const 1))) (i32.const 46)) (local.set $j (i32.add (local.get $j) (i32.const 2)))
  (if (i32.eq (local.get $n) (i32.const 1)) (then (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.const 48)) (local.set $j (i32.add (local.get $j) (i32.const 1))))
  (else (call $vm_float_copy_digits (i32.add (local.get $out) (local.get $j)) (local.get $digits) (i32.const 1) (i32.sub (local.get $n) (i32.const 1))) (local.set $j (i32.add (local.get $j) (i32.sub (local.get $n) (i32.const 1))))))
  (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.const 101))
  (i32.store8 offset=1 (i32.add (local.get $out) (local.get $j)) (select (i32.const 45) (i32.const 43) (i32.lt_s (local.get $k) (i32.const 0))))
  (local.set $j (i32.add (local.get $j) (i32.const 2))) (local.set $exponent (select (i32.sub (i32.const 0) (local.get $k)) (local.get $k) (i32.lt_s (local.get $k) (i32.const 0))))
  (if (i32.ge_u (local.get $exponent) (i32.const 100)) (then
   (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.add (i32.const 48) (i32.div_u (local.get $exponent) (i32.const 100))))
   (local.set $j (i32.add (local.get $j) (i32.const 1))) (local.set $exponent (i32.rem_u (local.get $exponent) (i32.const 100)))))
  (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.add (i32.const 48) (i32.div_u (local.get $exponent) (i32.const 10))))
  (i32.store8 offset=1 (i32.add (local.get $out) (local.get $j)) (i32.add (i32.const 48) (i32.rem_u (local.get $exponent) (i32.const 10)))) (local.set $j (i32.add (local.get $j) (i32.const 2))))
 (else (if (i32.le_s (local.get $point) (i32.const 0)) (then
  (i32.store16 (i32.add (local.get $out) (local.get $j)) (i32.const 11824)) (local.set $j (i32.add (local.get $j) (i32.const 2)))
  (memory.fill (i32.add (local.get $out) (local.get $j)) (i32.const 48) (i32.sub (i32.const 0) (local.get $point))) (local.set $j (i32.sub (local.get $j) (local.get $point)))
  (call $vm_float_copy_digits (i32.add (local.get $out) (local.get $j)) (local.get $digits) (i32.const 0) (local.get $n)) (local.set $j (i32.add (local.get $j) (local.get $n))))
 (else (if (i32.lt_s (local.get $point) (local.get $n)) (then
  (call $vm_float_copy_digits (i32.add (local.get $out) (local.get $j)) (local.get $digits) (i32.const 0) (local.get $point)) (local.set $j (i32.add (local.get $j) (local.get $point)))
  (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.const 46)) (local.set $j (i32.add (local.get $j) (i32.const 1)))
  (call $vm_float_copy_digits (i32.add (local.get $out) (local.get $j)) (local.get $digits) (local.get $point) (i32.sub (local.get $n) (local.get $point))) (local.set $j (i32.add (local.get $j) (i32.sub (local.get $n) (local.get $point)))))
 (else
  (call $vm_float_copy_digits (i32.add (local.get $out) (local.get $j)) (local.get $digits) (i32.const 0) (local.get $n)) (local.set $j (i32.add (local.get $j) (local.get $n)))
  (memory.fill (i32.add (local.get $out) (local.get $j)) (i32.const 48) (i32.sub (local.get $point) (local.get $n))) (local.set $j (i32.add (local.get $j) (i32.sub (local.get $point) (local.get $n))))
  (i32.store16 (i32.add (local.get $out) (local.get $j)) (i32.const 12334)) (local.set $j (i32.add (local.get $j) (i32.const 2)))))))))
 (call $string_copy (local.get $out) (local.get $j)))
(func $vm_float_bits_text (param $bits i64) (result i64)
 (local $sign i32) (local $exponent i32) (local $frac i64) (local $mantissa i64) (local $e i32) (local $even i32)
 (local $base i32) (local $r i32) (local $s i32) (local $low i32) (local $high i32) (local $temp i32) (local $twice i32) (local $digits i32) (local $out i32)
 (local $k i32) (local $n i32) (local $d i32) (local $cmp i32) (local $lo i32) (local $hi i32) (local $i i32)
 (local.set $sign (i32.wrap_i64 (i64.shr_u (local.get $bits) (i64.const 63))))
 (local.set $exponent (i32.wrap_i64 (i64.and (i64.shr_u (local.get $bits) (i64.const 52)) (i64.const 2047))))
 (local.set $frac (i64.and (local.get $bits) (i64.const 4503599627370495)))
 (if (i32.eq (local.get $exponent) (i32.const 2047)) (then
  (if (i64.ne (local.get $frac) (i64.const 0)) (then (return {{float_nan_text}})))
  (return (if (result i64) (local.get $sign) (then {{float_negative_infinity_text}}) (else {{float_infinity_text}})))))
 (if (i32.and (i32.eqz (local.get $exponent)) (i64.eqz (local.get $frac))) (then
  (return (if (result i64) (local.get $sign) (then {{float_negative_zero_text}}) (else {{float_zero_text}})))))
 (local.set $base (global.get $vm_float_workspace))
 (if (i32.eqz (local.get $base)) (then (local.set $base (call $alloc (i32.const 1024))) (global.set $vm_float_workspace (local.get $base))))
 (local.set $r (local.get $base)) (local.set $s (i32.add (local.get $base) (i32.const 160))) (local.set $low (i32.add (local.get $base) (i32.const 320))) (local.set $high (i32.add (local.get $base) (i32.const 480)))
 (local.set $temp (i32.add (local.get $base) (i32.const 640))) (local.set $twice (i32.add (local.get $base) (i32.const 800))) (local.set $digits (i32.add (local.get $base) (i32.const 960))) (local.set $out (i32.add (local.get $base) (i32.const 992)))
 (local.set $mantissa (local.get $frac)) (local.set $e (i32.const -1074))
 (if (local.get $exponent) (then (local.set $mantissa (i64.or (local.get $mantissa) (i64.const 4503599627370496))) (local.set $e (i32.sub (local.get $exponent) (i32.const 1075)))))
 (local.set $even (i64.eqz (i64.and (local.get $mantissa) (i64.const 1))))
 (call $vm_decimal_set (local.get $s) (i64.const 1)) (call $vm_decimal_set (local.get $low) (i64.const 1))
 (if (i32.and (i64.eqz (local.get $frac)) (i32.gt_u (local.get $exponent) (i32.const 1))) (then
  (call $vm_decimal_set (local.get $r) (i64.shl (local.get $mantissa) (i64.const 2))) (call $vm_decimal_set (local.get $high) (i64.const 2)) (local.set $e (i32.sub (local.get $e) (i32.const 2))))
 (else
  (call $vm_decimal_set (local.get $r) (i64.shl (local.get $mantissa) (i64.const 1))) (call $vm_decimal_set (local.get $high) (i64.const 1)) (local.set $e (i32.sub (local.get $e) (i32.const 1)))))
 (if (i32.ge_s (local.get $e) (i32.const 0)) (then
  (call $vm_decimal_shift (local.get $r) (local.get $e)) (call $vm_decimal_shift (local.get $low) (local.get $e)) (call $vm_decimal_shift (local.get $high) (local.get $e)))
 (else (call $vm_decimal_shift (local.get $s) (i32.sub (i32.const 0) (local.get $e)))))
 (loop $small (if (i32.lt_s (call $vm_decimal_compare (local.get $r) (local.get $s)) (i32.const 0)) (then
  (call $vm_decimal_mul (local.get $r) (i64.const 10)) (call $vm_decimal_mul (local.get $low) (i64.const 10)) (call $vm_decimal_mul (local.get $high) (i64.const 10)) (local.set $k (i32.sub (local.get $k) (i32.const 1))) (br $small))))
 (loop $large
  (memory.copy (local.get $temp) (local.get $s) (i32.const 160)) (call $vm_decimal_mul (local.get $temp) (i64.const 10))
  (if (i32.ge_s (call $vm_decimal_compare (local.get $r) (local.get $temp)) (i32.const 0)) (then
   (memory.copy (local.get $s) (local.get $temp) (i32.const 160)) (local.set $k (i32.add (local.get $k) (i32.const 1))) (br $large))))
 (block $done (loop $produce
  (local.set $d (i32.const 0))
  (loop $quotient (if (i32.ge_s (call $vm_decimal_compare (local.get $r) (local.get $s)) (i32.const 0)) (then
   (call $vm_decimal_sub (local.get $r) (local.get $s)) (local.set $d (i32.add (local.get $d) (i32.const 1))) (br $quotient))))
  (local.set $cmp (call $vm_decimal_compare (local.get $r) (local.get $low)))
  (local.set $lo (i32.or (i32.lt_s (local.get $cmp) (i32.const 0)) (i32.and (local.get $even) (i32.eqz (local.get $cmp)))))
  (call $vm_decimal_add (local.get $temp) (local.get $r) (local.get $high)) (local.set $cmp (call $vm_decimal_compare (local.get $temp) (local.get $s)))
  (local.set $hi (i32.or (i32.gt_s (local.get $cmp) (i32.const 0)) (i32.and (local.get $even) (i32.eqz (local.get $cmp)))))
  (if (i32.or (local.get $lo) (local.get $hi)) (then
   (memory.copy (local.get $twice) (local.get $r) (i32.const 160)) (call $vm_decimal_mul (local.get $twice) (i64.const 2)) (local.set $cmp (call $vm_decimal_compare (local.get $twice) (local.get $s)))
   (if (i32.and (local.get $hi) (i32.or (i32.eqz (local.get $lo)) (i32.or (i32.gt_s (local.get $cmp) (i32.const 0)) (i32.and (i32.eqz (local.get $cmp)) (i32.and (local.get $d) (i32.const 1)))))) (then (local.set $d (i32.add (local.get $d) (i32.const 1)))))
   (i32.store8 (i32.add (local.get $digits) (local.get $n)) (local.get $d)) (local.set $n (i32.add (local.get $n) (i32.const 1))) (br $done)))
  (i32.store8 (i32.add (local.get $digits) (local.get $n)) (local.get $d)) (local.set $n (i32.add (local.get $n) (i32.const 1)))
  (if (i32.ge_u (local.get $n) (i32.const 17)) (then unreachable))
  (call $vm_decimal_mul (local.get $r) (i64.const 10)) (call $vm_decimal_mul (local.get $low) (i64.const 10)) (call $vm_decimal_mul (local.get $high) (i64.const 10)) (br $produce)))
 (if (i32.eq (local.get $d) (i32.const 10)) (then
  (local.set $i (i32.sub (local.get $n) (i32.const 1))) (i32.store8 (i32.add (local.get $digits) (local.get $i)) (i32.const 0))
  (block $carry_done (loop $carry
   (if (i32.eqz (local.get $i)) (then
    (memory.copy (i32.add (local.get $digits) (i32.const 1)) (local.get $digits) (local.get $n)) (i32.store8 (local.get $digits) (i32.const 1)) (local.set $n (i32.add (local.get $n) (i32.const 1))) (local.set $k (i32.add (local.get $k) (i32.const 1))) (br $carry_done)))
   (local.set $i (i32.sub (local.get $i) (i32.const 1))) (local.set $d (i32.add (i32.load8_u (i32.add (local.get $digits) (local.get $i))) (i32.const 1)))
   (if (i32.eq (local.get $d) (i32.const 10)) (then (i32.store8 (i32.add (local.get $digits) (local.get $i)) (i32.const 0)) (br $carry)))
   (i32.store8 (i32.add (local.get $digits) (local.get $i)) (local.get $d))))))
 (loop $trim (if (i32.and (i32.gt_u (local.get $n) (i32.const 1)) (i32.eqz (i32.load8_u (i32.add (local.get $digits) (i32.sub (local.get $n) (i32.const 1)))))) (then (local.set $n (i32.sub (local.get $n) (i32.const 1))) (br $trim))))
 (call $vm_float_render (local.get $digits) (local.get $n) (local.get $k) (local.get $sign) (local.get $out)))
