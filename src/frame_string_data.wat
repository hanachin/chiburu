(func $init_frame_string (param $out i32) (param $p i32) (param $length i32)
 (local $prefix i32)
 (local.set $prefix (i32.load offset=16 (local.get $p)))
 (local.set $prefix (select (local.get $prefix)(local.get $length)
  (i32.lt_u (local.get $prefix)(local.get $length))))
 (memory.init $source_frame_bytes (local.get $out)(i32.load offset=12 (local.get $p))(local.get $prefix))
 (memory.init $source_frame_bytes (i32.add (local.get $out)(local.get $prefix))
  (i32.load offset=20 (local.get $p))(i32.sub (local.get $length)(local.get $prefix))))
(func $frame_string_data (param $p i32) (result i32)
 (local $out i32) (local $length i32)
 ;; Inline strings are eight-byte aligned. Views and lazy frame descriptors
 ;; start four bytes into an aligned slot and share the body pointer field.
 (if (i32.and (local.get $p)(i32.const 4))(then
  (local.set $out (i32.load offset=8 (local.get $p)))
  ;; A negative body pointer marks a frame whose fragments are still passive.
  (if (i32.lt_s (local.get $out)(i32.const 0))(then
   (local.set $length (i32.load offset=4 (local.get $p)))
   (local.set $out (call $alloc (local.get $length)))
   (call $init_frame_string (local.get $out)(local.get $p)(local.get $length))
   (i32.store offset=8 (local.get $p)(local.get $out))))
  (return (local.get $out))))
 (i32.add (local.get $p)(i32.const 8)))
