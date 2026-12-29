;; fetch can retain an immutable JS string. All byte APIs decline.
;; A zero cursor denotes a single string offered before frame allocation.
(func $wit_offer_text (param $s i32)(param $cursor i32)(result i32)
 (local $id i32)
 (if (local.tee $id (call $js_id (local.get $s)))
  (then (return (call $js_response_body (local.get $id)(local.get $cursor)))))
 (i32.const 0))
;; Only a single final chunk can transfer before frame allocation. Charge
;; its actual width first. Byte APIs decline and retain the canonical body.
(func $js_reply (param $s i32)(param $n i32)(param $text externref)(param $size i32)(result i32 i32)
 (if (local.get $s)(then (return (local.get $s)(local.get $n))))
 (if (i32.le_u (local.get $n)(i32.sub (i32.const 1048576)(local.get $size)))(then
  (if (call $js_response_ref (local.get $text)(local.get $n))
   (then (return (i32.const 40)(i32.const 0))))))
 (call $js_finish (local.get $s)(local.get $n)(local.get $text))(local.get $n))
