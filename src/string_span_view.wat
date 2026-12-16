 (block $copy
  (br_if $copy (i32.eqz (local.tee $v (call $string_view_slot))))
  (i32.store (local.get $v)(local.get $tag))
  ;; BEGIN_STRING_VIEW_DATA
  (i32.store offset=4 (local.get $v)(local.get $n))
  (i32.store offset=8 (local.get $v)(local.get $p))
  ;; END_STRING_VIEW_DATA
  (return (local.get $v)))
