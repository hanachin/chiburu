;; Validate the entire request before exposing slices or calling the Host.
;; Captured fields are usable only when the first result is 1.
(func $returning_request (param $p i32) (param $n i32) (result i32 @FIELD_TYPES@)
 (local $count i32) (local $record i32) (local $name i32) (local $len i32)
 (local $size i32) (local $value i32) (local $slot i32) (local $cell i32) (local $old i32)
 (local $end i32)
 @FIELD_LOCALS@
 (block $status (result i32)
  (block $invalid
   (local.set $end (i32.add (local.get $p) (local.get $n)))
   (call $word (local.get $p) (local.get $end))
   (br_if $invalid (i32.eqz))
   (local.set $p) (local.set $count)
   (br_if $invalid (i32.gt_u (local.get $count) (i32.const 4096)))
   (block $done (loop $next
    (br_if $done (i32.eqz (local.get $count)))
    (local.set $record (local.get $p))
    (call $read_bytes (local.get $p) (local.get $end))
    (br_if $invalid (i32.eqz))
    (local.set $p) (local.set $len) (local.set $name)
    (br_if $invalid (i32.eqz (call $utf8 (local.get $name) (local.get $len))))
    (if (i32.ge_u (local.get $len) (i32.const 5))
     (then
      (br_if $invalid (i32.and (i32.eq (i32.load (local.get $name)) (i32.const 1801675122))
                               (i32.eq (i32.load8_u offset=4 (local.get $name)) (i32.const 46))))))
    (local.set $slot (i32.and (call $hash (local.get $name) (local.get $len)) (i32.const 8191)))
    (block $inserted (loop $probe
     (local.set $cell (i32.add (global.get $table) (i32.shl (local.get $slot) (i32.const 2))))
     (if (i32.eqz (local.tee $old (i32.load (local.get $cell))))
      (then (i32.store (local.get $cell) (local.get $record)) (br $inserted)))
     (if (i32.eq (i32.load (local.get $old)) (local.get $len))
      (then
       (br_if $invalid (call $equal_bytes (i32.add (local.get $old) (i32.const 4)) (local.get $name) (local.get $len)))))
     (local.set $slot (i32.and (i32.add (local.get $slot) (i32.const 1)) (i32.const 8191)))
     (br $probe)))
    (call $read_bytes (local.get $p) (local.get $end))
    (br_if $invalid (i32.eqz))
    (local.set $p) (local.set $size) (local.set $value)
    @CAPTURE@
    (local.set $count (i32.sub (local.get $count) (i32.const 1)))
    (br $next)))
   (call $read_bytes (local.get $p) (local.get $end))
   (br_if $invalid (i32.eqz))
   (local.set $p) (drop) (drop)
   (br $status (i32.eq (local.get $p) (local.get $end))))
  (i32.const 0))
 @FIELD_RESULTS@)
