;; Array#pack has checked the range of the code point before this call.
(func $pack_unicode (param $cp i32) (result i32)
 (local $out i32)
 (local.set $out (call $alloc_string (i32.const 12)))
 (i32.store (local.get $out) (i32.const 3))
 (i32.store offset=4 (local.get $out)
  (call $utf8_encode (local.get $cp) (call $owned_string_data (local.get $out))))
 (local.get $out))
