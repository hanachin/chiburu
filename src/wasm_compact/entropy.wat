(module
 (memory 1)
 (func (param $src i32) (param $table i32) (param $out i32) (param $size i32)
  (local $symbol i32) (local $offset i32) (local $count i32) (local $entry i32)
  (local $state i32) (local $slot i32) (local $end i32)
  ;; Each slot holds a symbol, its first slot and its frequency.
  (loop $symbols
   (local.set $count (i32.load8_u (local.get $src)))
   (local.set $src (i32.add (local.get $src) (i32.const 1)))
   (if (i32.ge_u (local.get $count) (i32.const 128)) (then
    (local.set $count (i32.or (i32.and (local.get $count) (i32.const 127))
      (i32.shl (i32.load8_u (local.get $src)) (i32.const 7))))
    (local.set $src (i32.add (local.get $src) (i32.const 1)))))
   (if (local.get $count) (then
    (local.set $entry (i32.or (local.get $symbol)
      (i32.or (i32.shl (local.get $offset) (i32.const 8))
              (i32.shl (local.get $count) (i32.const 18)))))
    (loop $slots
     (i32.store (i32.add (local.get $table) (i32.shl (local.get $offset) (i32.const 2))) (local.get $entry))
     (local.set $offset (i32.add (local.get $offset) (i32.const 1)))
     (br_if $slots (local.tee $count (i32.sub (local.get $count) (i32.const 1)))))))
   (br_if $symbols (i32.lt_u (local.tee $symbol (i32.add (local.get $symbol) (i32.const 1))) (i32.const 256))))
  (local.set $state (i32.load (local.get $src)))
  (local.set $src (i32.add (local.get $src) (i32.const 4)))
  (local.set $end (i32.add (local.get $out) (local.get $size)))
  (block $done (loop $next
   (br_if $done (i32.eq (local.get $out) (local.get $end)))
   (local.set $slot (i32.and (local.get $state) (i32.const 1023)))
   (local.set $entry (i32.load (i32.add (local.get $table) (i32.shl (local.get $slot) (i32.const 2)))))
   (i32.store8 (local.get $out) (local.get $entry))
   (local.set $out (i32.add (local.get $out) (i32.const 1)))
   (local.set $state (i32.add (i32.mul (i32.shr_u (local.get $state) (i32.const 10))
                                      (i32.shr_u (local.get $entry) (i32.const 18)))
     (i32.sub (local.get $slot) (i32.and (i32.shr_u (local.get $entry) (i32.const 8)) (i32.const 1023)))))
   (block $ready (loop $more
    (br_if $ready (i32.ge_u (local.get $state) (i32.const 8388608)))
    (local.set $state (i32.or (i32.shl (local.get $state) (i32.const 8)) (i32.load8_u (local.get $src))))
    (local.set $src (i32.add (local.get $src) (i32.const 1)))
    (br $more)))
   (br $next))))
)
