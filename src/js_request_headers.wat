;; Only consult Fetch for HTTP_* keys missing from the validated input.
;; The host checks the whole name and any explicit overrides.
(func $deferred_header (param $name i32)(param $n i32)(param $encoding i32)(result i32)
 (local $text externref)(local $s i32)(local $probe i32)
 (if (i32.le_u (local.get $n)(i32.const 5))(then (return (i32.const 0))))
 (if (i32.ne (i32.load (local.get $name))(i32.const 0x50545448))(then (return (i32.const 0))))
 (local.set $probe (i32.lt_s (local.get $encoding)(i32.const 0)))
 (local.set $text (call $request_header
   (call $js_decode_ref (i32.sub (i32.const 0)(local.get $name))(local.get $n))(local.get $probe)))
 (if (i32.eqz (call $bi_test (local.get $text)))(then (return (i32.const 0))))
 (if (local.get $probe)(then (return (i32.const 1))))
 (local.set $s (call $js_spill (local.get $text)(i32.const -1)))
 (i32.store8 offset=1 (local.get $s)(local.get $encoding))
 (local.get $s))
