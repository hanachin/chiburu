;; Ruby's visible String#hash uses 32-bit FNV-1.
(func $string_hash (param $string i32)(result i32)
 (local $p i32)(local $end i32)(local $hash i32)
 (local.set $p (call $string_data (local.get $string)))
 (local.set $end (i32.add (local.get $p)(i32.load offset=4 (local.get $string))))
 (local.set $hash (i32.const 0x811c9dc5))
 (block $done (loop $byte
  (br_if $done (i32.eq (local.get $p)(local.get $end)))
  (local.set $hash (i32.xor (i32.mul (local.get $hash)(i32.const 0x01000193))(i32.load8_u (local.get $p))))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))
  (br $byte)))
 (call $integer (i64.extend_i32_u (local.get $hash))))
