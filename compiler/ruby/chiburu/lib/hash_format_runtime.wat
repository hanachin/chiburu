;; Build the intrinsic pair array before depth conversion, as Ruby does.
(func $vm_flatten_walk (param $self i64) (param $depth i64) (param $path i32) (param $out i64) (param $parent i32) (result i32 i64 i64)
 (local $i i32) (local $v i64) (local $s i32) (local $t i64) (local $r i64)
 (if (i32.and (i64.lt_s (local.get $depth) (i64.const 0)) (call $vm_path_has (local.get $path) (local.get $self))) (then (return (i32.const 1) (call $vm_error (i32.const {{argument_error_class}})) (i64.const 0))))
 (local.set $path (call $vm_path_push (local.get $path) (local.get $self)))
 (loop $items (if (i32.lt_u (local.get $i) (i32.load offset=32 (i32.wrap_i64 (local.get $self)))) (then
  (local.set $v (i64.load (i32.add (call $vm_array_data (local.get $self)) (i32.mul (local.get $i) (i32.const 8)))))
  (if (i64.ne (local.get $depth) (i64.const 0)) (then
   (if (i32.and (i32.ne (call $vm_kind (local.get $v)) (i32.const 2)) (i32.ge_s (call $vm_lookup (call $vm_class (local.get $v)) (i32.const {{to_ary}})) (i32.const 0))) (then
    (call $vm_send (local.get $v) (i32.const {{to_ary}}) (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $r) (local.set $s)
    (if (local.get $s) (then (return (local.get $s) (local.get $r) (local.get $t))))
    (if (i64.ne (local.get $r) (i64.const 0)) (then
     (if (i32.ne (call $vm_kind (local.get $r)) (i32.const 2)) (then (return (i32.const 1) (call $vm_error (i32.const {{type_error_class}})) (i64.const 0))))
     (local.set $v (local.get $r))))))))
  (if (i32.and (i64.ne (local.get $depth) (i64.const 0)) (i32.eq (call $vm_kind (local.get $v)) (i32.const 2))) (then
   (call $vm_flatten_walk (local.get $v) (select (i64.const -1) (i64.sub (local.get $depth) (i64.const 1)) (i64.lt_s (local.get $depth) (i64.const 0))) (local.get $path) (local.get $out) (local.get $parent)) (local.set $t) (local.set $r) (local.set $s)
   (if (local.get $s) (then (return (local.get $s) (local.get $r) (local.get $t)))))
  (else (call $app_array_push (local.get $out) (local.get $v)) drop))
  (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $items))))
 (i32.const 0) (local.get $out) (i64.const 0))
(func $vm_flatten (param $self i64) (param $argv i32) (param $argc i32) (param $parent i32) (result i32 i64 i64)
 (local $array i64) (local $depth i64) (local $s i32) (local $t i64)
 (if (i32.gt_u (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const {{argument_error_class}})) (i64.const 0))))
 (local.set $array (local.get $self))
 (local.set $depth (i64.const -1))
 (if (i32.eq (call $vm_kind (local.get $self)) (i32.const 3)) (then
  (call $vm_core_hash_array (local.get $self)) (local.set $t) (local.set $array) (local.set $s)
  (if (local.get $s) (then (return (local.get $s) (local.get $array) (local.get $t))))
  (local.set $depth (i64.const 1))))
 (if (local.get $argc) (then
  (call $vm_send (i64.load (local.get $argv)) (i32.const {{__to_int}}) (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $depth) (local.set $s)
  (if (local.get $s) (then (return (local.get $s) (local.get $depth) (local.get $t))))
  (local.set $depth (i64.shr_s (local.get $depth) (i64.const 3)))))
 (call $vm_flatten_walk (local.get $array) (local.get $depth) (i32.const 0) (call $new_array (i32.const 0)) (local.get $parent)))
