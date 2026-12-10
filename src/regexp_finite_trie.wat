(func $compact_finite_match (param $s i32) (param $table i32) (param $newline i32)
                            (param $spans i32) (result i32)
 (local $data i32)(local $length i32)(local $position i32)
 (local $row i32)(local $edges i32)(local $byte i32)
 (local.set $data (call $string_data (local.get $s)))
 (local.set $length (i32.load offset=4 (local.get $s)))
 (local.set $row (i32.add (local.get $table) (i32.load16_u offset=4 (local.get $table))))
 (block $missing (loop $next
  (if (i32.eqz (local.tee $edges (i32.load8_u (local.get $row))))
   (then
    (if (i32.ne (local.get $position) (local.get $length)) (then
     (br_if $missing (i32.eqz (local.get $newline)))
     (br_if $missing (i32.ne (i32.add (local.get $position)(i32.const 1)) (local.get $length)))
     (br_if $missing (i32.ne (i32.load8_u (i32.add (local.get $data)(local.get $position))) (i32.const 10)))))
    (return (call $finite_result (i32.const 0) (local.get $position) (local.get $spans)))))
  (br_if $missing (i32.eq (local.get $position) (local.get $length)))
  (local.set $byte (i32.load8_u (i32.add (local.get $data)(local.get $position))))
  (local.set $position (i32.add (local.get $position) (i32.const 1)))
  (local.set $row (i32.add (local.get $row) (i32.const 1)))
  (loop $scan
   (if (i32.eq (local.get $byte) (i32.load8_u (local.get $row)))
    (then
     (local.set $row (i32.add (local.get $table) (i32.load16_u offset=1 (local.get $row))))
     (br $next)))
   (local.set $row (i32.add (local.get $row) (i32.const 3)))
   (br_if $scan (local.tee $edges (i32.sub (local.get $edges) (i32.const 1)))))))
 (i32.const 0))
