(module
 (memory 1)
 @data@
 (func @parameters@ (local $src i32) (local $out i32) (local $token i32) (local $n i32)
       (local $ext i32) (local $offset i32) (local $back i32)
  @initialize@
  (block $done
   (loop $next
    (local.set $token (i32.load8_u (local.get $src)))
    (local.set $src (i32.add (local.get $src) (i32.const 1)))
    (local.set $n (i32.shr_u (local.get $token) (i32.const 4)))
    (if (i32.eq (local.get $n) (i32.const 15)) (then
      (loop $length
        (local.set $ext (i32.load8_u (local.get $src)))
        (local.set $src (i32.add (local.get $src) (i32.const 1)))
        (local.set $n (i32.add (local.get $n) (local.get $ext)))
        (br_if $length (i32.eq (local.get $ext) (i32.const 255))))))
    (memory.copy (local.get $out) (local.get $src) (local.get $n))
    (local.set $src (i32.add (local.get $src) (local.get $n)))
    (local.set $out (i32.add (local.get $out) (local.get $n)))
    (br_if $done (i32.eq (local.get $src) @source_end@))
    (local.set $offset (i32.load8_u (local.get $src)))
    (local.set $src (i32.add (local.get $src) (i32.const 1)))
    (if (i32.eqz (local.get $offset))
      (then
        (local.set $offset (i32.load16_u (local.get $src)))
        (local.set $src (i32.add (local.get $src) (i32.const 2))))
      (else (if (i32.ge_u (local.get $offset) (i32.const 128)) (then
        (local.set $offset (i32.or (i32.and (local.get $offset) (i32.const 127))
          (i32.shl (i32.load8_u (local.get $src)) (i32.const 7))))
        (local.set $src (i32.add (local.get $src) (i32.const 1)))))))
    (local.set $n (i32.and (local.get $token) (i32.const 15)))
    (if (i32.eq (local.get $n) (i32.const 15)) (then
      (loop $length
        (local.set $ext (i32.load8_u (local.get $src)))
        (local.set $src (i32.add (local.get $src) (i32.const 1)))
        (local.set $n (i32.add (local.get $n) (local.get $ext)))
        (br_if $length (i32.eq (local.get $ext) (i32.const 255))))))
    (local.set $n (i32.add (local.get $n) (i32.const 4)))
    (local.set $back (i32.sub (local.get $out) (local.get $offset)))
    (if (i32.ge_u (local.get $offset) (local.get $n))
      (then (memory.copy (local.get $out) (local.get $back) (local.get $n))
            (local.set $out (i32.add (local.get $out) (local.get $n))))
      (else (loop $copy
        (i32.store8 (local.get $out) (i32.load8_u (local.get $back)))
        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        (local.set $back (i32.add (local.get $back) (i32.const 1)))
        (br_if $copy (local.tee $n (i32.sub (local.get $n) (i32.const 1)))))))
    (br $next)))
  @clear@)
)
