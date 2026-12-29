;; Return (logical width, packed width) on both passes. Only the first
;; consumes the WIT budget, only the second advances the destination.
(func $write_json_value (param $v i32)(param $p i32)(param $limit i32)(param $depth i32)(result i32 i32)
 (local $tag i32)(local $count i32)(local $size i32)(local $part i32)(local $span i32)(local $packed i32)
 (local $item i32)(local $entry i32)(local $i i32)(local $key i32)
 (block $bad
  (br_if $bad (i32.or (i32.eqz (local.get $limit))(i32.gt_s (local.get $depth)(i32.const 32))))
  (if (i32.eqz (local.get $v))(then
   (if (local.get $p)(then (i32.store8 (local.get $p)(i32.const 0))))
   (return (i32.const 1)(i32.const 1))))
  (if (i32.or (i32.eq (local.get $v)(i32.const 8))(i32.eq (local.get $v)(i32.const 24)))(then
   (if (local.get $p)(then
    (i32.store8 (local.get $p)(select (i32.const 2)(i32.const 1)(call $truth (local.get $v))))))
   (return (i32.const 1)(i32.const 1))))
  (local.set $tag (i32.load8_u (local.get $v)))
  (if (i32.eq (local.get $tag)(i32.const 1))(then
   (br_if $bad (i32.lt_u (local.get $limit)(i32.const 9)))
   (if (local.get $p)(then
    (i32.store8 (local.get $p)(i32.const 3))
    (i64.store offset=1 (local.get $p)(i64.load offset=8 (local.get $v)))))
   (return (i32.const 9)(i32.const 9))))
  (br_if $bad (i32.lt_u (local.get $limit)(i32.const 5)))
  (local.set $count (i32.load offset=4 (local.get $v)))
  (if (i32.eq (; JSON_VALUE_TAG ;) (local.get $tag)(i32.const 3))(then
   (br_if $bad (i32.gt_u (local.get $count)(i32.sub (local.get $limit)(i32.const 5))))
   (if (local.get $p)(then (i32.store8 (local.get $p)(i32.const 5))))
   ;; JSON_WRITE_TEXT
   (return (i32.add (local.get $count)(i32.const 5))(i32.add (local.get $count)(i32.const 5)))))
  ;; A shared Array (8) wraps the same persistent stack (7) used by a
  ;; private collector. Both are Arrays on the wire. Read the stack in
  ;; insertion order via array_dense below, without changing the wrapper.
  (if (i32.eq (local.get $tag)(i32.const 8))(then
   (local.set $v (i32.load offset=8 (local.get $v)))
   (local.set $tag (i32.const 7))))
  (if (i32.eq (local.get $tag)(i32.const 7))(then (local.set $tag (i32.const 4))))
  (br_if $bad (i32.and (i32.ne (local.get $tag)(i32.const 4))(i32.ne (local.get $tag)(i32.const 5))))
  (br_if $bad (i32.gt_u (local.get $count)(i32.const 4096)))
  (if (local.get $p)(then
   (i32.store8 (local.get $p)(i32.add (local.get $tag)(i32.const 2)))
   (i32.store offset=1 (local.get $p)(local.get $count))))
  (local.set $size (i32.const 5))
  (local.set $span (i32.const 5))
  (if (i32.eq (local.get $tag)(i32.const 4))
   (then (local.set $v (call $array_dense (local.get $v))))
   (else (local.set $entry (i32.load offset=16 (local.get $v)))))
  (block $done (loop $next
   (br_if $done (i32.eq (local.get $i)(local.get $count)))
   (if (i32.eq (local.get $tag)(i32.const 4))
    (then (local.set $item (call $array_item (local.get $v)(local.get $i))))
    (else
     (br_if $bad (i32.eqz (local.get $entry)))
     (local.set $key (i32.load offset=4 (local.get $entry)))
     (br_if $bad (i32.eqz (local.get $key)))
     (br_if $bad (i32.ne (; JSON_KEY_TAG ;) (i32.load8_u (local.get $key))(i32.const 3)))
     (call $write_json_value (local.get $key)
      (select (i32.add (local.get $p)(local.get $span))(i32.const 0)(local.get $p))
      (i32.sub (local.get $limit)(local.get $size))(local.get $depth))
     (local.set $packed)(local.set $part)
     (local.set $span (i32.add (local.get $span)(local.get $packed)))
     (br_if $bad (i32.lt_s (local.get $part)(i32.const 0)))
     (local.set $size (i32.add (local.get $size)(local.get $part)))
     (local.set $item (i32.load offset=8 (local.get $entry)))
     (local.set $entry (i32.load offset=12 (local.get $entry)))))
   (call $write_json_value (local.get $item)
    (select (i32.add (local.get $p)(local.get $span))(i32.const 0)(local.get $p))
    (i32.sub (local.get $limit)(local.get $size))(i32.add (local.get $depth)(i32.const 1)))
   (local.set $packed)(local.set $part)
   (local.set $span (i32.add (local.get $span)(local.get $packed)))
   (br_if $bad (i32.lt_s (local.get $part)(i32.const 0)))
   (local.set $size (i32.add (local.get $size)(local.get $part)))
   (local.set $i (i32.add (local.get $i)(i32.const 1)))
   (br $next)))
  (return (local.get $size)(local.get $span)))
 (i32.const -1)(i32.const 0))
