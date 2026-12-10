# frozen_string_literal: true
require_relative 'native_collection_runtime_ir'; module ChiburuPrototype
  # Opt-in collection ABI: identity/header is stable; arena payload may move.
  # Bounds, unsupported keys, frozen writes and allocation failure trap. Ruby
  # exception routing belongs to the compiler's existing Outcome path.
  module AppCollections
    VERSION = 'app-collections-v1'
    ARRAY_BYTES = 48
    HASH_BYTES = 64
    LENGTH_OFFSET = 32
    CAPACITY_OFFSET = 36
    PAYLOAD_OFFSET = 40
    HASH_MODE_OFFSET = 44
    HASH_DEFAULT_OFFSET = 48
    HASH_PROC_OFFSET = 56
    MAX_ARRAY_CAPACITY = 131000
    MAX_HASH_CAPACITY = 65000

    def app_collection_runtime_wat
      runtime=ModuleIR::NativeCollectionRuntimeIR.write_app_collection_runtime_fields(self)
      return runtime if method(:app_hash_runtime_wat).owner==AppCollections
      runtime+ModuleIR::NativeCollectionRuntimeIR.write_app_hash_overlay_fields(self)
    end

































    def app_array_runtime_wat
      <<~WAT
        (func $app_array_new (param $cap i32) (result i64)
          (local $p i32)
          (if (i32.gt_u (local.get $cap) (i32.const #{MAX_ARRAY_CAPACITY})) (then unreachable))
          (local.set $p (call $alloc (i32.const #{ARRAY_BYTES})))
          (call $init_header (local.get $p) (i32.const 2) (i32.const 16))
          (i32.store offset=32 (local.get $p) (i32.const 0))
          (i32.store offset=36 (local.get $p) (i32.const 0))
          (i32.store offset=40 (local.get $p) (i32.const 0))
          (i32.store offset=44 (local.get $p) (i32.const 0))
          (call $app_collection_reserve (local.get $p) (local.get $cap) (i32.const 8) (i32.const #{MAX_ARRAY_CAPACITY}))
          (i64.extend_i32_u (local.get $p)))
        (func $app_array_size (param $a i64) (result i64)
          (i64.or (i64.shl (i64.extend_i32_u (i32.load offset=32 (call $app_collection_ptr (local.get $a) (i32.const 2)))) (i64.const 3)) (i64.const 1)))
        (func $app_array_index (param $p i32) (param $index i64) (result i64)
          (local $n i64)
          (if (i64.ne (i64.and (local.get $index) (i64.const 7)) (i64.const 1)) (then unreachable))
          (local.set $n (i64.shr_s (local.get $index) (i64.const 3)))
          (if (i64.lt_s (local.get $n) (i64.const 0)) (then (local.set $n (i64.add (local.get $n) (i64.extend_i32_u (i32.load offset=32 (local.get $p)))))))
          (local.get $n))
        (func $app_array_get (param $a i64) (param $index i64) (result i64)
          (local $p i32) (local $n i64)
          (local.set $p (call $app_collection_ptr (local.get $a) (i32.const 2)))
          (local.set $n (call $app_array_index (local.get $p) (local.get $index)))
          (if (i64.ge_u (local.get $n) (i64.extend_i32_u (i32.load offset=32 (local.get $p)))) (then (return (i64.const 0))))
          (i64.load (i32.add (i32.load offset=40 (local.get $p)) (i32.mul (i32.wrap_i64 (local.get $n)) (i32.const 8)))))
        (func $app_array_set (param $a i64) (param $index i64) (param $value i64) (result i64)
          (local $p i32) (local $n i64) (local $need i32)
          (local.set $p (call $app_collection_ptr (local.get $a) (i32.const 2)))
          (call $app_collection_mutable (local.get $p))
          (local.set $n (call $app_array_index (local.get $p) (local.get $index)))
          (if (i64.ge_u (local.get $n) (i64.const #{MAX_ARRAY_CAPACITY})) (then unreachable))
          (local.set $need (i32.add (i32.wrap_i64 (local.get $n)) (i32.const 1)))
          (call $app_collection_reserve (local.get $p) (local.get $need) (i32.const 8) (i32.const #{MAX_ARRAY_CAPACITY}))
          (if (i32.gt_u (i32.wrap_i64 (local.get $n)) (i32.load offset=32 (local.get $p)))
            (then (memory.fill (i32.add (i32.load offset=40 (local.get $p)) (i32.mul (i32.load offset=32 (local.get $p)) (i32.const 8))) (i32.const 0)
              (i32.mul (i32.sub (i32.wrap_i64 (local.get $n)) (i32.load offset=32 (local.get $p))) (i32.const 8)))))
          (i64.store (i32.add (i32.load offset=40 (local.get $p)) (i32.mul (i32.wrap_i64 (local.get $n)) (i32.const 8))) (local.get $value))
          (if (i32.gt_u (local.get $need) (i32.load offset=32 (local.get $p))) (then (i32.store offset=32 (local.get $p) (local.get $need))))
          (local.get $value))
        (func $app_array_push (param $a i64) (param $value i64) (result i64)
          (drop (call $app_array_set (local.get $a) (call $app_array_size (local.get $a)) (local.get $value))) (local.get $a))
      WAT
    end
    def app_hash_runtime_wat
      <<~WAT
        (func $app_hash_key_valid (param $k i64)
          (local $tag i64)
          (local.set $tag (i64.and (local.get $k) (i64.const 7)))
          (if (i32.or (i32.or (i64.eqz (local.get $k)) (i64.eq (local.get $k) (i64.const 2))) (i64.eq (local.get $k) (i64.const 6))) (then (return)))
          (if (i32.or (i64.eq (local.get $tag) (i64.const 1)) (i64.eq (local.get $tag) (i64.const 3))) (then (return)))
          (if (i32.or (i64.ne (local.get $tag) (i64.const 0)) (i64.gt_u (local.get $k) (i64.const 4294967295))) (then unreachable))
          (if (i32.ne (i32.load (i32.wrap_i64 (local.get $k))) (i32.const 1)) (then unreachable)))
        (func $app_hash_key_equal (param $a i64) (param $b i64) (result i32)
          (local $pa i32) (local $pb i32) (local $n i32)
          (if (i64.eq (local.get $a) (local.get $b)) (then (return (i32.const 1))))
          (if (i32.or (i64.eqz (local.get $a)) (i64.eqz (local.get $b))) (then (return (i32.const 0))))
          (if (i32.or (i64.ne (i64.and (local.get $a) (i64.const 7)) (i64.const 0)) (i64.ne (i64.and (local.get $b) (i64.const 7)) (i64.const 0))) (then (return (i32.const 0))))
          (local.set $pa (i32.wrap_i64 (local.get $a))) (local.set $pb (i32.wrap_i64 (local.get $b)))
          (local.set $n (i32.load offset=32 (local.get $pa)))
          (if (i32.ne (local.get $n) (i32.load offset=32 (local.get $pb))) (then (return (i32.const 0))))
          (call $bytes_equal (i32.add (local.get $pa) (i32.const 48)) (i32.add (local.get $pb) (i32.const 48)) (local.get $n)))
        (func $app_hash_new (param $cap i32) (param $default i64) (param $proc i64) (param $mode i32) (result i64)
          (local $p i32)
          (if (i32.or (i32.gt_u (local.get $cap) (i32.const #{MAX_HASH_CAPACITY})) (i32.gt_u (local.get $mode) (i32.const 1))) (then unreachable))
          (local.set $p (call $alloc (i32.const #{HASH_BYTES})))
          (call $init_header (local.get $p) (i32.const 3) (i32.const 32))
          (i32.store offset=32 (local.get $p) (i32.const 0)) (i32.store offset=36 (local.get $p) (i32.const 0)) (i32.store offset=40 (local.get $p) (i32.const 0))
          (i32.store offset=44 (local.get $p) (local.get $mode))
          (i64.store offset=48 (local.get $p) (local.get $default)) (i64.store offset=56 (local.get $p) (local.get $proc))
          (call $app_collection_reserve (local.get $p) (local.get $cap) (i32.const 16) (i32.const #{MAX_HASH_CAPACITY}))
          (i64.extend_i32_u (local.get $p)))
        (func $app_hash_size (param $h i64) (result i64)
          (i64.or (i64.shl (i64.extend_i32_u (i32.load offset=32 (call $app_collection_ptr (local.get $h) (i32.const 3)))) (i64.const 3)) (i64.const 1)))
        (func $app_hash_find (param $p i32) (param $key i64) (result i32)
          (local $i i32) (local $entry i32)
          (call $app_hash_key_valid (local.get $key))
          (block $done (loop $next
            (br_if $done (i32.ge_u (local.get $i) (i32.load offset=32 (local.get $p))))
            (local.set $entry (i32.add (i32.load offset=40 (local.get $p)) (i32.mul (local.get $i) (i32.const 16))))
            (if (call $app_hash_key_equal (i64.load (local.get $entry)) (local.get $key)) (then (return (local.get $entry))))
            (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $next)))
          (i32.const 0))
        (func $app_hash_lookup (param $h i64) (param $key i64) (result i32 i64)
          (local $entry i32)
          (local.set $entry (call $app_hash_find (call $app_collection_ptr (local.get $h) (i32.const 3)) (local.get $key)))
          (if (result i32 i64) (local.get $entry) (then (i32.const 1) (i64.load offset=8 (local.get $entry))) (else (i32.const 0) (i64.const 0))))
        (func $app_hash_default (param $h i64) (result i64)
          (i64.load offset=48 (call $app_collection_ptr (local.get $h) (i32.const 3))))
        (func $app_hash_default_proc (param $h i64) (result i64)
          (i64.load offset=56 (call $app_collection_ptr (local.get $h) (i32.const 3))))
        (func $app_hash_set (param $h i64) (param $key i64) (param $value i64) (result i64)
          (local $p i32) (local $entry i32) (local $n i32) (local $k i64)
          (local.set $p (call $app_collection_ptr (local.get $h) (i32.const 3)))
          (call $app_collection_mutable (local.get $p))
          (local.set $entry (call $app_hash_find (local.get $p) (local.get $key)))
          (if (local.get $entry) (then (i64.store offset=8 (local.get $entry) (local.get $value)) (return (local.get $value))))
          (local.set $n (i32.load offset=32 (local.get $p)))
          (if (i32.ge_u (local.get $n) (i32.const #{MAX_HASH_CAPACITY})) (then unreachable))
          (call $app_collection_reserve (local.get $p) (i32.add (local.get $n) (i32.const 1)) (i32.const 16) (i32.const #{MAX_HASH_CAPACITY}))
          (local.set $k (local.get $key))
          (if (i32.and (i64.ne (local.get $key) (i64.const 0)) (i64.eq (i64.and (local.get $key) (i64.const 7)) (i64.const 0)))
            (then
              (if (i32.eqz (i32.and (i32.load offset=4 (i32.wrap_i64 (local.get $key))) (i32.const 1)))
                (then
                  (local.set $k (call $string_copy (i32.add (i32.wrap_i64 (local.get $key)) (i32.const 48)) (i32.load offset=32 (i32.wrap_i64 (local.get $key)))))
                  (i32.store offset=4 (i32.wrap_i64 (local.get $k)) (i32.const 1))))))
          (local.set $entry (i32.add (i32.load offset=40 (local.get $p)) (i32.mul (local.get $n) (i32.const 16))))
          (i64.store (local.get $entry) (local.get $k)) (i64.store offset=8 (local.get $entry) (local.get $value))
          (i32.store offset=32 (local.get $p) (i32.add (local.get $n) (i32.const 1)))
          (local.get $value))
        (func $app_hash_keys (param $h i64) (result i64)
          (local $p i32) (local $a i64) (local $i i32)
          (local.set $p (call $app_collection_ptr (local.get $h) (i32.const 3)))
          (local.set $a (call $app_array_new (i32.load offset=32 (local.get $p))))
          (block $done (loop $next
            (br_if $done (i32.ge_u (local.get $i) (i32.load offset=32 (local.get $p))))
            (drop (call $app_array_push (local.get $a) (i64.load (i32.add (i32.load offset=40 (local.get $p)) (i32.mul (local.get $i) (i32.const 16))))))
            (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $next)))
          (local.get $a))
      WAT
    end
  end
end
