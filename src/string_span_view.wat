 ;; Spill into heap blocks of 16 descriptors after the compact static pool.
 ;; Every view's address is four bytes past an eight-byte-aligned slot.
 (block $copy
  (if (i32.gt_u (local.tee $v (global.get $string_view_next))(i32.const @LIMIT@))(then
    (if (i32.ge_u (local.get $v)(global.get $string_view_end))
     (then
      ;; Preserve the inline fallback close to the allocator's memory cap.
      (br_if $copy (i32.gt_u (global.get $heap)(i32.const 67108608)))
      (local.set $v (i32.add (call $alloc (i32.const 256))(i32.const 4)))
      (global.set $string_view_end (i32.add (local.get $v)(i32.const 256)))))))
  (global.set $string_view_next (i32.add (local.get $v)(i32.const 16)))
  (i32.store (local.get $v)(local.get $tag))
  ;; BEGIN_STRING_VIEW_DATA
  (i32.store offset=4 (local.get $v)(local.get $n))
  (i32.store offset=8 (local.get $v)(local.get $p))
  ;; END_STRING_VIEW_DATA
  (return (local.get $v)))
