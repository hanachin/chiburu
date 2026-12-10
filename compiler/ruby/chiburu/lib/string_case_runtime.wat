(func $vm_case_table (param $mode i32) (result i32 i32)
 {{case_tables}}
 (i32.const 0) (i32.const 0))
(func $vm_case_append (param $cp i32) (param $mode i32) (param $out i32) (result i32)
 (local $table i32) (local $high i32) (local $low i32) (local $mid i32) (local $row i32) (local $n i32)
 (if (i32.eq (local.get $mode) (i32.const 6)) (then (return (call $vm_utf8_write (local.get $cp) (local.get $out)))))
 (if (i32.eq (local.get $mode) (i32.const 5)) (then
  (if (i32.and (i32.ge_u (local.get $cp) (i32.const 65)) (i32.le_u (local.get $cp) (i32.const 90))) (then (local.set $cp (i32.add (local.get $cp) (i32.const 32)))))
  (return (call $vm_utf8_write (local.get $cp) (local.get $out)))))
 (call $vm_case_table (local.get $mode)) (local.set $high) (local.set $table)
 (block $done (loop $search
  (br_if $done (i32.ge_u (local.get $low) (local.get $high)))
  (local.set $mid (i32.div_u (i32.add (local.get $low) (local.get $high)) (i32.const 2)))
  (local.set $row (i32.add (local.get $table) (i32.mul (local.get $mid) (i32.const 20))))
  (if (i32.lt_u (local.get $cp) (i32.load (local.get $row))) (then (local.set $high (local.get $mid)))
  (else (if (i32.gt_u (local.get $cp) (i32.load offset=4 (local.get $row))) (then (local.set $low (i32.add (local.get $mid) (i32.const 1))))
  (else
   (local.set $n (i32.load offset=16 (local.get $row)))
   (if (local.get $n) (then (memory.copy (local.get $out) (i32.load offset=12 (local.get $row)) (local.get $n)) (return (local.get $n))))
   (if (i32.eqz (i32.rem_u (i32.sub (local.get $cp) (i32.load (local.get $row))) (i32.load offset=8 (local.get $row))))
    (then (local.set $cp (i32.add (local.get $cp) (i32.load offset=12 (local.get $row))))))
   (br $done))))) (br $search)))
 (call $vm_utf8_write (local.get $cp) (local.get $out)))
(func $vm_string_unicode_case (param $self i64) (param $mode i32) (result i32 i64 i64)
 (local $n i32) (local $i i32) (local $out i32) (local $j i32) (local $cp i32) (local $width i32) (local $part i32) (local $m i32) (local $binary i32) (local $v i64) (local $ascii i32) (local $turkic i32)
 (local.set $ascii (i32.and (local.get $mode) (i32.const 8)))
 (local.set $turkic (i32.and (local.get $mode) (i32.const 16)))
 (local.set $mode (i32.and (local.get $mode) (i32.const 7)))
 (local.set $n (i32.load offset=32 (i32.wrap_i64 (local.get $self))))
 (local.set $binary (i32.and (i32.load offset=4 (i32.wrap_i64 (local.get $self))) (i32.const 4)))
 (local.set $out (call $alloc (i32.add (i32.const 4) (i32.mul (local.get $n) (i32.const 3)))))
 (block $done (loop $chars
  (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
  (call $vm_string_decode (local.get $self) (local.get $i)) (local.set $width) (local.set $cp)
  (if (i32.lt_s (local.get $cp) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const {{argument_error}})) (i64.const 0))))
  (local.set $m (local.get $mode))
  (if (i32.and (i32.eq (local.get $mode) (i32.const 2)) (i32.ne (local.get $i) (i32.const 0))) (then (local.set $m (i32.const 0))))
  (if (local.get $binary) (then
   (if (i32.lt_u (local.get $cp) (i32.const 128)) (then
    (if (i32.and (i32.ge_u (local.get $cp) (i32.const 65)) (i32.le_u (local.get $cp) (i32.const 90))) (then
     (if (i32.or (i32.eq (local.get $m) (i32.const 0)) (i32.ge_u (local.get $m) (i32.const 3))) (then (local.set $cp (i32.add (local.get $cp) (i32.const 32))))))
    (else (if (i32.and (i32.ge_u (local.get $cp) (i32.const 97)) (i32.le_u (local.get $cp) (i32.const 122))) (then
     (if (i32.and (i32.ge_u (local.get $m) (i32.const 1)) (i32.le_u (local.get $m) (i32.const 3))) (then (local.set $cp (i32.sub (local.get $cp) (i32.const 32)))))))))))
   (i32.store8 (i32.add (local.get $out) (local.get $j)) (local.get $cp)) (local.set $part (i32.const 1)))
  (else
   (if (local.get $turkic) (then
    (if (i32.or (i32.eq (local.get $m) (i32.const 0)) (i32.eq (local.get $m) (i32.const 3))) (then
     (if (i32.eq (local.get $cp) (i32.const 73)) (then (local.set $cp (i32.const 305)) (local.set $m (i32.const 5))))
     (if (i32.eq (local.get $cp) (i32.const 304)) (then (local.set $cp (i32.const 105)) (local.set $m (i32.const 5))))))
    (if (i32.and (i32.ge_u (local.get $m) (i32.const 1)) (i32.le_u (local.get $m) (i32.const 3))) (then
     (if (i32.eq (local.get $cp) (i32.const 105)) (then (local.set $cp (i32.const 304)) (local.set $m (i32.const 5))))
     (if (i32.eq (local.get $cp) (i32.const 305)) (then (local.set $cp (i32.const 73)) (local.set $m (i32.const 6))))))))
   (if (i32.and (i32.ne (local.get $ascii) (i32.const 0)) (i32.ge_u (local.get $cp) (i32.const 128))) (then (local.set $m (i32.const 5))))
   (local.set $part (call $vm_case_append (local.get $cp) (select (i32.const 0) (local.get $m) (i32.eq (local.get $m) (i32.const 3))) (i32.add (local.get $out) (local.get $j))))
   (if (i32.and (i32.eq (local.get $m) (i32.const 3)) (i32.and (i32.eq (local.get $part) (local.get $width))
      (call $bytes_equal (i32.add (local.get $out) (local.get $j)) (i32.add (call $vm_string_data (local.get $self)) (local.get $i)) (local.get $width))))
    (then (local.set $part (call $vm_case_append (local.get $cp) (i32.const 1) (i32.add (local.get $out) (local.get $j))))))))
  (local.set $j (i32.add (local.get $j) (local.get $part))) (local.set $i (i32.add (local.get $i) (local.get $width))) (br $chars)))
 (local.set $v (call $string_copy (local.get $out) (local.get $j)))
 (i32.store offset=4 (i32.wrap_i64 (local.get $v)) (local.get $binary)) (i32.const 0) (local.get $v) (i64.const 0))
