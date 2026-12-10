;; Map each byte to its equivalence class, then test acceptance only at EOF.
(func $binary_dfa_spans (param $s i32)(param $table i32)(param $states i32)(param $columns i32) (result i32)
 (local $size i32)(local $i i32)(local $state i32)(local $column i32)
 (local $accept i32)(local $transitions i32)
 (local.set $size (i32.load offset=4 (local.get $s)))
 (local.set $accept (i32.add (local.get $table)(i32.const 256)))
 (local.set $transitions (i32.add (local.get $accept)(local.get $states)))
 (block $done (loop $next
  (br_if $done (i32.eq (local.get $i)(local.get $size)))
  (local.set $column (i32.load8_u (i32.add (local.get $table)
   (i32.load8_u (i32.add (call $string_data (local.get $s))(local.get $i))))))
  (local.set $state (i32.load8_u (i32.add (local.get $transitions)
   (i32.add (i32.mul (local.get $state)(local.get $columns))(local.get $column)))))
  (local.set $i (i32.add (local.get $i)(i32.const 1)))
  (br $next)))
 (if (result i32) (i32.load8_u (i32.add (local.get $accept)(local.get $state)))
  (then (call $single_span (i32.const 0)(local.get $size)))
  (else (i32.const 0))))

;; ASCII word atoms exclude every high byte in a binary subject.
(func $binary_word (param $byte i32) (result i32)
 (i32.or (i32.eq (local.get $byte) (i32.const 95))
  (i32.or (i32.le_u (i32.sub (local.get $byte) (i32.const 48)) (i32.const 9))
   (i32.le_u (i32.sub (i32.or (local.get $byte) (i32.const 32)) (i32.const 97)) (i32.const 25)))))

;; Find the first line matching ^\w+/\w+ and return its longest prefix.
(func $word_slash_spans (param $subject i32) (result i32)
 (local $data i32) (local $size i32) (local $line i32) (local $at i32)
 (local $after_slash i32) (local $byte i32)
 (local.set $data (call $string_data (local.get $subject)))
 (local.set $size (i32.load offset=4 (local.get $subject)))
 (block $miss (loop $next_line
  (br_if $miss (i32.ge_u (local.get $at) (local.get $size)))
  (local.set $line (local.get $at))
  (block $skip
   (block $slash (loop $left
    (br_if $miss (i32.eq (local.get $at) (local.get $size)))
    (local.set $byte (i32.load8_u (i32.add (local.get $data) (local.get $at))))
    (br_if $slash (i32.eq (local.get $byte) (i32.const 47)))
    (br_if $skip (i32.eqz (call $binary_word (local.get $byte))))
    (local.set $at (i32.add (local.get $at) (i32.const 1)))
    (br $left)))
   (br_if $skip (i32.eq (local.get $line) (local.get $at)))
   (local.set $at (i32.add (local.get $at) (i32.const 1)))
   (local.set $after_slash (local.get $at))
   (block $end_word (loop $right
    (br_if $end_word (i32.eq (local.get $at) (local.get $size)))
    (br_if $end_word (i32.eqz (call $binary_word
     (i32.load8_u (i32.add (local.get $data) (local.get $at))))))
    (local.set $at (i32.add (local.get $at) (i32.const 1)))
    (br $right)))
   (if (i32.ne (local.get $at) (local.get $after_slash))
    (then (return (call $single_span (local.get $line) (local.get $at))))))
  (loop $rest
   (br_if $miss (i32.eq (local.get $at) (local.get $size)))
   (local.set $byte (i32.load8_u (i32.add (local.get $data) (local.get $at))))
   (local.set $at (i32.add (local.get $at) (i32.const 1)))
   (br_if $next_line (i32.eq (local.get $byte) (i32.const 10)))
   (br $rest))))
 (i32.const 0))

;; Ruby byte-mode whitespace consists of space and bytes 9 through 13.
(func $regexp_ascii_space (param $b i32) (result i32)
 (i32.or (i32.eq (local.get $b) (i32.const 32))
         (i32.le_u (i32.sub (local.get $b) (i32.const 9)) (i32.const 4))))

;; Match ^\s*LITERAL\s*$ on arbitrary bytes. Greedy whitespace may cross LF.
(func $line_literal_spans (param $subject i32) (param $literal i32) (result i32)
 (local $data i32) (local $size i32) (local $word i32) (local $width i32)
 (local $start i32) (local $at i32) (local $i i32) (local $byte i32) (local $last_lf i32)
 (local.set $data (call $string_data (local.get $subject)))
 (local.set $size (i32.load offset=4 (local.get $subject)))
 (local.set $word (call $string_data (local.get $literal)))
 (local.set $width (i32.load offset=4 (local.get $literal)))
 (block $miss (loop $line
  (local.set $start (local.get $at))
  (block $word_start (loop $leading
   (br_if $miss (i32.ge_u (local.get $at) (local.get $size)))
   (br_if $word_start (i32.eqz (call $regexp_ascii_space
      (i32.load8_u (i32.add (local.get $data) (local.get $at))))))
   (local.set $at (i32.add (local.get $at) (i32.const 1)))
   (br $leading)))
  (br_if $miss (i32.gt_u (local.get $width) (i32.sub (local.get $size) (local.get $at))))
  (block $skip
   (local.set $i (i32.const 0))
   (loop $compare
    (br_if $skip (i32.ne
      (i32.load8_u (i32.add (local.get $data) (i32.add (local.get $at) (local.get $i))))
      (i32.load8_u (i32.add (local.get $word) (local.get $i)))))
    (local.set $i (i32.add (local.get $i) (i32.const 1)))
    (br_if $compare (i32.lt_u (local.get $i) (local.get $width))))
   (local.set $at (i32.add (local.get $at) (local.get $width)))
   (local.set $last_lf (i32.const -1))
   (loop $trailing
    (if (i32.eq (local.get $at) (local.get $size))
      (then (return (call $single_span (local.get $start) (local.get $at)))))
    (local.set $byte (i32.load8_u (i32.add (local.get $data) (local.get $at))))
    (if (i32.eqz (call $regexp_ascii_space (local.get $byte))) (then
      (br_if $skip (i32.eq (local.get $last_lf) (i32.const -1)))
      (return (call $single_span (local.get $start) (local.get $last_lf)))))
    (if (i32.eq (local.get $byte) (i32.const 10)) (then (local.set $last_lf (local.get $at))))
    (local.set $at (i32.add (local.get $at) (i32.const 1)))
    (br $trailing)))
  (loop $rest
   (br_if $miss (i32.eq (local.get $at) (local.get $size)))
   (local.set $byte (i32.load8_u (i32.add (local.get $data) (local.get $at))))
   (local.set $at (i32.add (local.get $at) (i32.const 1)))
   (br_if $line (i32.eq (local.get $byte) (i32.const 10)))
   (br $rest))))
 (i32.const 0))
