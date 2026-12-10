;; AOT adaptation of the legacy Hash equality and subset walk. Callers
;; prove scalar comparison dispatch, so the walk cannot call user Ruby code.
(func $hash_compare (param $left i32)(param $right i32)(param $mode i32)(result i32)
 (local $ln i32)(local $rn i32)(local $entry i32)(local $match i32)
 (local.set $ln (i32.load offset=4 (local.get $left)))
 (local.set $rn (i32.load offset=4 (local.get $right)))
 ;; mode 0 is equality, 1 is subset, 2 is proper subset.
 (if (if (result i32) (i32.eqz (local.get $mode))
       (then (i32.ne (local.get $ln)(local.get $rn)))
       (else (i32.or (i32.gt_u (local.get $ln)(local.get $rn))
        (i32.and (i32.eq (local.get $mode)(i32.const 2))(i32.eq (local.get $ln)(local.get $rn))))))
  (then (return (i32.const 0))))
 (if (i32.eq (local.get $left)(local.get $right))(then (return (i32.const 1))))
 (local.set $entry (i32.load offset=16 (local.get $left)))
 (block $done (loop $walk
  (br_if $done (i32.eqz (local.get $entry)))
  (local.set $match (call $runtime_hash_find (local.get $right)(i32.load offset=4 (local.get $entry))))
  (if (i32.eqz (local.get $match))(then (return (i32.const 0))))
  (if (i32.eqz (call $eq (i32.load offset=8 (local.get $entry))(i32.load offset=8 (local.get $match))))
   (then (return (i32.const 0))))
  (local.set $entry (i32.load offset=12 (local.get $entry)))
  (br $walk)))
 (i32.const 1))

;; A compile-time layout can be compared with a live Hash using a temporary
;; table over its current scalar values. The original Hash is untouched.
(func $hash_from_comparison_pairs (param $pairs i32)(result i32)
 (local $hash i32)(local $i i32)(local $count i32)
 (local.set $hash (call $runtime_hash_new))
 (local.set $count (i32.load offset=4 (local.get $pairs)))
 (block $done (loop $each
  (br_if $done (i32.eq (local.get $i)(local.get $count)))
  (drop (call $runtime_hash_set (local.get $hash)(call $array_item (local.get $pairs)(local.get $i))))
  (local.set $i (i32.add (local.get $i)(i32.const 1)))
  (br $each)))
 (local.get $hash))
