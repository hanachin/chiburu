;; The status and complete memory interval are checked before any wire read.
(func $host_reply_in_bounds (param $status i32) (param $p i32) (param $n i32) (result i32)
 (i32.and
  (i32.and (i32.le_u (local.get $status)(i32.const 1))
           (i32.le_u (local.get $n)(i32.const 1048576)))
  (i64.le_u
   (i64.add (i64.extend_i32_u (local.get $p))(i64.extend_i32_u (local.get $n)))
   (i64.shl (i64.extend_i32_u (memory.size))(i64.const 16)))))
