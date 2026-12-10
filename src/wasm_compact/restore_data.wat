(module
 (memory 1)
 (func (param $destination i32) (param $length i32) (param $stride i32)
  (local $out i32) (local $end i32)
  (local.set $out (i32.add (local.get $destination) (local.get $stride)))
  (local.set $end (i32.add (local.get $destination) (local.get $length)))
  (loop $next
   (i32.store8 (local.get $out)
    (i32.add (i32.load8_u (local.get $out)) (i32.load8_u (local.get $destination))))
   (local.set $destination (i32.add (local.get $destination) (i32.const 1)))
   (br_if $next (i32.lt_u
    (local.tee $out (i32.add (local.get $out) (i32.const 1))) (local.get $end)))))
 (func (param $destination i32) (param $length i32) (param $stride i32)
  (local $src i32) (local $out i32) (local $end i32) (local $lane i32)
  (local.set $src (i32.const @scratch@))
  (memory.copy (local.get $src) (local.get $destination) (local.get $length))
  (local.set $end (i32.add (local.get $destination) (local.get $length)))
  (loop $lanes
   (local.set $out (i32.add (local.get $destination) (local.get $lane)))
   (loop $lane_bytes
    (i32.store8 (local.get $out) (i32.load8_u (local.get $src)))
    (local.set $src (i32.add (local.get $src) (i32.const 1)))
    (br_if $lane_bytes (i32.lt_u
     (local.tee $out (i32.add (local.get $out) (local.get $stride))) (local.get $end))))
   (br_if $lanes (i32.lt_u
    (local.tee $lane (i32.add (local.get $lane) (i32.const 1))) (local.get $stride))))
  (memory.fill (i32.const @scratch@) (i32.const 0) (local.get $length))))
