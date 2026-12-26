;; The header address, tag and length never move. At four bytes into an
;; aligned slot the sign bit of the preceding word marks an embedded body.
;; Borrowed views have that bit clear. In packed, read-only frame templates,
;; the preceding word can also hold a nonnegative passive-data offset.
(func $string_embedded (param $p i32) (result i32)
 (i32.lt_s (i32.load (i32.sub (local.get $p)(i32.const 4)))(i32.const 0)))
(func $string_data (param $p i32) (result i32)
 (local $bytes i32)
 (if (i32.and (local.get $p)(i32.const 4)) (then
  (if (i32.eqz (call $string_embedded (local.get $p))) (then
   (local.set $bytes (i32.load offset=8 (local.get $p)))
   ;; LAZY_STRING_DATA
   (return (local.get $bytes))))))
 (i32.add (local.get $p)(i32.const 8)))

;; Only embedded bodies can be overwritten. A persistent span with more than
;; four bytes cannot point into such a body. Copy shorter spans into the same
;; four-byte slot that otherwise holds a pointer.
(func $string_set_span (param $p i32) (param $bytes i32) (param $n i32)
 (local $meta i32)
 (local.set $meta (i32.sub (local.get $p)(i32.const 4)))
 (if (i32.le_u (local.get $n)(i32.const 4))
  (then
   ;; MATERIALIZE_SMALL_SPAN
   (memory.copy (i32.add (local.get $p)(i32.const 8))(local.get $bytes)(local.get $n))
   (i32.store (local.get $meta)(i32.const -2147483648)))
  (else
   (i32.store offset=8 (local.get $p)(local.get $bytes))
   (i32.store (local.get $meta)(i32.const 0))))
 (i32.store offset=4 (local.get $p)(local.get $n)))
(func $new_string_view (param $bytes i32) (param $n i32) (param $tag i32) (result i32)
 (local $p i32)
 (local.set $p (i32.add (call $alloc (i32.const 16))(i32.const 4)))
 (i32.store (local.get $p)(local.get $tag))
 (call $string_set_span (local.get $p)(local.get $bytes)(local.get $n))
 (local.get $p))
;; String#replace adopts the source encoding. Keep the receiver's
;; identity and frozen flag and evaluate both operands just once.
(func $string_replace_encoded (param $target i32) (param $source i32)
 (call $string_replace (local.get $target)(local.get $source))
 (i32.store8 offset=1 (local.get $target)(i32.load8_u offset=1 (local.get $source))))
(func $string_replace (param $target i32) (param $source i32)
 (if (i32.eq (local.get $target)(local.get $source))(then (return)))
 ;; Static direct Strings are immutable templates. All writable allocations
 ;; use a slot with a prefix and enough space for both representations.
 (if (i32.eqz (i32.and (local.get $target)(i32.const 4)))(then unreachable))
 ;; Replacement changes all aliases. Take the source's byte proof,
 ;; including unknown for byte edits and potentially partial slices.
 (i32.store8 offset=2 (local.get $target)(i32.load8_u offset=2 (local.get $source)))
 ;; JS_REPLACE
 (call $string_set_span (local.get $target)
  (; BORROW_SPAN ;) (call $string_data (local.get $source))(i32.load offset=4 (local.get $source))))

;; The request body can cache a view in its metadata word. Keep the layout
;; bit while recording that view. Replacing the body drops the cached link.
(func $binary_request_body (param $body i32) (result i32)
 (local $slot i32)(local $meta i32)(local $view i32)
 (local.set $slot (i32.sub (local.get $body)(i32.const 4)))
 (local.set $meta (i32.load (local.get $slot)))
 (if (local.tee $view (i32.and (local.get $meta)(i32.const 2147483647)))(then (return (local.get $view))))
 (local.set $view (call $new_string_view (; BORROW_SPAN ;) (call $string_data (local.get $body))
  (i32.load offset=4 (local.get $body))(i32.const 1027)))
 (i32.store (local.get $slot)(i32.or (local.get $view)(local.get $meta)))
 (local.get $view))

;; Only frame tables carry read-only templates. Exposing the trace gives each
;; of its new String objects a writable header. Arrays already own identities.
(func $copy_frame_strings (param $out i32) (param $data i32) (param $count i32)
 (local $p i32) (local $i i32)
 (block $done (loop $next
  (br_if $done (i32.eq (local.get $i)(local.get $count)))
  (local.set $p (i32.load (local.get $data)))
  (i32.store (local.get $out) (call $copy (local.get $p)))
  (local.set $data (i32.add (local.get $data)(i32.const 4)))
  (local.set $out (i32.add (local.get $out)(i32.const 4)))
  (local.set $i (i32.add (local.get $i)(i32.const 1)))
  (br $next))))
