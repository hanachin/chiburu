;; The failure branch has established that the string contains a non-ASCII byte.
(func $octet_hex_digit (param $digit i32) (result i32)
 (i32.add (local.get $digit)
  (select (i32.const 48) (i32.const 55) (i32.lt_u (local.get $digit) (i32.const 10)))))
(func $non_ascii_octet (param $string i32) (result i32)
 (local $source i32) (local $end i32) (local $byte i32) (local $result i32)(local $data i32)
 (local.set $source (call $string_data (local.get $string)))
 (local.set $end (i32.add (local.get $source) (i32.load offset=4 (local.get $string))))
 (block $found
  (loop $scan
   (if (i32.ge_u (local.get $source) (local.get $end)) (then unreachable))
   (local.set $byte (i32.load8_u (local.get $source)))
   (br_if $found (i32.ge_u (local.get $byte) (i32.const 128)))
   (local.set $source (i32.add (local.get $source) (i32.const 1)))
   (br $scan)))
 (local.set $result (call $alloc_string (i32.const 14)))
 (i32.store (local.get $result) (i32.const 1027)) ;; String, ASCII-8BIT
 (i32.store offset=4 (local.get $result) (i32.const 6))
 (local.set $data (call $owned_string_data (local.get $result)))
 (i32.store8 (local.get $data) (i32.const 34)) ;; quote
 (i32.store8 offset=1 (local.get $data) (i32.const 92)) ;; backslash
 (i32.store8 offset=2 (local.get $data) (i32.const 120)) ;; x
 (i32.store8 offset=3 (local.get $data) (call $octet_hex_digit (i32.shr_u (local.get $byte) (i32.const 4))))
 (i32.store8 offset=4 (local.get $data) (call $octet_hex_digit (i32.and (local.get $byte) (i32.const 15))))
 (i32.store8 offset=5 (local.get $data) (i32.const 34))
 (local.get $result))
