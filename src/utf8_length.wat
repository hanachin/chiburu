;; For a complete, proven UTF-8 span each 10xxxxxx byte contributes one
;; fewer character. Masking bit 7 in every lane excludes cross-byte carries.
(func $utf8_length (param $s i32)(result i32)
 (local $count i32)(local $p i32)(local $end i32)(local $word i64)
 ;; JS_CHARACTERS
 (local.set $count (i32.load offset=4 (local.get $s)))
 (local.set $p (call $string_data (local.get $s)))
 (local.set $end (i32.add (local.get $p)(local.get $count)))
 (block $tail (loop $words
  (br_if $tail (i32.lt_u (i32.sub (local.get $end)(local.get $p))(i32.const 8)))
  (local.set $word (i64.load align=1 (local.get $p)))
  (local.set $count (i32.sub (local.get $count)(i32.wrap_i64 (i64.popcnt
   (i64.and (i64.and (local.get $word)(i64.const 0x8080808080808080))
    (i64.xor (i64.shl (local.get $word)(i64.const 1))(i64.const -1)))))))
  (local.set $p (i32.add (local.get $p)(i32.const 8)))
  (br $words)))
 (block $done (loop $bytes
  (br_if $done (i32.eq (local.get $p)(local.get $end)))
  (local.set $count (i32.sub (local.get $count)
   (i32.eq (i32.and (i32.load8_u (local.get $p))(i32.const 192))(i32.const 128))))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))
  (br $bytes)))
 (local.get $count))
