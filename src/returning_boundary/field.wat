(func $returning_field (param $name i32) (param $len i32) (param $mode i32) (result i64)
 (local $slot i32) (local $record i32) (local $value i32)
 (local.set $slot (i32.and (call $hash (local.get $name) (local.get $len)) (i32.const 8191)))
 (loop $probe
  (local.set $record (i32.load (i32.add (global.get $table) (i32.shl (local.get $slot) (i32.const 2)))))
  (if (i32.eqz (local.get $record)) (then (return (i64.const 0))))
  (if (i32.eq (i32.load (local.get $record)) (local.get $len))
   (then
    (if (call $equal_bytes (i32.add (local.get $record) (i32.const 4)) (local.get $name) (local.get $len))
     (then
      (local.set $value (i32.add (i32.add (local.get $record) (i32.const 4)) (local.get $len)))
      (return (call $returning_pack (i32.add (local.get $value) (i32.const 4))
        (i32.load (local.get $value)) (local.get $mode)))))))
  (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (i32.const 8191)))
  (br $probe))
 unreachable)
