;; JS owns immutable strings. Each Ruby object owns its mutable header.
;; The reserved prefix exceeds the 64 MiB address limit and cannot alias
;; an embedded body (negative prefix) or a frame-view offset.
(func $js_id (param $s i32) (result i32)
 (if (i32.and (local.get $s)(i32.const 4))(then
  (if (i32.eq (i32.load (i32.sub (local.get $s)(i32.const 4)))(i32.const 0x40000000))(then
   (return (i32.load offset=8 (local.get $s)))))))
 (i32.const 0))
(func $js_header (param $id i32)(param $n i32)(param $tag i32)(result i32)
 (local $p i32)
 (local.set $p (call $alloc (i32.const 16)))
 (i32.store (local.get $p)(i32.const 0x40000000))
 (i32.store offset=4 (local.get $p)(local.get $tag))
 (i32.store offset=8 (local.get $p)(local.get $n))
 (i32.store offset=12 (local.get $p)(local.get $id))
 (i32.add (local.get $p)(i32.const 4)))
(func $string_data (param $s i32)(result i32)
 (local $id i32)(local $p i32)(local $n i32)
 (if (local.tee $id (call $js_id (local.get $s)))(then
  (local.set $n (i32.load offset=4 (local.get $s)))
  (local.set $p (call $alloc (local.get $n)))
  (call $js_write (local.get $id)(local.get $p)(local.get $n))
  (i32.store offset=8 (local.get $s)(local.get $p))
  (i32.store (i32.sub (local.get $s)(i32.const 4))(i32.const 0))
  (return (local.get $p))))
 (call $byte_string_data (local.get $s)))
(func $host_text_valid (param $s i32)(result i32)
 (if (call $js_id (local.get $s))(then (return (i32.const 1))))
 (call $utf8 (call $string_data (local.get $s))(i32.load offset=4 (local.get $s))))
(func $put_host_text (param $p i32)(param $s i32)(result i32)
 (local $id i32)
 (if (local.tee $id (call $js_id (local.get $s)))(then
  (i32.store (local.get $p)(i32.or (local.get $id)(i32.const 0x80000000)))
  ;; Reserve canonical width so size bounds and failure order remain unchanged.
  (return (i32.add (i32.add (local.get $p)(i32.const 4))(i32.load offset=4 (local.get $s))))))
 (call $put_string (local.get $p)(local.get $s)))
(func $js_compare (param $a i32)(param $b i32)(result i32)
 (local $left i32)(local $right i32)
 (local.set $left (call $js_id (local.get $a)))
 (local.set $right (call $js_id (local.get $b)))
 (if (local.get $left)(then
  (if (local.get $right)(then (return (call $js_equal (local.get $left)(local.get $right)))))
  (return (call $js_equal_bytes (local.get $left)(call $byte_string_data (local.get $b))(i32.load offset=4 (local.get $b))))))
 (call $js_equal_bytes (local.get $right)(call $byte_string_data (local.get $a))(i32.load offset=4 (local.get $a))))
(func $js_join (param $a i32)(param $b i32)(result i32)
 (local $left i32)(local $right i32)
 (if (i32.or (i32.ne (i32.load16_u (local.get $a))(i32.const 3))
             (i32.ne (i32.load16_u (local.get $b))(i32.const 3)))(then (return (i32.const 0))))
 (local.set $left (call $js_id (local.get $a)))
 (local.set $right (call $js_id (local.get $b)))
 (if (local.get $left)(then
  (if (local.get $right)(then (return (call $js_concat (local.get $left)(local.get $right)))))
  (return (call $js_concat_bytes (local.get $left)(call $byte_string_data (local.get $b))(i32.load offset=4 (local.get $b))(i32.const 0)))))
 (if (local.get $right)(then
  (return (call $js_concat_bytes (local.get $right)(call $byte_string_data (local.get $a))(i32.load offset=4 (local.get $a))(i32.const 1)))))
 (i32.const 0))
