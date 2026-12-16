;; Convert stack-backed arrays once per pass, including shared stack handles.
(func $wit_output_dense (param $array i32)(result i32)
 (if (i32.eq (i32.load8_u (local.get $array))(i32.const 8))
  (then (local.set $array (i32.load offset=8 (local.get $array)))))
 (call $array_dense (local.get $array)))
;; A header join includes an LF between items and treats nil as empty.
(func $wit_output_measure_chunks (param $array i32) (param $limit i32)
 (param $header i32) (param $check_encoding i32) (result i32)
 (local $i i32) (local $count i32) (local $size i32) (local $n i32)
 (local $item i32) (local $mode i32)
 (local.set $array (call $wit_output_dense (local.get $array)))
 (local.set $count (i32.load offset=4 (local.get $array)))
 (local.set $mode (i32.const -1))
 (block $done (loop $measure
  (br_if $done (i32.eq (local.get $i)(local.get $count)))
  (local.set $item (call $array_item (local.get $array)(local.get $i)))
  (local.set $n (i32.and (local.get $header)(i32.ne (local.get $i)(i32.const 0))))
  (if (local.get $item)
   (then
    (if (i32.ne (call $class_bit (local.get $item))(i32.const 8))
     (then (return (i32.const -1))))
    (local.set $n (i32.add (local.get $n)(i32.load offset=4 (local.get $item))))
    (if (local.get $check_encoding)
     (then
      (local.set $mode (call $wit_output_mode (local.get $mode)(local.get $item)))
      (if (i32.eq (local.get $mode)(i32.const -2))(then (return (i32.const -1)))))))
   (else
    (if (i32.eqz (local.get $header))(then (return (i32.const -1))))))
  (if (i32.gt_u (local.get $n)(i32.sub (local.get $limit)(local.get $size)))
   (then (return (i32.const -1))))
  (local.set $size (i32.add (local.get $size)(local.get $n)))
  (local.set $i (i32.add (local.get $i)(i32.const 1)))
  (br $measure)))
 (local.get $size))

(func $wit_output_copy_chunks (param $p i32) (param $array i32) (param $header i32) (result i32)
 (local $i i32) (local $count i32) (local $item i32) (local $n i32)
 (local.set $array (call $wit_output_dense (local.get $array)))
 (local.set $count (i32.load offset=4 (local.get $array)))
 (block $done (loop $copy
  (br_if $done (i32.eq (local.get $i)(local.get $count)))
  (if (i32.and (local.get $header)(i32.ne (local.get $i)(i32.const 0)))
   (then
    (i32.store8 (local.get $p)(i32.const 10))
    (local.set $p (i32.add (local.get $p)(i32.const 1)))))
  (local.set $item (call $array_item (local.get $array)(local.get $i)))
  (if (local.get $item)
   (then
    (local.set $n (i32.load offset=4 (local.get $item)))
    (block $copied
     (if (i32.eqz (local.get $header))(then
      (br_if $copied (call $wit_offer_text (local.get $item)(local.get $p)))))
     (memory.copy (local.get $p)(call $string_data (local.get $item))(local.get $n))
     (local.set $p (i32.add (local.get $p)(local.get $n))))))
  (local.set $i (i32.add (local.get $i)(i32.const 1)))
  (br $copy)))
 (local.get $p))
