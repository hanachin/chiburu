;; Use the same FNV-1a bucket and equality checks as runtime_hash_lookup.
;; The Hash can grow or change between reads. Use its current bucket array.
(func $runtime_hash_literal_lookup (param $hash i32)(param $key i32)
 (param $digest i32)(param $contains i32)(result i32)
 (local $entry i32)
 (local.set $entry (i32.load (i32.add (i32.load offset=12 (local.get $hash))
  (i32.shl (i32.and (local.get $digest)
   (i32.sub (i32.load offset=8 (local.get $hash))(i32.const 1)))(i32.const 2)))))
 (block $miss (loop $entries
  (br_if $miss (i32.eqz (local.get $entry)))
  (if (call $eq (local.get $key)(i32.load offset=4 (local.get $entry)))
   (then (return (if (result i32) (local.get $contains)
    (then (call $bool (i32.const 1)))
    (else (i32.load offset=8 (local.get $entry)))))))
  (local.set $entry (i32.load (local.get $entry)))
  (br $entries)))
 (if (result i32) (local.get $contains)
  (then (call $bool (i32.const 0)))
  (else (i32.const 0))))
