;; Hash the eight little-endian bytes of a represented mruby Integer.
(func $collection_integer_hash (param $bits i64) (result i32)
 (local $hash i32) (local $byte i32)
 (local.set $hash (i32.const 0x811c9dc5))
 (loop $bytes
  (local.set $hash (i32.xor (i32.mul (local.get $hash) (i32.const 0x01000193))
   (i32.and (i32.wrap_i64 (local.get $bits)) (i32.const 255))))
  (local.set $bits (i64.shr_u (local.get $bits) (i64.const 8)))
  (br_if $bytes (i32.lt_u
   (local.tee $byte (i32.add (local.get $byte) (i32.const 1))) (i32.const 8))))
 (local.get $hash))
