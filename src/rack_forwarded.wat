;; Lower Rack 3.2.7's bounded Forwarded parser. Ruby trims NUL with
;; strip/lstrip, while the ASCII whitespace regexp leaves NUL intact.
(func $forwarded_separator (param $c i32) (result i32)
 (i32.or (call $space (local.get $c))
  (i32.or (i32.eq (local.get $c) (i32.const 44)) (i32.eq (local.get $c) (i32.const 59)))))
(func $forwarded_key (param $p i32) (param $length i32) (result i32)
 (local $word i64)
 (if (i32.or (i32.lt_u (local.get $length) (i32.const 2))
              (i32.gt_u (local.get $length) (i32.const 5))) (then (return (i32.const 0))))
 (local.set $word (i64.and
  (i64.or (i64.load align=1 (local.get $p)) (i64.const 0x2020202020))
  (i64.sub (i64.shl (i64.const 1)
    (i64.shl (i64.extend_i32_u (local.get $length)) (i64.const 3))) (i64.const 1))))
 (if (i64.eq (local.get $word) (i64.const 0x7962)) (then (return (i32.const 1))))
 (if (i64.eq (local.get $word) (i64.const 0x726f66)) (then (return (i32.const 2))))
 (if (i64.eq (local.get $word) (i64.const 0x74736f68)) (then (return (i32.const 3))))
 (if (i64.eq (local.get $word) (i64.const 0x6f746f7270)) (then (return (i32.const 4))))
 (i32.const 0))
;; Private result: four heads, four tails and four counts, followed by
;; linked records containing a next pointer, byte span and quoted flag.
(func $rack_forwarded_parse (param $header i32)(param $source i32)(param $length i32)(result i32)
 (local $base i32) (local $end i32) (local $at i32)
 (local $first i32) (local $last i32) (local $mark i32) (local $c i32)
 (local $key i32) (local $params i32) (local $escapes i32)
 (local $scratch i32) (local $used i32) (local $width i32)
 (local $quoted i32) (local $records i32) (local $entry i32) (local $slot i32)
 (local.set $base (local.get $source))
 (local.set $end (i32.add (local.get $base) (local.get $length)))
 ;; The snapshot itself backs parsed spans unless parsing needs to edit it.
 (if (i32.ne (call $find_either_byte (local.get $base) (local.get $end) (i32.const 10) (i32.const 92))
             (local.get $end)) (then
  (local.set $base (call $alloc (i32.add (local.get $length) (i32.const 8))))
  (local.set $first (local.get $source))
  (local.set $end (i32.add (local.get $base) (local.get $length)))
  (local.set $at (local.get $base))
  (loop $translate
   (local.set $c (i32.load8_u (local.get $first)))
   (i32.store8 (local.get $at) (select (i32.const 59) (local.get $c) (i32.eq (local.get $c) (i32.const 10))))
   (local.set $at (i32.add (local.get $at) (i32.const 1)))
   (local.set $first (i32.add (local.get $first) (i32.const 1)))
   (br_if $translate (i32.lt_u (local.get $at) (local.get $end))))))
 (local.set $at (local.get $base))
 (block $done (loop $next
  (loop $separators
   (br_if $done (i32.ge_u (local.get $at) (local.get $end)))
   (if (call $forwarded_separator (i32.load8_u (local.get $at))) (then
    (local.set $at (i32.add (local.get $at) (i32.const 1)))
    (br $separators))))
  (local.set $first (local.get $at))
  (loop $equals
   (br_if $done (i32.ge_u (local.get $at) (local.get $end)))
   (if (i32.ne (i32.load8_u (local.get $at)) (i32.const 61)) (then
    (local.set $at (i32.add (local.get $at) (i32.const 1)))
    (br $equals))))
  (local.set $params (i32.add (local.get $params) (i32.const 1)))
  (if (i32.gt_u (local.get $params) (i32.const 1024)) (then (return (i32.const 0))))
  (local.set $last (local.get $at))
  (local.set $at (i32.add (local.get $at) (i32.const 1)))
  (block $key_trimmed (loop $trim_key_end
   (br_if $key_trimmed (i32.eq (local.get $first) (local.get $last)))
   (br_if $key_trimmed (i32.eqz (call $trim_byte (i32.load8_u (i32.sub (local.get $last) (i32.const 1))))))
   (local.set $last (i32.sub (local.get $last) (i32.const 1)))
   (br $trim_key_end)))
  (block $key_start (loop $trim_key_start
   (br_if $key_start (i32.eq (local.get $first) (local.get $last)))
   (br_if $key_start (i32.eqz (call $trim_byte (i32.load8_u (local.get $first)))))
   (local.set $first (i32.add (local.get $first) (i32.const 1)))
   (br $trim_key_start)))
  (local.set $key (call $forwarded_key (local.get $first) (i32.sub (local.get $last) (local.get $first))))
  (if (i32.eqz (local.get $key)) (then (return (i32.const 0))))
  (if (local.tee $quoted (i32.and (i32.lt_u (local.get $at) (local.get $end))
              (i32.eq (i32.load8_u (local.get $at)) (i32.const 34))))
   (then
    (local.set $at (i32.add (local.get $at) (i32.const 1)))
    (local.set $used (i32.const 0))
    ;; The normalized input is private. Unescaping writes only to the
    ;; already-consumed portion of this value, behind the read cursor.
    (local.set $scratch (local.get $at))
    (block $quoted (loop $segment
     (local.set $mark (local.get $at))
     (block $marker (loop $seek
      ;; Rack leaves the remaining header in place when no marker is found.
      (br_if $quoted (i32.ge_u (local.get $mark) (local.get $end)))
      (local.set $c (i32.load8_u (local.get $mark)))
      (br_if $marker (i32.or (i32.eq (local.get $c) (i32.const 34)) (i32.eq (local.get $c) (i32.const 92))))
      (local.set $mark (i32.add (local.get $mark) (i32.const 1)))
      (br $seek)))
     (local.set $width (i32.sub (local.get $mark) (local.get $at)))
     (memory.copy (i32.add (local.get $scratch) (local.get $used)) (local.get $at) (local.get $width))
     (local.set $used (i32.add (local.get $used) (local.get $width)))
     (local.set $at (i32.add (local.get $mark) (i32.const 1)))
     (br_if $quoted (i32.eq (local.get $c) (i32.const 34)))
     (local.set $escapes (i32.add (local.get $escapes) (i32.const 1)))
     (if (i32.gt_u (local.get $escapes) (i32.const 1024)) (then (return (i32.const 0))))
     (br_if $quoted (i32.ge_u (local.get $at) (local.get $end)))
     (local.set $width (call $char_width (local.get $header) (i32.load8_u (local.get $at))))
     (memory.copy (i32.add (local.get $scratch) (local.get $used)) (local.get $at) (local.get $width))
     (local.set $used (i32.add (local.get $used) (local.get $width)))
     (local.set $at (i32.add (local.get $at) (local.get $width)))
     (br $segment))))
   (else
    (local.set $first (local.get $at))
    (block $delimiter (loop $seek
     (br_if $delimiter (i32.ge_u (local.get $at) (local.get $end)))
     (local.set $c (i32.load8_u (local.get $at)))
     (br_if $delimiter (i32.or (i32.eq (local.get $c) (i32.const 44)) (i32.eq (local.get $c) (i32.const 59))))
     (local.set $at (i32.add (local.get $at) (i32.const 1)))
     (br $seek)))
    (local.set $last (local.get $at))
    (block $trimmed (loop $trim_end
     (br_if $trimmed (i32.eq (local.get $first) (local.get $last)))
     (local.set $c (i32.load8_u (i32.sub (local.get $last) (i32.const 1))))
     (br_if $trimmed (i32.eqz (if (result i32) (i32.eq (local.get $at) (local.get $end))
      (then (call $trim_byte (local.get $c))) (else (call $space (local.get $c))))))
     (local.set $last (i32.sub (local.get $last) (i32.const 1)))
     (br $trim_end)))
    (block $start (loop $trim_start
     (br_if $start (i32.eq (local.get $first) (local.get $last)))
     (br_if $start (i32.eqz (call $trim_byte (i32.load8_u (local.get $first)))))
     (local.set $first (i32.add (local.get $first) (i32.const 1)))
     (br $trim_start)))
    (local.set $scratch (local.get $first))
    (local.set $used (i32.sub (local.get $last) (local.get $first)))))
  (if (i32.eqz (local.get $records)) (then
   (local.set $records (call $alloc (i32.const 48)))
   (memory.fill (local.get $records) (i32.const 0) (i32.const 48))))
  (local.set $slot (i32.add (local.get $records) (i32.shl (i32.sub (local.get $key) (i32.const 1)) (i32.const 2))))
  (local.set $entry (call $alloc (i32.const 16)))
  (i32.store (local.get $entry) (i32.const 0))
  (i32.store offset=4 (local.get $entry) (local.get $scratch))
  (i32.store offset=8 (local.get $entry) (local.get $used))
  (i32.store offset=12 (local.get $entry) (local.get $quoted))
  (if (local.tee $mark (i32.load offset=16 (local.get $slot)))
   (then (i32.store (local.get $mark) (local.get $entry)))
   (else (i32.store (local.get $slot) (local.get $entry))))
  (i32.store offset=16 (local.get $slot) (local.get $entry))
  (i32.store offset=32 (local.get $slot) (i32.add (i32.load offset=32 (local.get $slot)) (i32.const 1)))
  (br $next)))
 (local.get $records))

(func $rack_forwarded (param $header i32)(param $token i32)(result i32)
 (local $source i32) (local $length i32) (local $tag i32) (local $cached i32)
 (local $entry i32) (local $count i32) (local $index i32) (local $array i32) (local $value i32)
 (if (i32.eqz (local.get $header)) (then (return (i32.const 0))))
 (local.set $length (i32.load offset=4 (local.get $header)))
 (if (i32.lt_u (local.get $length) (i32.const 3)) (then (return (i32.const 0))))
 (local.set $source (call $string_data (local.get $header)))
 (local.set $tag (i32.load16_u (local.get $header)))
 ;; The cache owns a byte snapshot. An unchanged pointer alone would
 ;; miss in-place byte edits and encoding changes to the input String.
 (block $hit
  (if (local.tee $cached (i32.load (global.get $forwarded_cache))) (then
   (if (i32.and (i32.eq (local.get $length) (i32.load offset=8 (local.get $cached)))
                (i32.eq (local.get $tag) (i32.load offset=4 (local.get $cached)))) (then
    (br_if $hit (call $equal_bytes (local.get $source)
     (i32.add (local.get $cached) (i32.const 12)) (local.get $length)))))))
  ;; Leave eight readable bytes after the snapshot for the parser's word loads.
  (local.set $cached (call $alloc (i32.add (local.get $length) (i32.const 20))))
  (i32.store offset=4 (local.get $cached) (local.get $tag))
  (i32.store offset=8 (local.get $cached) (local.get $length))
  (memory.copy (i32.add (local.get $cached) (i32.const 12)) (local.get $source) (local.get $length))
  ;; A nil result also belongs to this snapshot and can be reused.
  (i32.store (local.get $cached) (call $rack_forwarded_parse (local.get $header)
   (i32.add (local.get $cached) (i32.const 12)) (local.get $length)))
  (i32.store (global.get $forwarded_cache) (local.get $cached)))
 (if (i32.eqz (local.tee $entry (i32.load (local.get $cached)))) (then (return (i32.const 0))))
 (local.set $entry (i32.add (local.get $entry) (i32.shl (local.get $token) (i32.const 2))))
 (local.set $count (i32.load offset=32 (local.get $entry)))
 (if (i32.eqz (local.get $count)) (then (return (i32.const 0))))
 (local.set $entry (i32.load (local.get $entry)))
 (local.set $array (call $array_new (local.get $count)))
 (i32.store offset=4 (local.get $array) (local.get $count))
 ;; Results are fresh even on a cache hit. Ruby may change the returned
 ;; Array or any String without changing the private parsed byte spans.
 (loop $next
  (local.set $value (call $string (i32.load offset=4 (local.get $entry)) (i32.load offset=8 (local.get $entry))))
  (i32.store (local.get $value) (local.get $tag))
  (if (i32.load offset=12 (local.get $entry)) (then
   (if (call $ascii (local.get $value)) (then (i32.store (local.get $value) (i32.const 1027))))))
  (call $array_put (local.get $array) (local.get $index) (local.get $value))
  (local.set $index (i32.add (local.get $index) (i32.const 1)))
  (br_if $next (local.tee $entry (i32.load (local.get $entry)))))
 (local.get $array))
