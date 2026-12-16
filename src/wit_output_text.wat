;; fetch can retain an immutable JS string. All byte APIs decline.
;; A zero cursor denotes a single string offered before frame allocation.
(func $wit_offer_text (param $s i32)(param $cursor i32)(result i32)
 (local $id i32)
 (if (local.tee $id (call $js_id (local.get $s)))
  (then (return (call $js_response_body (local.get $id)(local.get $cursor)))))
 (i32.const 0))
