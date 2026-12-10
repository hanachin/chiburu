;; A separate helper keeps the existing upper/lowercase applications unchanged.
(func $ascii_case_variant (param $s i32)(param $swap i32)(result i32)
 (local $out i32)(local $first i32)(local $p i32)(local $end i32)(local $byte i32)(local $expected i32)
 ;; A span copy can borrow the bytes. These writes need a new owned payload.
 (local.set $out (call $string (call $string_data (local.get $s))(i32.load offset=4 (local.get $s))))
 (i32.store (local.get $out)(i32.load16_u (local.get $s)))
 (local.set $p (local.tee $first (call $owned_string_data (local.get $out))))
 (local.set $end (i32.add (local.get $p)(i32.load offset=4 (local.get $out))))
 (block $done (loop $next
  (br_if $done (i32.eq (local.get $p)(local.get $end)))
  (local.set $byte (i32.load8_u (local.get $p)))
  (local.set $expected
   (if (result i32) (local.get $swap)
    (then (i32.and (local.get $byte)(i32.const 32)))
    (else (select (i32.const 32)(i32.const 0)(i32.eq (local.get $p)(local.get $first))))))
  (if (i32.and
   (i32.le_u (i32.sub (i32.or (local.get $byte)(i32.const 32))(i32.const 97))(i32.const 25))
   (i32.eq (i32.and (local.get $byte)(i32.const 32))(local.get $expected)))
   (then (i32.store8 (local.get $p)(i32.xor (local.get $byte)(i32.const 32)))))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))
  (br $next)))
 (local.get $out))
