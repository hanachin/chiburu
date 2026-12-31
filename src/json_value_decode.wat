;; The payload uses one byte for a tag and little-endian lengths and integers.
;; The reader returns a Ruby pointer, the next input position, and success.
(func $read_json_value (param $p i32)(param $end i32)(param $depth i32)(result i32 i32 i32)
 (local $tag i32)(local $size i32)(local $out i32)(local $i i32)
 (local $value i32)(local $key i32)(local $ok i32)(local $number i64)
 (block $bad
  (br_if $bad (i32.or (i32.ge_u (local.get $p)(local.get $end))(i32.gt_u (local.get $depth)(i32.const 32))))
  (local.set $tag (i32.load8_u (local.get $p)))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))
  (if (i32.eqz (local.get $tag))(then (return (i32.const 0)(local.get $p)(i32.const 1))))
  (if (i32.le_u (local.get $tag)(i32.const 2))(then
   (return (call $bool (i32.eq (local.get $tag)(i32.const 2)))(local.get $p)(i32.const 1))))
  (if (i32.eq (local.get $tag)(i32.const 3))(then
   (br_if $bad (i32.lt_u (i32.sub (local.get $end)(local.get $p))(i32.const 8)))
   (local.set $number (i64.load (local.get $p)))
   (br_if $bad (i64.gt_u (i64.add (local.get $number)(i64.const 1152921504606846976))(i64.const 2305843009213693951)))
   (return (call $integer (local.get $number))(i32.add (local.get $p)(i32.const 8))(i32.const 1))))
  (if (i32.eq (local.get $tag)(i32.const 5))(then
   (call $read_host_text (local.get $p)(local.get $end))
   (local.set $ok)(local.set $p)(local.set $value)
   (br_if $bad (i32.eqz (local.get $ok)))
   (return (local.get $value)(local.get $p)(i32.const 1))))
  (br_if $bad (i32.and (i32.ne (local.get $tag)(i32.const 6))(i32.ne (local.get $tag)(i32.const 7))))
  (call $word (local.get $p)(local.get $end))
  (local.set $ok)(local.set $p)(local.set $size)
  (br_if $bad (i32.or (i32.eqz (local.get $ok))(i32.gt_u (local.get $size)(i32.const 4096))))
  (local.set $out (if (result i32) (i32.eq (local.get $tag)(i32.const 6))
   ;; A decoded Array may become a shared stack on its first edit.
   ;; Even an empty Array needs one word for the future stack pointer.
   (then (call $array_new (i32.or (local.get $size)(i32.eqz (local.get $size))))) (else (call $runtime_hash_new))))
  (block $done (loop $next
   (br_if $done (i32.eq (local.get $i)(local.get $size)))
   (if (i32.eq (local.get $tag)(i32.const 7))(then
    (br_if $bad (i32.ge_u (local.get $p)(local.get $end)))
    (br_if $bad (i32.ne (i32.load8_u (local.get $p))(i32.const 5)))
    (call $read_host_text (i32.add (local.get $p)(i32.const 1))(local.get $end))
    (local.set $ok)(local.set $p)(local.set $key)
    (br_if $bad (i32.eqz (local.get $ok)))
    ;; JSON_OBJECT_KEY
   ))
   (call $read_json_value (local.get $p)(local.get $end)(i32.add (local.get $depth)(i32.const 1)))
   (local.set $ok)(local.set $p)(local.set $value)
   (br_if $bad (i32.eqz (local.get $ok)))
   (if (i32.eq (local.get $tag)(i32.const 6))
    (then (call $array_put (local.get $out)(local.get $i)(local.get $value)))
    (else (drop (call $runtime_hash_put (local.get $out)(local.get $key)(local.get $value)(i32.const 1)))))
   (local.set $i (i32.add (local.get $i)(i32.const 1)))
   (br $next)))
  (if (i32.eq (local.get $tag)(i32.const 6))
   (then (i32.store offset=4 (local.get $out)(local.get $size))))
  (return (local.get $out)(local.get $p)(i32.const 1)))
 (i32.const 0)(local.get $p)(i32.const 0))
