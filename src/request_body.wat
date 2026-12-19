;; Build a borrowing String for a slice or a binary view of the input.
;; Its layout matches the fixed request body header: a lazy view link,
;; then a tag, a length, and a pointer into the input buffer.
(func $request_body (param $p i32) (param $n i32) (param $tag i32) (result i32)
 (local $slot i32)
 (local.set $slot (call $alloc (i32.const 16)))
 (i32.store (local.get $slot) (i32.const 0))
 (i32.store offset=4 (local.get $slot) (local.get $tag))
 (i32.store offset=8 (local.get $slot) (local.get $n))
 (i32.store offset=12 (local.get $slot) (local.get $p))
 (i32.add (local.get $slot) (i32.const 4)))

(func $binary_request_body (param $body i32) (result i32)
 (local $cache i32) (local $view i32)
 (local.set $cache (i32.sub (local.get $body) (i32.const 4)))
 (if (i32.eqz (local.tee $view (i32.load (local.get $cache))))
  (then
   (local.set $view (call $request_body (; BORROW_SPAN ;) (call $string_data (local.get $body))
     (i32.load offset=4 (local.get $body)) (i32.const 1027)))
   (i32.store (local.get $cache) (local.get $view))))
 (local.get $view))
