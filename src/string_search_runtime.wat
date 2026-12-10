;; String#[] with a String searches bytes and duplicates the argument.
(func $string_needle_slice (param $text i32)(param $needle i32)(result i32)
 (if (i32.lt_s (call $byte_find_from (local.get $text)(local.get $needle)(i32.const 2)(i32.const 0))(i32.const 0))
  (then (return (i32.const 0))))
 (call $copy_present (local.get $needle)))

;; A byte match inside a valid UTF-8 character cannot be a character index.
;; Inspect only the possible leading bytes before the match before counting.
(func $string_index_at (param $text i32)(param $at i32)(result i32)
 (local $probe i32)(local $width i32)(local $data i32)(local $distance i32)
 (if (i32.lt_s (local.get $at)(i32.const 0))(then (return (i32.const 0))))
 (if (i32.ne (i32.load16_u (local.get $text))(i32.const 3))
  (then (return (call $character_position_value (i32.add (local.get $at)(i32.const 1))))))
 (local.set $data (call $string_data (local.get $text)))
 (local.set $probe (local.get $at))
 (block $count (loop $previous
  (br_if $count (i32.eqz (local.get $probe)))
  (local.set $probe (i32.sub (local.get $probe)(i32.const 1)))
  (local.set $distance (i32.sub (local.get $at)(local.get $probe)))
  (if (call $string_search_lead (local.get $data)(local.get $probe))(then
   (call $scan_characters (local.get $text)(local.get $probe)(i32.const 1)(i32.const -1))
   (drop)
   (local.set $width)
   (if (i32.gt_u (local.get $width)(local.get $distance))(then (return (i32.const 0))))
   (br $count)))
  (br_if $previous (i32.lt_u (local.get $distance)(i32.const 3)))))
 (call $scan_characters (local.get $text)(i32.const 0)(i32.const -1)(local.get $at))
 (local.set $at)
 (drop)
 (call $character_position_value (i32.add (local.get $at)(i32.const 1))))

(func $string_index (param $text i32)(param $needle i32)(param $offset i64)(result i32)
 (local $from i32)(local $count i32)
 (if (i64.lt_s (local.get $offset)(i64.const 0))(then
  (local.set $offset (i64.add (local.get $offset)(i64.extend_i32_u (call $characters (local.get $text)))))))
 (if (i64.gt_u (local.get $offset)(i64.extend_i32_u (i32.load offset=4 (local.get $text))))
  (then (return (i32.const 0))))
 (call $scan_characters (local.get $text)(i32.const 0)(i32.wrap_i64 (local.get $offset))(i32.const -1))
 (local.set $count)
 (local.set $from)
 (if (i32.lt_u (local.get $count)(i32.wrap_i64 (local.get $offset)))(then (return (i32.const 0))))
 (call $string_index_at (local.get $text)
  (call $byte_find_from (local.get $text)(local.get $needle)(i32.const 2)(local.get $from))))

(func $string_search_lead (param $data i32)(param $at i32)(result i32)
 (i32.ne (i32.and (i32.load8_u (i32.add (local.get $data)(local.get $at)))(i32.const 0xc0))(i32.const 0x80)))

;; mruby's reverse search looks for a UTF-8 lead within four preceding bytes.
;; When there is no lead, it backs up one byte and still makes progress.
(func $string_search_previous (param $data i32)(param $at i32)(result i32)
 (local $probe i32)
 (local.set $probe (local.get $at))
 (block $fallback (loop $previous
  (br_if $fallback (i32.eqz (local.get $probe)))
  (local.set $probe (i32.sub (local.get $probe)(i32.const 1)))
  (if (call $string_search_lead (local.get $data)(local.get $probe))(then (return (local.get $probe))))
  (br_if $previous (i32.lt_u (i32.sub (local.get $at)(local.get $probe))(i32.const 4)))))
 (i32.sub (local.get $at)(i32.const 1)))

(func $string_rindex (param $text i32)(param $needle i32)(param $offset i64)(result i32)
 (local $data i32)(local $pattern i32)(local $size i32)(local $length i32)(local $at i32)(local $limit i32)(local $unaligned i32)
 (local.set $data (call $string_data (local.get $text)))
 (local.set $size (i32.load offset=4 (local.get $text)))
 (local.set $length (i32.load offset=4 (local.get $needle)))
 (if (i32.gt_u (local.get $length)(local.get $size))(then (return (i32.const 0))))
 (if (i64.lt_s (local.get $offset)(i64.const 0))(then
  (if (i32.eq (call $characters (local.get $text))(local.get $size))
   (then
    (local.set $offset (i64.add (local.get $offset)(i64.extend_i32_u (local.get $size))))
    (if (i64.lt_s (local.get $offset)(i64.const 0))(then (return (i32.const 0))))
    (local.set $at (i32.wrap_i64 (local.get $offset))))
   (else
    (local.set $at (local.get $size))
    (loop $backtrack
     (if (i32.eqz (local.get $at))(then (return (i32.const 0))))
     (local.set $at (call $string_search_previous (local.get $data)(local.get $at)))
     (local.set $offset (i64.add (local.get $offset)(i64.const 1)))
     (br_if $backtrack (i64.lt_s (local.get $offset)(i64.const 0))))
    (if (i32.eqz (local.get $at))(then (return (i32.const 0)))))))
  (else
   (if (i64.ge_u (local.get $offset)(i64.extend_i32_u (local.get $size)))
    (then (local.set $at (local.get $size)))
    (else
     (call $scan_characters (local.get $text)(i32.const 0)(i32.wrap_i64 (local.get $offset))(i32.const -1))
     (drop)
     (local.set $at)))))
 (if (i32.eqz (local.get $length))(then (return (call $string_index_at (local.get $text)(local.get $at)))))
 (local.set $limit (i32.sub (local.get $size)(local.get $length)))
 (if (i32.gt_u (local.get $at)(local.get $limit))(then (local.set $at (local.get $limit))))
 ;; Align the starting byte the same way as mruby, even if a byte-oriented
 ;; receiver supplied the offset. A match can end inside a UTF-8 character.
 (block $aligned
  (if (call $string_search_lead (local.get $data)(local.get $at))(then (br $aligned)))
  (local.set $limit (i32.add (local.get $at)(i32.const 4)))
  (local.set $unaligned (local.get $at))
  (loop $adjust
   (local.set $at (i32.add (local.get $at)(i32.const 1)))
   (if (i32.or (i32.ge_u (local.get $at)(local.get $size))(i32.eq (local.get $at)(local.get $limit)))
    (then (local.set $at (local.get $unaligned))(br $aligned)))
   (br_if $adjust (i32.eqz (call $string_search_lead (local.get $data)(local.get $at))))))
 (local.set $pattern (call $string_data (local.get $needle)))
 (local.set $limit (i32.sub (local.get $size)(local.get $length)))
 (loop $search
  (if (i32.le_u (local.get $at)(local.get $limit))(then
   (if (call $equal_bytes (i32.add (local.get $data)(local.get $at))(local.get $pattern)(local.get $length))
    (then (return (call $string_index_at (local.get $text)(local.get $at)))))))
  (if (i32.eqz (local.get $at))(then (return (i32.const 0))))
  (local.set $at (call $string_search_previous (local.get $data)(local.get $at)))
  (br $search))
 (i32.const 0))

(func $string_order (param $left i32)(param $right i32)(result i32)
 (local $a i32)(local $b i32)(local $an i32)(local $bn i32)(local $i i32)(local $ac i32)(local $bc i32)
 (if (i32.eqz (local.get $right))(then (return (i32.const 0))))
 (local.set $a (call $string_data (local.get $left)))
 (local.set $b (call $string_data (local.get $right)))
 (local.set $an (i32.load offset=4 (local.get $left)))
 (local.set $bn (i32.load offset=4 (local.get $right)))
 (block $prefix (loop $compare
  (br_if $prefix (i32.or (i32.eq (local.get $i)(local.get $an))(i32.eq (local.get $i)(local.get $bn))))
  (local.set $ac (i32.load8_u (i32.add (local.get $a)(local.get $i))))
  (local.set $bc (i32.load8_u (i32.add (local.get $b)(local.get $i))))
  (if (i32.ne (local.get $ac)(local.get $bc))(then
   (return (call $integer (select (i64.const -1)(i64.const 1)(i32.lt_u (local.get $ac)(local.get $bc)))))))
  (local.set $i (i32.add (local.get $i)(i32.const 1)))
  (br $compare)))
 (call $integer (i64.extend_i32_s (i32.sub
  (i32.gt_u (local.get $an)(local.get $bn))(i32.lt_u (local.get $an)(local.get $bn))))))
