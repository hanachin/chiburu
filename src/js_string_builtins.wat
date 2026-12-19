(func $js_keep_ref (param $text externref)(param $bytes i32)(result i32)
 (if (i32.gt_s (local.get $bytes)(i32.const 67108864))(then (unreachable)))
 (call $js_spill (local.get $text)(local.get $bytes)))
(func $js_equal_bytes (param $id i32)(param $ptr i32)(param $width i32)(result i32)
 (call $bi_equals (call $js_get (local.get $id))(call $js_decode_ref (local.get $ptr)(local.get $width))))
(func $js_ref (param $s i32)(result externref)
 (local $id i32)
 (if (local.tee $id (call $js_id (local.get $s)))(then (return (call $js_get (local.get $id)))))
 (call $js_decode_ref (call $js_operand (local.get $s))(i32.load offset=4 (local.get $s))))
(func $js_compare (param $a i32)(param $b i32)(result i32)
 ;; At least one operand has a JS string. Malformed inline bytes decode to null.
 (call $bi_equals (call $js_ref (local.get $a))(call $js_ref (local.get $b))))
(func $js_join_utf8 (param $a i32)(param $b i32)(result i32)
 (local $left externref)(local $right externref)
 (local.set $left (call $js_ref (local.get $a)))
 (local.set $right (call $js_ref (local.get $b)))
 (if (i32.eqz (i32.and (call $bi_test (local.get $left))(call $bi_test (local.get $right))))
   (then (return (i32.const 0))))
 (call $js_keep_ref (call $bi_concat (local.get $left)(local.get $right))
   (i32.add (i32.load offset=4 (local.get $a))(i32.load offset=4 (local.get $b)))))

(func $js_space (param $c i32)(result i32)
 (i32.or (i32.eq (local.get $c)(i32.const 32))
  (i32.le_u (i32.sub (local.get $c)(i32.const 9))(i32.const 4))))
(func $js_trim_unchanged (param $id i32)(param $mode i32)(result i32)
 (local $text externref)(local $units i32)(local $last i32)
 (local.set $text (call $js_get (local.get $id)))
 (local.set $units (call $bi_length (local.get $text)))
 (if (i32.eqz (local.get $units))(then (return (i32.const 1))))
 (if (i32.and (local.get $mode)(i32.const 1))(then
   (if (call $js_space (call $bi_unit (local.get $text)(i32.const 0)))(then (return (i32.const 0))))))
 (if (i32.and (local.get $mode)(i32.const 2))(then
   (local.set $last (call $bi_unit (local.get $text)(i32.sub (local.get $units)(i32.const 1))))
   (if (i32.or (i32.eqz (local.get $last))(call $js_space (local.get $last)))(then (return (i32.const 0))))))
 (i32.const 1))

;; A fresh JS result keeps the source's Ruby encoding. The byte width
;; can be supplied directly for ASCII slices and ASCII-only trimming.
(func $js_derived (param $s i32)(param $text externref)(param $bytes i32)(result i32)
 (local $out i32)
 (local.set $out (call $js_keep_ref (local.get $text)(local.get $bytes)))
 (if (i32.lt_s (local.get $bytes)(i32.const 0))(then
  (local.set $bytes (call $js_size (local.get $out)))))
 (local.set $out (call $js_result (local.get $out)(local.get $bytes)(i32.const 3)))
 (i32.store16 (local.get $out)(i32.load16_u (local.get $s)))
 (local.get $out))

;; Trimming only removes ASCII, so the difference in UTF-16 units is
;; exactly the number of UTF-8 bytes removed. Preserve the Ruby encoding.
(func $js_trim (param $s i32)(param $mode i32)(result i32)
 (local $src externref)(local $dst externref)(local $bytes i32)
 (local.set $src (call $js_get (call $js_id (local.get $s))))
 (local.set $bytes (i32.load offset=4 (local.get $s)))
 (if (i32.ne (i32.load16_u (local.get $s))(i32.const 3))(then
  (local.set $mode (i32.and (local.get $mode)(i32.const 3)))))
 (local.set $dst (call $trim_ref (local.get $mode)(local.get $bytes)(local.get $src)))
 (local.set $bytes (i32.sub (local.get $bytes)
  (i32.sub (call $bi_length (local.get $src))(call $bi_length (local.get $dst)))))
 (call $js_derived (local.get $s)(local.get $dst)(local.get $bytes)))

;; Ruby indexes Unicode code points, substring indexes UTF-16 units.
;; Only well-formed strings can enter the table. Never split a pair.
(func $js_advance (param $text externref)(param $offset i32)(param $count i32)(result i32)
 (block $end (loop $next
   (br_if $end (i32.eqz (local.get $count)))
   (local.set $offset (i32.add (i32.add (local.get $offset)(i32.const 1))
     (i32.gt_u (call $bi_point (local.get $text)(local.get $offset))(i32.const 65535))))
   (local.set $count (i32.sub (local.get $count)(i32.const 1)))
   (br $next)))
 (local.get $offset))
(func $js_slice (param $s i32)(param $id i32)(param $first i64)(param $count i64)(param $single i32)(result i32)
 (local $len i64)(local $text externref)(local $begin i32)(local $end i32)
 (local.set $text (call $js_get (local.get $id)))
 (local.set $len (i64.extend_i32_u (if (result i32)(i32.shr_u (local.get $id)(i32.const 30))
    (then (call $bi_length (local.get $text)))(else (call $js_chars (local.get $id))))))
 (if (i64.lt_s (local.get $first)(i64.const 0))(then
   (local.set $first (i64.add (local.get $first)(local.get $len)))))
 (if (i32.or (i64.gt_u (local.get $first)(local.get $len))(i64.lt_s (local.get $count)(i64.const 0)))
   (then (return (i32.const 0))))
 (if (i32.and (local.get $single)(i64.eq (local.get $first)(local.get $len)))(then (return (i32.const 0))))
 (if (i64.gt_u (local.get $count)(i64.sub (local.get $len)(local.get $first)))(then
   (local.set $count (i64.sub (local.get $len)(local.get $first)))))
 (if (i64.eq (local.get $count)(local.get $len))(then
  (return (call $js_copy (local.get $s)(i32.load16_u (local.get $s))))))
 (local.set $begin (i32.wrap_i64 (local.get $first)))
 (local.set $end (i32.wrap_i64 (local.get $count)))
 (if (i32.eq (call $bi_length (local.get $text))(i32.wrap_i64 (local.get $len)))
  (then (local.set $end (i32.add (local.get $begin)(local.get $end))))
  (else
   (local.set $begin (call $js_advance (local.get $text)(i32.const 0)(local.get $begin)))
   (local.set $end (call $js_advance (local.get $text)(local.get $begin)(local.get $end)))))
 (call $js_derived (local.get $s)(call $bi_substring (local.get $text)(local.get $begin)(local.get $end))
  (select (i32.wrap_i64 (local.get $count))(i32.const -1)(i32.shr_u (local.get $id)(i32.const 30)))))

(func $js_equal_literal (param $a i32)(param $b i32)(param $text externref)(result i32)
 (if (i32.le_u (local.get $a)(i32.const 24))(then (return (i32.const 0))))
 (if (i32.and (i32.eq (i32.load8_u (local.get $a))(i32.const 3))(call $js_only (local.get $a)))
   (then
    (if (i32.ne (i32.load offset=4 (local.get $a))(i32.load offset=4 (local.get $b)))(then (return (i32.const 0))))
    (if (i32.ne (i32.load16_u (local.get $a))(i32.const 3))(then
     (if (i32.eqz (call $ascii (local.get $a)))(then (return (i32.const 0))))))
    (return (call $bi_equals (call $js_get (call $js_id (local.get $a)))(local.get $text)))))
 (call $eq (local.get $a)(local.get $b)))
(func $js_equal_literal_left (param $a i32)(param $b i32)(param $text externref)(result i32)
 (call $js_equal_literal (local.get $b)(local.get $a)(local.get $text)))

;; A text value is (byte-backed Ruby object or zero, UTF-8 width, externref).
;; A nonzero object can also have a known literal ref. A zero object always
;; denotes a valid, immutable JS string and does not consume a wire ID.
(func $js_bytes (param $s i32)(result i32 i32 externref)(local $none externref)
 (local.get $s)(i32.load offset=4 (local.get $s))(local.get $none))
;; A required Rack slot already has a validated record and UTF-8 width.
;; Inline bytes can be malformed. Only those need a normal byte header.
(func $js_field_width (param $cell i32)(param $count i32)(result i32)
 (local $n i32)(local $total i64)
 (local.set $n (i32.load (i32.load (local.get $cell))))
 (if (i32.lt_s (local.get $n)(i32.const 0))(then
   (local.set $n (i32.load offset=4 (local.get $cell)))))
 (local.set $total (i64.mul (i64.extend_i32_u (local.get $n))(i64.extend_i32_u (local.get $count))))
 (if (i64.gt_u (local.get $total)(i64.const 67108864))(then (unreachable)))
 (i32.wrap_i64 (local.get $total)))
(func $js_field_length (param $cell i32)(result i32)
 (local $word i32)
 (local.set $word (i32.load (i32.load (local.get $cell))))
 (if (i32.lt_s (local.get $word)(i32.const 0))(then
   (if (i32.and (local.get $word)(i32.const 0x40000000))(then
     (return (i32.load offset=4 (local.get $cell)))))
   (return (call $js_chars (call $js_field (i32.load (local.get $cell))(local.get $word))))))
 (call $js_count (call $js_input (local.get $cell))))
(func $js_input (param $cell i32)(result i32 i32 externref)
 (local $p i32)(local $word i32)
 (local.set $p (i32.load (local.get $cell)))
 (local.set $word (i32.load (local.get $p)))
 (if (i32.lt_s (local.get $word)(i32.const 0))(then
   (return (i32.const 0)(i32.load offset=4 (local.get $cell))
     (call $js_get (call $js_field (local.get $p)(local.get $word))))))
 (call $js_bytes (call $string_from_span (i32.add (local.get $p)(i32.const 4))
   (local.get $word)(i32.const 3))))
(func $js_seed (param $s i32)(param $text externref)(result i32 i32 externref)
 (local.get $s)(i32.load offset=4 (local.get $s))(local.get $text))
(func $js_finish (param $s i32)(param $n i32)(param $text externref)(result i32)
 (if (local.get $s)(then (return (local.get $s))))
 (call $js_result (call $js_keep_ref (local.get $text)(local.get $n))(local.get $n)(i32.const 3)))
(func $js_add_width (param $n i32)(param $m i32)(result i32)
 (local.set $n (i32.add (local.get $n)(local.get $m)))
 (if (i32.gt_u (local.get $n)(i32.const 67108864))(then (unreachable)))
 (local.get $n))
(func $js_count (param $s i32)(param $n i32)(param $text externref)(result i32)
 (local $i i32)(local $len i32)(local $chars i32)
 (if (local.get $s)(then (return (call $characters (local.get $s)))))
 (local.set $len (call $bi_length (local.get $text)))
 (if (i32.eq (local.get $len)(local.get $n))(then (return (local.get $n))))
 (block $done (loop $next
   (br_if $done (i32.ge_u (local.get $i)(local.get $len)))
   (local.set $i (i32.add (i32.add (local.get $i)(i32.const 1))
     (i32.gt_u (call $bi_point (local.get $text)(local.get $i))(i32.const 65535))))
   (local.set $chars (i32.add (local.get $chars)(i32.const 1)))
   (br $next)))
 (local.get $chars))
;; Only a single final chunk can transfer before frame allocation. Charge
;; its actual width first. Byte APIs decline and retain the canonical body.
(func $js_reply (param $s i32)(param $n i32)(param $text externref)(param $size i32)(result i32 i32)
 (if (local.get $s)(then (return (local.get $s)(local.get $n))))
 (if (i32.le_u (local.get $n)(i32.sub (i32.const 1048576)(local.get $size)))(then
  (if (call $js_response_ref (local.get $text)(local.get $n))
   (then (return (i32.const 40)(i32.const 0))))))
 (call $js_finish (local.get $s)(local.get $n)(local.get $text))(local.get $n))
(func $js_extend (param $a i32)(param $n i32)(param $left externref)
 (param $b i32)(param $m i32)(param $right externref)(result i32 i32 externref)
 (local $size i32)
 (block $bytes
  (if (local.get $b)(then
    (br_if $bytes (i32.ne (i32.load16_u (local.get $b))(i32.const 3)))))
  (if (local.get $a)(then
   (br_if $bytes (i32.ne (i32.load16_u (local.get $a))(i32.const 3)))
   (if (local.get $b)(then
    (br_if $bytes (i32.eqz (i32.or (call $js_only (local.get $a))(call $js_only (local.get $b)))))))
   (if (i32.eqz (call $bi_test (local.get $left)))(then
    (local.set $left (call $js_ref (local.get $a)))
    (br_if $bytes (i32.eqz (call $bi_test (local.get $left))))))))
  (if (local.get $b)(then
   (if (i32.eqz (call $bi_test (local.get $right)))(then
    (local.set $right (call $js_ref (local.get $b)))
    (br_if $bytes (i32.eqz (call $bi_test (local.get $right))))))))
  (local.set $size (call $js_add_width (local.get $n)(local.get $m)))
  (return (i32.const 0)(local.get $size)(call $bi_concat (local.get $left)(local.get $right))))
 (call $js_bytes (call $concat
   (call $js_finish (local.get $a)(local.get $n)(local.get $left))
   (call $js_finish (local.get $b)(local.get $m)(local.get $right)))))
