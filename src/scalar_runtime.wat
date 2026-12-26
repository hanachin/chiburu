;; Native scalar and typed-buffer routines. No Ruby bytecode interpreter or fallback.
(func $alloc (export "alloc_input") (param $n i32) (result i32)
 (local $p i32)(local $next i32)(local $pages i32)
 (if (i32.gt_u (local.get $n)(i32.const 67108856))(then unreachable))
 ;; Only this allocator advances the heap. Both addends are bounded by 64 MiB.
 (if (i32.gt_u (local.tee $next
  (i32.add (local.tee $p (global.get $heap))(i32.and (i32.add (local.get $n)(i32.const 7))(i32.const -8))))
  (i32.const 67108864))(then unreachable))
 ;; BEGIN_LINEAR_GROW
 ;; Rounding down detects the common case without computing the growth amount.
 ;; An allocation ending on the page boundary can also enter the slow path.
 (if (i32.ge_u (i32.shr_u (local.get $next)(i32.const 16))(memory.size))(then
  (if (local.tee $pages
   (i32.sub (i32.shr_u (i32.add (local.get $next)(i32.const 65535))(i32.const 16))(memory.size)))
   (then (if (i32.eq (memory.grow (local.get $pages))(i32.const -1))(then unreachable))))))
 ;; END_LINEAR_GROW
 (global.set $heap (local.get $next))
 (local.get $p))
(func $truth (param $v i32)(result i32)
 ;; Ruby values below the first truthy pointer are nil (0) and false (8).
 (i32.gt_u (local.get $v)(i32.const 8)))
(func $bool (param $v i32)(result i32) (select (i32.const 24)(i32.const 8)(local.get $v)))
(func $integer (param $n i64)(result i32)(local $p i32)
 ;; INTEGER_MINUS_ONE
 (local.set $p (call $alloc (i32.const 16)))(i32.store (local.get $p)(i32.const 1))(i64.store offset=8 (local.get $p)(local.get $n))(local.get $p))
(func $decimal_compare_value (param $v i32)(result i64)
 (call $parse_decimal (local.get $v)(i64.const 4611686018427387904)(i32.const 0)))
;; Rack input uses 2^63 as an unsigned magnitude and only needs the sign
;; of negative values. Comparisons keep the previous symmetric saturation.
(func $parse_decimal (param $v i32)(param $bound i64)(param $negative_one i32)(result i64)
 (local $p i32)(local $end i32)(local $ch i32)(local $negative i32)(local $seen i32)
 (local $value i64)(local $digit i64)
 (local.set $p (call $string_data (local.get $v)))
 (local.set $end (i32.add (local.get $p)(i32.load offset=4 (local.get $v))))
 (block $space_done (loop $space
  (br_if $space_done (i32.eq (local.get $p)(local.get $end)))
  (local.set $ch (i32.load8_u (local.get $p)))
  (br_if $space_done (i32.eqz (i32.or (i32.eq (local.get $ch)(i32.const 32))
   (i32.le_u (i32.sub (local.get $ch)(i32.const 9))(i32.const 4)))))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))(br $space)))
 (if (i32.lt_u (local.get $p)(local.get $end))(then
  (local.set $ch (i32.load8_u (local.get $p)))
  (local.set $negative (i32.eq (local.get $ch)(i32.const 45)))
  (if (i32.or (local.get $negative)(i32.eq (local.get $ch)(i32.const 43)))(then
   (local.set $p (i32.add (local.get $p)(i32.const 1)))))))
 (block $digits_done (loop $digits
  (br_if $digits_done (i32.eq (local.get $p)(local.get $end)))
  (local.set $ch (i32.load8_u (local.get $p)))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))
  (if (i32.le_u (i32.sub (local.get $ch)(i32.const 48))(i32.const 9))
   (then
    (local.set $seen (i32.const 1))
    (local.set $digit (i64.extend_i32_u (i32.sub (local.get $ch)(i32.const 48))))
    (if (i64.gt_u (local.get $value)
      (i64.div_u (i64.sub (local.get $bound)(local.get $digit))(i64.const 10)))
     (then (local.set $value (local.get $bound))(br $digits_done)))
    (local.set $value (i64.add (i64.mul (local.get $value)(i64.const 10))(local.get $digit))))
   (else
    (br_if $digits_done (i32.eqz (i32.and (local.get $seen)(i32.eq (local.get $ch)(i32.const 95)))))
    (br_if $digits_done (i32.eq (local.get $p)(local.get $end)))
    (br_if $digits_done (i32.gt_u (i32.sub (i32.load8_u (local.get $p))(i32.const 48))(i32.const 9)))))
  (br $digits)))
 (if (local.get $negative)(then
  (if (local.get $negative_one)(then
   (return (i64.sub (i64.const 0)(i64.extend_i32_u (i64.ne (local.get $value)(i64.const 0)))))))
  (return (i64.sub (i64.const 0)(local.get $value)))))
 (local.get $value))
;; BEGIN_STRING_STORAGE
(func $alloc_string (param $size i32) (result i32)
 (call $alloc (local.get $size)))
(func $owned_string_data (param $p i32) (result i32)
 (i32.add (local.get $p) (i32.const 8)))
;; END_STRING_STORAGE
(func $string (param $p i32)(param $n i32)(result i32)(local $v i32)
 (local.set $v (call $alloc_string (i32.add (local.get $n)(i32.const 8))))
 (i32.store (local.get $v)(i32.const 3))(i32.store offset=4 (local.get $v)(local.get $n))
 (memory.copy (call $owned_string_data (local.get $v))(local.get $p)(local.get $n))(local.get $v))
;; Allocate a distinct String header for bytes that have already been published.
(func $string_from_span (param $p i32)(param $n i32)(param $tag i32)(result i32)
 (local $v i32)
 ;; STRING_VIEW_ALLOCATION
 ;; MATERIALIZE_VIEW_COPY
 (local.set $v (call $alloc_string (i32.add (local.get $n)(i32.const 8))))
 (i32.store (local.get $v)(local.get $tag))(i32.store offset=4 (local.get $v)(local.get $n))
 (memory.copy (call $owned_string_data (local.get $v))(local.get $p)(local.get $n))(local.get $v))
(func $equal_bytes (param $a i32)(param $b i32)(param $n i32)(result i32)(local $i i32)
 ;; Compare from both ends for short spans. All loads stay inside the span.
 (if (i32.lt_u (local.get $n)(i32.const 4))(then
  (if (i32.eqz (local.get $n))(then (return (i32.const 1))))
  (if (i32.ne (i32.load8_u (local.get $a))(i32.load8_u (local.get $b)))(then (return (i32.const 0))))
  (if (i32.eq (local.get $n)(i32.const 1))(then (return (i32.const 1))))
  (return (i32.eq
   (i32.load16_u align=1 (i32.add (local.get $a)(i32.sub (local.get $n)(i32.const 2))))
   (i32.load16_u align=1 (i32.add (local.get $b)(i32.sub (local.get $n)(i32.const 2))))))))
 (if (i32.lt_u (local.get $n)(i32.const 8))(then
  (local.set $i (i32.sub (local.get $n)(i32.const 4)))
  (return (i32.and
   (i32.eq (i32.load align=1 (local.get $a))(i32.load align=1 (local.get $b)))
   (i32.eq (i32.load align=1 (i32.add (local.get $a)(local.get $i)))
           (i32.load align=1 (i32.add (local.get $b)(local.get $i))))))))
 ;; Walk full words and check the last word, which may overlap the previous one.
 (local.set $n (i32.sub (local.get $n)(i32.const 8)))
 (block $tail (loop $words
  (br_if $tail (i32.ge_u (local.get $i)(local.get $n)))
  (if (i64.ne (i64.load align=1 (i32.add (local.get $a)(local.get $i)))
              (i64.load align=1 (i32.add (local.get $b)(local.get $i))))
   (then (return (i32.const 0))))
  (local.set $i (i32.add (local.get $i)(i32.const 8)))
  (br $words)))
 (i64.eq (i64.load align=1 (i32.add (local.get $a)(local.get $n)))
         (i64.load align=1 (i32.add (local.get $b)(local.get $n)))))
(func $eq (param $a i32)(param $b i32)(result i32)(local $tag i32)
 (if (i32.eq (local.get $a)(local.get $b))(then (return (i32.const 1))))
 ;; nil, false and true have distinct canonical pointers at or below 24.
 (if (i32.or (i32.le_u (local.get $a)(i32.const 24))(i32.le_u (local.get $b)(i32.const 24)))
  (then (return (i32.const 0))))
 (local.set $tag (i32.load8_u (local.get $a)))
 (if (i32.ne (local.get $tag)(i32.load8_u (local.get $b)))(then (return (i32.const 0))))
 (if (i32.eq (local.get $tag)(i32.const 1))(then (return (i64.eq (i64.load offset=8 (local.get $a))(i64.load offset=8 (local.get $b))))))
 (if (i32.ne (i32.load offset=4 (local.get $a))(i32.load offset=4 (local.get $b)))(then (return (i32.const 0))))
 (if (i32.ne (i32.load16_u (local.get $a))(i32.load16_u (local.get $b)))(then (if (i32.eqz (call $ascii (local.get $a)))(then (return (i32.const 0))))))
 ;; JS_EQUAL
 (call $equal_bytes (call $string_data (local.get $a))(call $string_data (local.get $b))(i32.load offset=4 (local.get $a))))
(func $count_byte (param $string i32) (param $needle i32) (result i32)
 (local $byte i32) (local $end i32) (local $count i32)
 (local.set $byte (call $string_data (local.get $string)))
 (local.set $end (i32.add (local.get $byte) (i32.load offset=4 (local.get $string))))
 (block $done
  (loop $scan
   (br_if $done (i32.ge_u (local.get $byte) (local.get $end)))
   (local.set $count (i32.add (local.get $count) (i32.eq (i32.load8_u (local.get $byte)) (local.get $needle))))
   (local.set $byte (i32.add (local.get $byte) (i32.const 1)))
   (br $scan)))
 (local.get $count))
(func $concat (param $a i32)(param $b i32)(result i32)(local $p i32)(local $na i32)(local $nb i32)(local $tag i32)(local $other i32)(local $data i32)
 (local.set $na (i32.load offset=4 (local.get $a)))(local.set $nb (i32.load offset=4 (local.get $b)))
 ;; JS_CONCAT
 (local.set $p (call $alloc_string (i32.add (i32.add (local.get $na)(local.get $nb))(i32.const 8))))
 (local.set $tag (i32.load16_u (local.get $a)))
 (local.set $other (i32.load16_u (local.get $b)))
 (if (i32.ne (local.get $tag)(local.get $other))(then
  (if (i32.eqz (call $ascii (local.get $b)))(then (local.set $tag (local.get $other))))))
 (i32.store (local.get $p)(i32.or (local.get $tag)
  (i32.and (i32.const 0x10000)(i32.and (i32.load (local.get $a))(i32.load (local.get $b))))))
 (i32.store offset=4 (local.get $p)(i32.add (local.get $na)(local.get $nb)))
 (local.set $data (call $owned_string_data (local.get $p)))
 (memory.copy (local.get $data)(call $string_data (local.get $a))(local.get $na))
 (memory.copy (i32.add (local.get $data)(local.get $na))(call $string_data (local.get $b))(local.get $nb))(local.get $p))
;; Join two compatible strings. A leading slash on the right replaces
;; every trailing slash on the left, including when the left is all slashes.
(func $path_join (param $a i32)(param $b i32)(result i32)
 (local $left i32)(local $right i32)(local $n i32)(local $m i32)
 (local $sep i32)(local $size i32)(local $p i32)(local $data i32)(local $tag i32)
 (local.set $left (call $string_data (local.get $a)))
 (local.set $right (call $string_data (local.get $b)))
 (local.set $n (i32.load offset=4 (local.get $a)))
 (local.set $m (i32.load offset=4 (local.get $b)))
 (block $ready
  (if (local.get $m) (then
   (if (i32.eq (i32.load8_u (local.get $right))(i32.const 47)) (then
    (loop $trim
     (br_if $ready (i32.eqz (local.get $n)))
     (br_if $ready (i32.ne (i32.load8_u (i32.add (local.get $left)(i32.sub (local.get $n)(i32.const 1))))(i32.const 47)))
     (local.set $n (i32.sub (local.get $n)(i32.const 1)))
     (br $trim))))))
  (if (local.get $n) (then
   (br_if $ready (i32.eq (i32.load8_u (i32.add (local.get $left)(i32.sub (local.get $n)(i32.const 1))))(i32.const 47)))))
  (local.set $sep (i32.const 1)))
 (local.set $size (i32.add (i32.add (local.get $n)(local.get $sep))(local.get $m)))
 (local.set $p (call $alloc_string (i32.add (local.get $size)(i32.const 8))))
 (local.set $tag (i32.load16_u (local.get $a)))
 (if (i32.ne (local.get $tag)(i32.load16_u (local.get $b))) (then
  (if (i32.eqz (call $ascii (local.get $b))) (then (local.set $tag (i32.load16_u (local.get $b)))))))
 (i32.store (local.get $p)(i32.or (local.get $tag)
  (i32.and (i32.const 0x10000)(i32.and (i32.load (local.get $a))(i32.load (local.get $b))))))
 (i32.store offset=4 (local.get $p)(local.get $size))
 (local.set $data (call $owned_string_data (local.get $p)))
 (memory.copy (local.get $data)(local.get $left)(local.get $n))
 (local.set $data (i32.add (local.get $data)(local.get $n)))
 (if (local.get $sep) (then (i32.store8 (local.get $data)(i32.const 47))))
 (memory.copy (i32.add (local.get $data)(local.get $sep))(local.get $right)(local.get $m))
 (local.get $p))
(func $to_s (param $v i32)(result i32)(local $tag i32)
 (if (i32.eqz (local.get $v))(then (return (i32.const 40))))
 (local.set $tag (i32.load8_u (local.get $v)))
 (if (i32.eq (local.get $tag)(i32.const 3))(then (return (local.get $v))))
 (if (i32.eq (local.get $tag)(i32.const 2))(then (return (select (i32.const 48)(i32.const 64)(i32.load offset=4 (local.get $v))))))
 (call $integer_text (i64.load offset=8 (local.get $v))))
(func $integer_text (param $n i64)(result i32)(local $negative i32)(local $p i32)(local $end i32)
 (local.set $negative (i64.lt_s (local.get $n)(i64.const 0)))
 (if (local.get $negative)(then (local.set $n (i64.sub (i64.const 0)(local.get $n)))))
 (local.set $p (i32.add (call $alloc (i32.const 24))(i32.const 24)))(local.set $end (local.get $p))
 (loop $digits (local.set $p (i32.sub (local.get $p)(i32.const 1)))
  (i32.store8 (local.get $p)(i32.add (i32.wrap_i64 (i64.rem_u (local.get $n)(i64.const 10)))(i32.const 48)))
  (local.set $n (i64.div_u (local.get $n)(i64.const 10)))(br_if $digits (i64.ne (local.get $n)(i64.const 0))))
 (if (local.get $negative)(then (local.set $p (i32.sub (local.get $p)(i32.const 1)))(i32.store8 (local.get $p)(i32.const 45))))
 (local.set $p (call $string (local.get $p)(i32.sub (local.get $end)(local.get $p))))
 (i32.store (local.get $p)(i32.const 2051))(local.get $p))
(func $utf8 (param $p i32)(param $n i32)(result i32)
 (local $i i32)(local $b i32)(local $k i32)(local $v i32)(local $min i32)
 (block $done (loop $next
  (br_if $done (i32.eq (local.get $i)(local.get $n)))
  ;; Word loads are used only when all eight bytes are in range.
  (if (i32.ge_u (i32.sub (local.get $n)(local.get $i))(i32.const 8))(then
   (if (i64.eqz (i64.and (i64.load align=1 (i32.add (local.get $p)(local.get $i)))
                        (i64.const 0x8080808080808080)))
    (then (local.set $i (i32.add (local.get $i)(i32.const 8)))(br $next)))))
  (local.set $b (i32.load8_u (i32.add (local.get $p)(local.get $i))))(local.set $i (i32.add (local.get $i)(i32.const 1)))
  (br_if $next (i32.lt_u (local.get $b)(i32.const 128)))
  (if (i32.or (i32.lt_u (local.get $b)(i32.const 194))(i32.gt_u (local.get $b)(i32.const 244)))(then (return (i32.const 0))))
  (local.set $k (i32.const 1))(local.set $min (i32.const 128))(local.set $v (i32.and (local.get $b)(i32.const 31)))
  (if (i32.ge_u (local.get $b)(i32.const 224))(then (local.set $k (i32.const 2))(local.set $min (i32.const 2048))(local.set $v (i32.and (local.get $b)(i32.const 15)))))
  (if (i32.ge_u (local.get $b)(i32.const 240))(then (local.set $k (i32.const 3))(local.set $min (i32.const 65536))(local.set $v (i32.and (local.get $b)(i32.const 7)))))
  (if (i32.gt_u (local.get $k)(i32.sub (local.get $n)(local.get $i)))(then (return (i32.const 0))))
  (loop $continuation
   (local.set $b (i32.load8_u (i32.add (local.get $p)(local.get $i))))(local.set $i (i32.add (local.get $i)(i32.const 1)))
   (if (i32.ne (i32.and (local.get $b)(i32.const 192))(i32.const 128))(then (return (i32.const 0))))
   (local.set $v (i32.or (i32.shl (local.get $v)(i32.const 6))(i32.and (local.get $b)(i32.const 63))))
   (local.set $k (i32.sub (local.get $k)(i32.const 1)))(br_if $continuation (local.get $k)))
  (if (i32.or (i32.lt_u (local.get $v)(local.get $min))(i32.gt_u (local.get $v)(i32.const 1114111)))(then (return (i32.const 0))))
  (if (i32.and (i32.ge_u (local.get $v)(i32.const 55296))(i32.le_u (local.get $v)(i32.const 57343)))(then (return (i32.const 0))))
  (br $next))) (i32.const 1))
;; The caller establishes cursor <= end within linear memory. Limiting n
;; to the remaining bytes also ensures the successful advance cannot wrap.
;; Return the current address, the next cursor, and a success flag.
(func $take (param $cursor i32)(param $end i32)(param $n i32)(result i32 i32 i32)
 (if (i32.gt_u (local.get $n)(i32.sub (local.get $end)(local.get $cursor)))
  (then (return (i32.const 0)(local.get $cursor)(i32.const 0))))
 (local.get $cursor)(i32.add (local.get $cursor)(local.get $n))(i32.const 1))
;; Return the decoded word, the next cursor, and a success flag.
(func $word (param $cursor i32)(param $end i32)(result i32 i32 i32)
 (if (i32.lt_u (i32.sub (local.get $end)(local.get $cursor))(i32.const 4))
  (then (return (i32.const 0)(local.get $cursor)(i32.const 0))))
 (i32.load (local.get $cursor))(i32.add (local.get $cursor)(i32.const 4))(i32.const 1))
;; Consume a length-prefixed byte sequence. The returned slice is borrowed.
(func $read_bytes (param $cursor i32)(param $end i32)(result i32 i32 i32 i32)
 (local $n i32)
 (call $word (local.get $cursor)(local.get $end))
 (i32.eqz)(if (then (return (i32.const 0)(i32.const 0)(local.get $cursor)(i32.const 0))))
 (local.set $cursor)(local.set $n)
 (if (i32.gt_u (local.get $n)(i32.sub (local.get $end)(local.get $cursor)))
  (then (return (i32.const 0)(i32.const 0)(local.get $cursor)(i32.const 0))))
 (local.get $cursor)(local.get $n)(i32.add (local.get $cursor)(local.get $n))(i32.const 1))
(func $hash (param $p i32)(param $n i32)(result i32)(local $h i32)
 (local.set $h (i32.const -2128831035))
 ;; FNV-1a is unchanged. Four steps share one loop condition and pointer advance.
 (block $tail (loop $group
  (br_if $tail (i32.lt_u (local.get $n)(i32.const 4)))
  (local.set $h
   (i32.mul (i32.xor
    (i32.mul (i32.xor
     (i32.mul (i32.xor
      (i32.mul (i32.xor (local.get $h)(i32.load8_u (local.get $p)))(i32.const 16777619))
      (i32.load8_u offset=1 (local.get $p)))(i32.const 16777619))
     (i32.load8_u offset=2 (local.get $p)))(i32.const 16777619))
    (i32.load8_u offset=3 (local.get $p)))(i32.const 16777619)))
  (local.set $p (i32.add (local.get $p)(i32.const 4)))
  (local.set $n (i32.sub (local.get $n)(i32.const 4)))
  (br $group)))
 ;; The word loop leaves at most three bytes. Keep their offsets fixed.
 (block $done
  (br_if $done (i32.eqz (local.get $n)))
  (local.set $h (i32.mul (i32.xor (local.get $h)(i32.load8_u (local.get $p)))(i32.const 16777619)))
  (br_if $done (i32.eq (local.get $n)(i32.const 1)))
  (local.set $h (i32.mul (i32.xor (local.get $h)(i32.load8_u offset=1 (local.get $p)))(i32.const 16777619)))
  (br_if $done (i32.eq (local.get $n)(i32.const 2)))
  (local.set $h (i32.mul (i32.xor (local.get $h)(i32.load8_u offset=2 (local.get $p)))(i32.const 16777619))))
 (local.get $h))
;; The request range is already inside memory. Advance over one length-prefixed
;; field, or return zero. Both tests use the remaining length before adding.
(func $request_next (param $at i32)(param $limit i32)(result i32)(local $size i32)
 (if (i32.lt_u (i32.sub (local.get $limit)(local.get $at))(i32.const 4))
  (then (return (i32.const 0))))
 (local.set $size (i32.load (local.get $at)))
 (local.set $at (i32.add (local.get $at)(i32.const 4)))
 (if (i32.gt_u (local.get $size)(i32.sub (local.get $limit)(local.get $at)))
  (then (return (i32.const 0))))
 (i32.add (local.get $at)(local.get $size)))
(func $validate (param $p i32)(param $n i32)(result i32)
 (; REQUIRED_FIELD_COUNTER ;)(local $count i32)(local $at i32)(local $limit i32)(local $record i32)(local $name i32)(local $len i32)(local $value i32)(local $slot i32)(local $cell i32)(local $old i32)
 (if (i32.lt_u (local.get $n)(i32.const 4))(then (return (i32.const 0))))
 (local.set $count (i32.load (local.get $p)))
 (if (i32.gt_u (local.get $count)(i32.const 4096))(then (return (i32.const 0))))
 (call $init_request_slots (local.get $count))
 (local.set $limit (i32.add (local.get $p)(local.get $n)))
 (local.set $at (i32.add (local.get $p)(i32.const 4)))
 (block $done (loop $next (br_if $done (i32.eqz (local.get $count)))
  (local.set $record (local.get $at))
  (if (i32.eqz (local.tee $at (call $request_next (local.get $at)(local.get $limit))))
   (then (return (i32.const 0))))
  (local.set $name (i32.add (local.get $record)(i32.const 4)))
  (local.set $len (i32.sub (local.get $at)(local.get $name)))
  ;; BEGIN_REQUEST_INDEX
  (if (i32.eqz (call $utf8 (local.get $name)(local.get $len)))(then (return (i32.const 0))))
  (if (i32.ge_u (local.get $len)(i32.const 5))(then
   (if (i32.and (i32.eq (i32.load (local.get $name))(i32.const 1801675122))(i32.eq (i32.load8_u offset=4 (local.get $name))(i32.const 46)))(then (return (i32.const 0))))))
  (local.set $slot (i32.and (call $hash (local.get $name)(local.get $len))(global.get $request_mask)))
  (block $inserted (loop $probe
   (local.set $cell (i32.add (global.get $request_slots)(i32.shl (local.get $slot)(i32.const 2))))(local.set $old (i32.load (local.get $cell)))
   (if (i32.eqz (local.get $old))(then (i32.store (local.get $cell)(local.get $record))(br $inserted)))
   (if (i32.eq (i32.load (local.get $old))(local.get $len))(then
    (if (call $equal_bytes (i32.add (local.get $old)(i32.const 4))(local.get $name)(local.get $len))(then (return (i32.const 0))))))
   (local.set $slot (i32.and (i32.add (local.get $slot)(i32.const 1))(global.get $request_mask)))(br $probe)))
  ;; END_REQUEST_INDEX
  (if (i32.eqz (local.tee $at
   (; REQUEST_VALUE ;) (call $request_next (local.get $at)(local.get $limit))
   ))(then (return (i32.const 0))))
  ;; OPTIONAL_REQUEST_FIELDS
  (local.set $count (i32.sub (local.get $count)(i32.const 1)))(br $next)))
 ;; REQUIRED_REQUEST_FIELDS
 ;; The body is the final field. Its length must match all remaining bytes.
 (if (i32.lt_u (i32.sub (local.get $limit)(local.get $at))(i32.const 4))(then (return (i32.const 0))))
 (local.set $value (i32.add (local.get $at)(i32.const 4)))
 (if (i32.ne (i32.load (local.get $at))(i32.sub (local.get $limit)(local.get $value)))(then (return (i32.const 0))))
 ;; REQUEST_BODY
 (i32.const 1))
;; BEGIN_REQUEST_LOOKUP
;; With no fixed key set, keep the same linear probe and at most half
;; occupancy for the validated count (up to 4096 fields). Both globals
;; belong to the request's RubyState in the WasmGC backend.
(global $request_slots (mut i32) (i32.const 0))
(global $request_mask (mut i32) (i32.const 0))
(func $init_request_slots (param $count i32)(local $slots i32)(local $size i32)
 (local.set $slots (i32.const 16))
 (block $ready (loop $grow
  (br_if $ready (i32.ge_u (local.get $slots)(i32.shl (local.get $count)(i32.const 1))))
  (local.set $slots (i32.shl (local.get $slots)(i32.const 1)))
  (br $grow)))
 (global.set $request_mask (i32.sub (local.get $slots)(i32.const 1)))
 (local.set $size (i32.shl (local.get $slots)(i32.const 2)))
 (global.set $request_slots (call $alloc (local.get $size)))
 (memory.fill (global.get $request_slots)(i32.const 0)(local.get $size)))
;; The caller supplies the low hash bits for its constant key.
;; Return one String materialized directly in the requested encoding.
(func $lookup (param $name i32)(param $len i32)(param $slot i32)(param $encoding i32)(result i32)
 (local $record i32)
 (local.set $slot (i32.and (local.get $slot)(global.get $request_mask)))
 (loop $probe
  (local.set $record (i32.load (i32.add (global.get $request_slots)(i32.shl (local.get $slot)(i32.const 2)))))
  (if (i32.eqz (local.get $record))(then
   ;; DEFERRED_HEADER
   (return (i32.const 0))))
  (if (i32.eq (i32.load (local.get $record))(local.get $len))(then
   (if (call $equal_bytes (i32.add (local.get $record)(i32.const 4))(local.get $name)(local.get $len))(then
    (local.set $record (i32.add (i32.add (local.get $record)(i32.const 4))(local.get $len)))
    ;; Negative encoding requests membership only.
    (if (i32.lt_s (local.get $encoding)(i32.const 0))(then (return (i32.const 1))))
    ;; JS_REQUEST_VALUE
    (return (call $string_from_span (i32.add (local.get $record)(i32.const 4))
      (i32.load (local.get $record))(i32.or (i32.const 3)(i32.shl (local.get $encoding)(i32.const 8)))))))))
  (local.set $slot (i32.and (i32.add (local.get $slot)(i32.const 1))(global.get $request_mask)))(br $probe)) unreachable)
;; END_REQUEST_LOOKUP
(func $put_string (param $p i32)(param $v i32)(result i32)(local $n i32)
 (local.set $n (i32.load offset=4 (local.get $v)))(i32.store (local.get $p)(local.get $n))
 (memory.copy (i32.add (local.get $p)(i32.const 4))(call $string_data (local.get $v))(local.get $n))
 (i32.add (i32.add (local.get $p)(i32.const 4))(local.get $n)))
;; Scan a span beginning at a character boundary. Return the bytes and characters consumed.
;; Invalid UTF-8 bytes each occupy one character.
(func $scan_characters (param $s i32)(param $from i32)(param $limit i32)(param $bytes i32)(result i32 i32)
 (local $p i32)(local $n i32)(local $i i32)(local $count i32)(local $b i32)(local $width i32)
 (local $available i32)(local $remaining i32)(local $begin i32)(local $end i32)(local $bits i32)
 (local.set $n (i32.sub (i32.load offset=4 (local.get $s))(local.get $from)))
 (local.set $n (select (local.get $bytes)(local.get $n)(i32.lt_u (local.get $bytes)(local.get $n))))
 (local.set $end (select (local.get $limit)(local.get $n)(i32.lt_u (local.get $limit)(local.get $n))))
 (if (i32.or (i32.eqz (local.get $end))(i32.ne (i32.load16_u (local.get $s))(i32.const 3)))(then
  (return (local.get $end)(local.get $end))))
 (local.set $p (i32.add (call $string_data (local.get $s))(local.get $from)))
 ;; Test short ASCII spans without a byte loop. Reads stay within the span,
 ;; even when the character limit is smaller than the string length.
 (if (i32.le_u (local.get $end)(i32.const 8))(then
  (local.set $bits
   (if (result i32) (i32.ge_u (local.get $end)(i32.const 4))
    (then (i32.and (i32.or (i32.load align=1 (local.get $p))
     (i32.load align=1 (i32.add (local.get $p)(i32.sub (local.get $end)(i32.const 4)))))
     (i32.const 0x80808080)))
    (else (if (result i32) (i32.ge_u (local.get $end)(i32.const 2))
     (then (i32.and (i32.or (i32.load16_u align=1 (local.get $p))
      (i32.load16_u align=1 (i32.add (local.get $p)(i32.sub (local.get $end)(i32.const 2)))))
      (i32.const 0x8080)))
     (else (i32.and (i32.load8_u (local.get $p))(i32.const 128)))))))
  (if (i32.eqz (local.get $bits))(then (return (local.get $end)(local.get $end))))))
 (loop $next
  ;; In the ASCII run, a byte is a character and the two limits share one bound.
  (block $multibyte
   (block $tail (loop $word
    (br_if $tail (i32.lt_u (i32.sub (local.get $end)(local.get $i))(i32.const 8)))
    (br_if $tail (i64.ne (i64.and (i64.load align=1 (i32.add (local.get $p)(local.get $i)))
     (i64.const 0x8080808080808080))(i64.const 0)))
    (local.set $i (i32.add (local.get $i)(i32.const 8)))
    (br $word)))
   (loop $byte
    (if (i32.eq (local.get $i)(local.get $end))(then
     (return (local.get $i)(i32.add (local.get $count)(i32.sub (local.get $i)(local.get $begin))))))
    (br_if $multibyte (i32.ge_u (local.tee $b (i32.load8_u (i32.add (local.get $p)(local.get $i))))(i32.const 128)))
    (local.set $i (i32.add (local.get $i)(i32.const 1)))
    (br $byte)))
  (local.set $width (i32.const 1))
  (if (i32.le_u (i32.sub (local.get $b)(i32.const 194))(i32.const 50))(then
   (local.set $width (i32.add (i32.const 2)
    (i32.add (i32.ge_u (local.get $b)(i32.const 224))(i32.ge_u (local.get $b)(i32.const 240)))))))
  (if (i32.gt_u (local.get $width)(i32.sub (local.get $n)(local.get $i)))(then (local.set $width (i32.const 1))))
  (if (i32.gt_u (local.get $width)(i32.const 1))(then
   (if (i32.eqz (call $utf8 (i32.add (local.get $p)(local.get $i))(local.get $width)))(then (local.set $width (i32.const 1))))))
  (local.set $count (i32.add (local.get $count)(i32.add (i32.sub (local.get $i)(local.get $begin))(i32.const 1))))
  (local.set $i (i32.add (local.get $i)(local.get $width)))
  (local.set $begin (local.get $i))
  (local.set $available (i32.sub (local.get $n)(local.get $i)))
  (local.set $remaining (i32.sub (local.get $limit)(local.get $count)))
  (local.set $end (i32.add (local.get $i)
   (select (local.get $available)(local.get $remaining)(i32.lt_u (local.get $available)(local.get $remaining)))))
  (br $next)) unreachable)
(func $characters (param $s i32)(result i32)(local $count i32)
 ;; JS_CHARACTERS
 (call $scan_characters (local.get $s)(i32.const 0)(i32.const -1)(i32.const -1))
 (local.set $count)(drop)(local.get $count))
(func $character_offset (param $s i32)(param $i i64)(result i64)
 (call $scan_characters (local.get $s)(i32.const 0)(i32.wrap_i64 (local.get $i))(i32.const -1))
 (drop)(i64.extend_i32_u))
(func $char_slice (param $s i32)(param $first i64)(param $count i64)(param $single i32)(result i32)
 (local $len i32)(local $start i32)(local $seen i32)(local $size i32)(local $limit i32)(local $out i32)
 ;; JS_SLICE
 (if (i64.lt_s (local.get $count)(i64.const 0))(then (return (i32.const 0))))
 (local.set $len (i32.load offset=4 (local.get $s)))
 (if (i64.lt_s (local.get $first)(i64.const 0))
  (then (local.set $first (i64.add (local.get $first)(i64.extend_i32_u (call $characters (local.get $s)))))))
 (if (i64.gt_u (local.get $first)(i64.extend_i32_u (local.get $len)))
  (then (return (i32.const 0))))
 (if (i64.ne (local.get $first)(i64.const 0))(then
  (call $scan_characters (local.get $s)(i32.const 0)(i32.wrap_i64 (local.get $first))(i32.const -1))
  (local.set $seen)(local.set $start)
  (if (i32.ne (local.get $seen)(i32.wrap_i64 (local.get $first)))(then (return (i32.const 0))))))
 (if (i32.and (local.get $single)(i32.eq (local.get $start)(local.get $len)))
  (then (return (i32.const 0))))
 (local.set $limit (i32.sub (local.get $len)(local.get $start)))
 (if (i64.lt_u (local.get $count)(i64.extend_i32_u (local.get $limit)))
  (then (local.set $limit (i32.wrap_i64 (local.get $count)))))
 (if (local.get $limit)(then
  (call $scan_characters (local.get $s)(local.get $start)(local.get $limit)(i32.const -1))
  (drop)(local.set $size)))
 ;; The two scans have already bounded this byte slice.
 ;; BORROW_CHARACTER_SLICE
 (local.set $out (call $string (i32.add (call $string_data (local.get $s))(local.get $start))(local.get $size)))
 (i32.store (local.get $out)(i32.load16_u (local.get $s)))
 (local.get $out))
(func $string_range (param $s i32)(param $first i64)(param $last i64)(param $inclusive i32)(param $bytes i32)(result i32)
 (local $len i64)
 (local.set $len (i64.extend_i32_u
  (if (result i32) (local.get $bytes)
   (then (i32.load offset=4 (local.get $s)))
   (else (call $characters (local.get $s))))))
 (if (i64.lt_s (local.get $first)(i64.const 0))
  (then (local.set $first (i64.add (local.get $first)(local.get $len)))))
 (if (i64.gt_u (local.get $first)(local.get $len))(then (return (i32.const 0))))
 (if (i64.lt_s (local.get $last)(i64.const 0))
  (then (local.set $last (i64.add (local.get $last)(local.get $len)))))
 (if (i64.ge_s (local.get $last)(local.get $len))
  (then (local.set $last (local.get $len)))
  (else (local.set $last (i64.add (local.get $last)(i64.extend_i32_u (local.get $inclusive))))))
 (if (i64.lt_s (local.get $last)(local.get $first))
  (then (local.set $last (local.get $first))))
 ;; Keep character ranges in character units, just like s[first, count].
 (local.set $last (i64.sub (local.get $last)(local.get $first)))
 (if (result i32) (local.get $bytes)
  (then (call $byteslice (local.get $s)(local.get $first)(local.get $last)))
  (else (call $char_slice (local.get $s)(local.get $first)(local.get $last)(i32.const 0)))))
(func $reencode (param $v i32)(param $encoding i32)(result i32)
 (if (i32.eqz (local.get $v))(then (return (i32.const 0))))
 (call $reencode_present (local.get $v)(local.get $encoding)))
(func $reencode_present (param $v i32)(param $encoding i32)(result i32)
 ;; JS_RETAG
 (call $string_from_span (; BORROW_SPAN ;) (call $string_data (local.get $v))(i32.load offset=4 (local.get $v))
  (i32.or (i32.and (i32.load (local.get $v))(i32.const 0x10000))
          (i32.or (i32.const 3)(i32.shl (local.get $encoding)(i32.const 8))))))

(func $ascii (param $s i32)(result i32)(local $p i32)(local $n i32)(local $last i32)
 ;; JS_ASCII
 (local.set $n (i32.load offset=4 (local.get $s)))
 (if (i32.eqz (local.get $n))(then (return (i32.const 1))))
 (local.set $p (call $string_data (local.get $s)))
 (if (i32.lt_u (local.get $n)(i32.const 8))(then
  (if (i32.ge_u (local.get $n)(i32.const 4))(then
   (return (i32.eqz (i32.and (i32.or (i32.load align=1 (local.get $p))
    (i32.load align=1 (i32.add (local.get $p)(i32.sub (local.get $n)(i32.const 4)))))
    (i32.const 0x80808080))))))
  (if (i32.ge_u (local.get $n)(i32.const 2))(then
   (return (i32.eqz (i32.and (i32.or (i32.load16_u align=1 (local.get $p))
    (i32.load16_u align=1 (i32.add (local.get $p)(i32.sub (local.get $n)(i32.const 2)))))
    (i32.const 0x8080))))))
  (return (i32.lt_u (i32.load8_u (local.get $p))(i32.const 128)))))
 (local.set $last (i32.add (local.get $p)(i32.sub (local.get $n)(i32.const 8))))
 ;; Check four words at a time, with a final in-range word for the tail.
 (block $words (loop $group
  (br_if $words (i32.lt_s (i32.sub (local.get $last)(local.get $p))(i32.const 24)))
  (if (i64.ne (i64.and (i64.or
   (i64.or (i64.load align=1 (local.get $p))(i64.load offset=8 align=1 (local.get $p)))
   (i64.or (i64.load offset=16 align=1 (local.get $p))(i64.load offset=24 align=1 (local.get $p))))
   (i64.const 0x8080808080808080))(i64.const 0))(then (return (i32.const 0))))
  (local.set $p (i32.add (local.get $p)(i32.const 32)))
  (br $group)))
 (block $tail (loop $word
  (br_if $tail (i32.ge_u (local.get $p)(local.get $last)))
  (if (i64.ne (i64.and (i64.load align=1 (local.get $p))(i64.const 0x8080808080808080))(i64.const 0))
   (then (return (i32.const 0))))
  (local.set $p (i32.add (local.get $p)(i32.const 8)))
  (br $word)))
 (i64.eqz (i64.and (i64.load align=1 (local.get $last))(i64.const 0x8080808080808080))))
(func $copy (param $v i32)(result i32)
 (if (i32.eqz (local.get $v))(then (return (i32.const 0))))
 (call $copy_present (local.get $v)))
(func $copy_present (param $v i32)(result i32)
 ;; JS_COPY
 (call $string_from_span (; BORROW_SPAN ;) (call $string_data (local.get $v))(i32.load offset=4 (local.get $v))
  ;; A complete copy (including Hash key duplication) drops frozen state.
  (i32.and (i32.load (local.get $v))(i32.const 0x1ffff))))
(func $byteslice (param $s i32)(param $start i64)(param $count i64)(result i32)(local $len i64)(local $n i64)(local $id i32)
 (local.set $len (i64.extend_i32_u (i32.load offset=4 (local.get $s))))
 (if (i64.lt_s (local.get $start)(i64.const 0))(then (local.set $start (i64.add (local.get $start)(local.get $len)))))
 (if (i32.or (i64.lt_s (local.get $count)(i64.const 0))(i64.gt_u (local.get $start)(local.get $len)))(then (return (i32.const 0))))
 (local.set $n (i64.sub (local.get $len)(local.get $start)))
 (if (i64.gt_u (local.get $n)(local.get $count))(then (local.set $n (local.get $count))))
 ;; Only a complete slice can inherit the byte proof unconditionally.
 (if (i64.eq (local.get $n)(local.get $len))(then (return (call $copy_present (local.get $s)))))
 (if (i64.eqz (local.get $n))(then
  (return (call $string_from_span (i32.const 0)(i32.const 0)(i32.load16_u (local.get $s))))))
 ;; JS_BYTE_SLICE
 (call $string_from_span
  (i32.add (; BORROW_SPAN ;) (call $string_data (local.get $s))(i32.wrap_i64 (local.get $start)))
  (i32.wrap_i64 (local.get $n))(i32.load16_u (local.get $s))))
(func $byte_at (param $s i32)(param $index i64)(result i32)(local $len i64)(local $id i32)
 (local.set $len (i64.extend_i32_u (i32.load offset=4 (local.get $s))))
 (if (i64.lt_s (local.get $index)(i64.const 0))(then (local.set $index (i64.add (local.get $index)(local.get $len)))))
 (if (i64.ge_u (local.get $index)(local.get $len))(then (return (i32.const 0))))
 ;; JS_BYTE_AT
 (call $integer (i64.extend_i32_u (i32.load8_u (i32.add (call $string_data (local.get $s))(i32.wrap_i64 (local.get $index)))))))
;; XOR turns matching bytes into zeroes. Borrow can mark bytes after the
;; first zero, but cannot change the position of the first marked byte.
(func $zero_byte_mask (param $word i64)(result i64)
 (i64.and
  (i64.and (i64.sub (local.get $word)(i64.const 0x0101010101010101))
           (i64.xor (local.get $word)(i64.const -1)))
  (i64.const 0x8080808080808080)))

;; Find the first of either byte in [p, end), or return end.
;; Passing the same byte twice searches for a single byte.
(func $find_either_byte (param $p i32)(param $end i32)(param $first i32)(param $second i32)(result i32)
 (local $a i64)(local $b i64)(local $word i64)(local $matches i64)(local $byte i32)
 (if (i32.ge_u (i32.sub (local.get $end)(local.get $p))(i32.const 8))
  (then
   (local.set $a (i64.mul (i64.extend_i32_u (local.get $first))(i64.const 0x0101010101010101)))
   (local.set $b (i64.mul (i64.extend_i32_u (local.get $second))(i64.const 0x0101010101010101)))
   (block $tail (loop $words
    (local.set $word (i64.load align=1 (local.get $p)))
    (local.set $matches (i64.or
     (call $zero_byte_mask (i64.xor (local.get $word)(local.get $a)))
     (call $zero_byte_mask (i64.xor (local.get $word)(local.get $b)))))
    (if (i64.ne (local.get $matches)(i64.const 0))
     (then (return (i32.add (local.get $p)
      (i32.shr_u (i32.wrap_i64 (i64.ctz (local.get $matches)))(i32.const 3))))))
    (local.set $p (i32.add (local.get $p)(i32.const 8)))
    (br_if $words (i32.ge_u (i32.sub (local.get $end)(local.get $p))(i32.const 8)))))))
 (block $done (loop $bytes
  (br_if $done (i32.eq (local.get $p)(local.get $end)))
  (local.set $byte (i32.load8_u (local.get $p)))
  (br_if $done (i32.or (i32.eq (local.get $byte)(local.get $first))
                      (i32.eq (local.get $byte)(local.get $second))))
  (local.set $p (i32.add (local.get $p)(i32.const 1)))
  (br $bytes)))
 (local.get $p))

(func $byte_find_from (param $a i32)(param $b i32)(param $mode i32)(param $i i32)(result i32)
 (local $an i32)(local $bn i32)(local $last i32)(local $ap i32)(local $bp i32)(local $byte i32)(local $end i32)
 (local.set $an (i32.load offset=4 (local.get $a)))(local.set $bn (i32.load offset=4 (local.get $b)))
 (if (i32.gt_u (local.get $bn)(local.get $an))(then (return (i32.const -1))))
 (local.set $last (i32.sub (local.get $an)(local.get $bn)))
 (if (i32.eqz (local.get $mode))(then (local.set $last (i32.const 0))))
 (if (i32.eq (local.get $mode)(i32.const 1))(then (local.set $i (local.get $last))))
 (if (i32.gt_u (local.get $i)(local.get $last))(then (return (i32.const -1))))
 (if (i32.eqz (local.get $bn))(then (return (local.get $i))))
 (local.set $ap (; BORROW_SPAN ;) (call $string_data (local.get $a)))
 ;; MATERIALIZE_SEARCH
 (local.set $bp (call $string_data (local.get $b)))
 (if (i32.and (i32.eq (local.get $bn)(i32.const 1))(i32.eq (local.get $mode)(i32.const 2)))(then
  (local.set $byte (i32.load8_u (local.get $bp)))
  (local.set $end (i32.add (local.get $ap)(local.get $an)))
  (local.set $i (call $find_either_byte (i32.add (local.get $ap)(local.get $i))
   (local.get $end)(local.get $byte)(local.get $byte)))
  (return (select (i32.const -1)(i32.sub (local.get $i)(local.get $ap))
   (i32.eq (local.get $i)(local.get $end))))))
 (loop $search
  (if (call $equal_bytes (i32.add (local.get $ap)(local.get $i))(local.get $bp)(local.get $bn))(then (return (local.get $i))))
  (if (i32.eq (local.get $i)(local.get $last))(then (return (i32.const -1))))
  (local.set $i (i32.add (local.get $i)(i32.const 1)))(br $search)) unreachable)
(func $byte_find (param $a i32)(param $b i32)(param $mode i32)(result i32)
 (call $byte_find_from (local.get $a)(local.get $b)(local.get $mode)(i32.const 0)))
(func $contains (param $a i32)(param $b i32)(param $mode i32)(result i32)
 (i32.ne (call $byte_find (local.get $a)(local.get $b)(local.get $mode))(i32.const -1)))
;; An ASCII needle cannot start inside a valid multibyte character.
;; A match returns its position plus one so a fresh local represents nil.
(func $string_index_position (param $s i32)(param $needle i32)(param $start i64)(result i32)
 (local $at i32)(local $from i32)(local $count i32)(local $extra i32)
 (if (i64.lt_s (local.get $start)(i64.const 0))
  (then (local.set $start (i64.add (local.get $start)(i64.extend_i32_u (call $characters (local.get $s)))))))
 (if (i64.gt_u (local.get $start)(i64.extend_i32_u (i32.load offset=4 (local.get $s))))
  (then (return (i32.const 0))))
 (if (i64.ne (local.get $start)(i64.const 0))(then
  (call $scan_characters (local.get $s)(i32.const 0)(i32.wrap_i64 (local.get $start))(i32.const -1))
  (local.set $count)(local.set $from)
  (if (i64.lt_u (i64.extend_i32_u (local.get $count))(local.get $start))(then (return (i32.const 0))))))
 (local.set $at (call $byte_find_from (local.get $s)(local.get $needle)(i32.const 2)(local.get $from)))
 (if (i32.eq (local.get $at)(i32.const -1))(then (return (i32.const 0))))
 (if (i32.ne (local.get $at)(local.get $from))(then
  (call $scan_characters (local.get $s)(local.get $from)(i32.const -1)(i32.sub (local.get $at)(local.get $from)))
  (local.set $extra)(drop)))
 (i32.add (i32.add (local.get $count)(local.get $extra))(i32.const 1)))

(func $character_position_value (param $position i32)(result i32)
 (if (i32.eqz (local.get $position))(then (return (i32.const 0))))
 (call $integer (i64.extend_i32_u (i32.sub (local.get $position)(i32.const 1)))))
(func $line_end (param $s i32)(param $start i64)(result i32)(local $n i32)(local $i i32)
 (local.set $n (i32.load offset=4 (local.get $s)))
 (if (i64.ge_u (local.get $start)(i64.extend_i32_u (local.get $n)))(then (return (local.get $n))))
 (local.set $i (i32.wrap_i64 (local.get $start)))
 (loop $scan
  (if (i32.eq (i32.load8_u (i32.add (call $string_data (local.get $s))(local.get $i)))(i32.const 10))(then (return (i32.add (local.get $i)(i32.const 1)))))
  (local.set $i (i32.add (local.get $i)(i32.const 1)))
  (br_if $scan (i32.lt_u (local.get $i)(local.get $n)))) (local.get $n))
(func $valid_string (param $s i32) (result i32)
 (if (i32.eq (i32.load16_u (local.get $s))(i32.const 1027))(then (return (i32.const 1))))
 (if (i32.eq (i32.load16_u (local.get $s))(i32.const 2051))(then (return (call $ascii (local.get $s)))))
 (call $host_text_valid (local.get $s)))
;; WIT string and UTF-8 Ruby String observe the same byte property.
;; Never apply this shortcut to Ruby's US-ASCII encoding check.
(func $host_text_valid (param $s i32)(result i32)
 (if (i32.load8_u offset=2 (local.get $s))(then (return (i32.const 1))))
 (call $utf8 (call $string_data (local.get $s))(i32.load offset=4 (local.get $s))))
(func $class_bit (param $value i32)(result i32)
 (local $tag i32)(local $index i32)
 (if (i32.eqz (local.get $value))(then (return (i32.const 1))))
 (local.set $tag (i32.load8_u (local.get $value)))
 (if (i32.eq (local.get $tag)(i32.const 2))
  (then (return (select (i32.const 32)(i32.const 4)(i32.load offset=4 (local.get $value))))))
 ;; Tags 5 through 9 map to bit positions 6, 6, 4, 4, 7, low nibble first.
 (local.set $tag (select
  (i32.and (i32.shr_u (i32.const 0x74466)(i32.shl
   (local.tee $index (i32.sub (local.get $tag)(i32.const 5)))(i32.const 2)))(i32.const 15))
  (local.get $tag)(i32.lt_u (local.get $index)(i32.const 5))))
 (i32.shl (i32.const 1)(local.get $tag)))
