;; Both literal slots and computed reads share the original Ruby String.
;; Keep this cache separate from the Ruby writes which shadow the input.
(global $request_cache (mut i32) (i32.const 0))
(func $read_field (param $key i32)(param $encoding i32)(result i32)
 (local $entry i32)(local $p i32)(local $n i32)(local $value i32)
 (if (i32.eqz (global.get $request_cache))(then
  (global.set $request_cache (call $runtime_hash_new))))
 (if (local.tee $entry (call $runtime_hash_find (global.get $request_cache)(local.get $key)))
  (then (return (i32.load offset=8 (local.get $entry)))))
 (local.set $p (call $string_data (local.get $key)))
 (local.set $n (i32.load offset=4 (local.get $key)))
 (local.set $value (call $lookup (local.get $p)(local.get $n)
   (call $hash (local.get $p)(local.get $n))(local.get $encoding)))
 ;; A positive membership probe carries no String, so never cache it as one.
 (if (i32.ge_s (local.get $encoding)(i32.const 0))(then
  (drop (call $runtime_hash_put (global.get $request_cache)(local.get $key)(local.get $value)(i32.const 0)))))
 (local.get $value))
