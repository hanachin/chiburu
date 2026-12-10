;; A compatible pair returns its encoding tag. An incompatible pair packs
;; the two tags for the same Encoding::CompatibilityError as Array#join.
(func $concat_encoding (param $left i32) (param $right i32) (result i32)
 (local $a i32) (local $b i32)
 (local.set $a (i32.load8_u offset=1 (local.get $left)))
 (local.set $b (i32.load8_u offset=1 (local.get $right)))
 (if (i32.eq (local.get $a) (local.get $b)) (then (return (local.get $a))))
 (if (call $ascii (local.get $right)) (then (return (local.get $a))))
 (if (call $ascii (local.get $left)) (then (return (local.get $b))))
 (i32.or (i32.const 65536) (i32.or (i32.shl (local.get $a) (i32.const 8)) (local.get $b))))
