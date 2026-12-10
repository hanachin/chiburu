;; Active comparisons belong to one synchronous guest invocation. Every normal
;; result and guest control event restores the previous head before returning.
(global $vm_equal_path (mut i32) (i32.const 0))
(func $vm_hash_equal_inserting (param $self i64) (result i32)
 (local $p i32) (local.set $p (global.get $vm_equal_path))
 (loop $active (if (local.get $p) (then
  (if (i32.and (i32.eq (i32.load offset=24 (local.get $p)) (i32.const 3)) (i64.eq (i64.load offset=8 (local.get $p)) (local.get $self))) (then (return (i32.const 1))))
  (local.set $p (i32.load (local.get $p))) (br $active)))) (i32.const 0))
(func $vm_collection_equal (param $a i64) (param $b i64) (param $eql i32) (param $parent i32) (result i32 i64 i64)
 (local $kind i32) (local $mode i32) (local $name i32) (local $marker i32)
 (local $old i32) (local $p i32) (local $n i32) (local $i i32) (local $j i32) (local $k i32) (local $keys i32) (local $args i32)
 (local $x i64) (local $y i64) (local $key i64) (local $v i64) (local $s i32) (local $t i64)
 (local.set $name (select (i32.const {{eql?}}) (i32.const {{==}}) (local.get $eql)))
 (if (i64.eq (local.get $a) (local.get $b)) (then (return (i32.const 0) (i64.const 6) (i64.const 0))))
 (local.set $kind (call $vm_kind (local.get $a)))
 (local.set $args (call $alloc (i32.const 8)))
 (if (i32.ne (local.get $kind) (call $vm_kind (local.get $b))) (then
  (local.set $marker (select (i32.const {{to_hash}}) (i32.const {{to_ary}}) (i32.eq (local.get $kind) (i32.const 3))))
  (if (i32.and (i32.or (i32.eq (local.get $kind) (i32.const 3)) (i32.eqz (local.get $eql))) (i32.ge_s (call $vm_lookup (call $vm_class (local.get $b)) (local.get $marker)) (i32.const 0))) (then
   (i64.store (local.get $args) (local.get $a))
   (call $vm_send (local.get $b) (local.get $name) (local.get $args) (i32.const 1) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s)
   (if (local.get $s) (then (return (local.get $s) (local.get $v) (if (result i64) (local.get $s) (then (local.get $t)) (else (i64.const 0))))))
   (return (i32.const 0) (select (i64.const 6) (i64.const 2) (i32.and (i64.ne (local.get $v) (i64.const 0)) (i64.ne (local.get $v) (i64.const 2)))) (i64.const 0))))
  (return (i32.const 0) (i64.const 2) (i64.const 0))))
 (local.set $n (i32.load offset=32 (i32.wrap_i64 (local.get $a))))
 (if (i32.ne (local.get $n) (i32.load offset=32 (i32.wrap_i64 (local.get $b)))) (then (return (i32.const 0) (i64.const 2) (i64.const 0))))
 (local.set $mode (select (i32.const 0) (local.get $eql) (i32.eq (local.get $kind) (i32.const 3))))
 (local.set $old (global.get $vm_equal_path)) (local.set $p (local.get $old))
 (loop $pairs (if (local.get $p) (then
  (if (i32.and (i32.eq (i32.load offset=4 (local.get $p)) (local.get $mode)) (i32.and (i64.eq (i64.load offset=8 (local.get $p)) (local.get $a)) (i64.eq (i64.load offset=16 (local.get $p)) (local.get $b)))) (then (return (i32.const 0) (i64.const 6) (i64.const 0))))
  (local.set $p (i32.load (local.get $p))) (br $pairs))))
 (local.set $p (call $alloc (i32.const 32))) (i32.store (local.get $p) (local.get $old)) (i32.store offset=4 (local.get $p) (local.get $mode))
 (i64.store offset=8 (local.get $p) (local.get $a)) (i64.store offset=16 (local.get $p) (local.get $b)) (i32.store offset=24 (local.get $p) (local.get $kind))
 (global.set $vm_equal_path (local.get $p))
 (if (i32.eq (local.get $kind) (i32.const 3)) (then
  (local.set $keys (call $alloc (i32.mul (local.get $n) (i32.const 8))))
  (loop $snapshot (if (i32.lt_u (local.get $i) (local.get $n)) (then
   (i64.store (i32.add (local.get $keys) (i32.mul (local.get $i) (i32.const 8))) (i64.load (i32.add (call $vm_hash_data (local.get $a)) (i32.mul (local.get $i) (i32.const 16)))))
   (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $snapshot)))) (local.set $i (i32.const 0))))
 (if (local.get $s) (then (local.set $v (local.get $y))))
   (local.set $v (i64.const 6))
 (block $done (loop $items
  (if (i32.eq (local.get $kind) (i32.const 2)) (then (local.set $n (i32.load offset=32 (i32.wrap_i64 (local.get $a))))))
  (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
  (if (i32.eq (local.get $kind) (i32.const 3)) (then
   (local.set $key (i64.load (i32.add (local.get $keys) (i32.mul (local.get $i) (i32.const 8)))))
   (local.set $j (call $vm_hash_identity_index (local.get $a) (local.get $key)))
   (if (i32.lt_s (local.get $j) (i32.const 0)) (then (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $items)))
   (local.set $x (i64.load offset=8 (i32.add (call $vm_hash_data (local.get $a)) (i32.mul (local.get $j) (i32.const 16)))))
   (call $vm_key_find (local.get $b) (local.get $key) (local.get $parent)) (local.set $t) (local.set $y) (local.set $k) (local.set $s) (if (local.get $s) (then (local.set $v (local.get $y)) (br $done)))
   (local.set $v (i64.const 6))
   (if (i32.lt_s (local.get $k) (i32.const 0)) (then (local.set $v (i64.const 2)) (br $done)))
   )
   (else
    (local.set $x (i64.load (i32.add (call $vm_array_data (local.get $a)) (i32.mul (local.get $i) (i32.const 8)))))
    (local.set $y (if (result i64) (i32.lt_u (local.get $i) (i32.load offset=32 (i32.wrap_i64 (local.get $b)))) (then (i64.load (i32.add (call $vm_array_data (local.get $b)) (i32.mul (local.get $i) (i32.const 8))))) (else (i64.const 0))))))
  (if (i64.ne (local.get $x) (local.get $y)) (then
   {{symbol_eql_shortcut}}
   (i64.store (local.get $args) (local.get $y))
   (call $vm_send (local.get $x) (local.get $name) (local.get $args) (i32.const 1) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s)
   (br_if $done (local.get $s))
   (if (i32.or (i64.eqz (local.get $v)) (i64.eq (local.get $v) (i64.const 2))) (then (local.set $v (i64.const 2)) (br $done)))
   (local.set $v (i64.const 6))))
  (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $items)))
 (global.set $vm_equal_path (local.get $old))
 (local.get $s) (local.get $v) (if (result i64) (local.get $s) (then (local.get $t)) (else (i64.const 0))))
