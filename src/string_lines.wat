;; A literal separator in the input encoding begins and ends on character
;; boundaries. Keep the separator unless chomp was requested. A final
;; unterminated line is never chomped and a final separator adds no field.
(func $string_lines (param $source i32)(param $separator i32)(param $chomp i32)(result i32)
 (local $base i32)(local $end i32)(local $start i32)(local $at i32)
 (local $sep i32)(local $width i32)(local $first i32)(local $newline i32)
 (local $next i32)(local $cut i32)(local $run i32)(local $previous i32)(local $cr i32)
 (local $out i32)(local $capacity i32)(local $more i32)(local $count i32)
 (local.set $base (call $string_data (local.get $source)))
 (local.set $end (i32.add (local.get $base)(i32.load offset=4 (local.get $source))))
 (local.set $start (local.get $base))
 (local.set $width (i32.load offset=4 (local.get $separator)))
 (local.set $first (i32.const 10))
 (if (local.get $width)(then
  (local.set $sep (call $string_data (local.get $separator)))
  (local.set $first (i32.load8_u (local.get $sep)))))
 (local.set $newline (i32.and (i32.eq (local.get $width)(i32.const 1))
                              (i32.eq (local.get $first)(i32.const 10))))
 (local.set $capacity (i32.const 8))
 (local.set $out (call $array_new (local.get $capacity)))
 (block $done (loop $line
  (br_if $done (i32.ge_u (local.get $start)(local.get $end)))
  (local.set $at (local.get $start))
  (local.set $next (local.get $end))
  (local.set $cut (local.get $end))
  (local.set $run (i32.const 0))
  (block $found (loop $search
   (local.set $at (call $find_either_byte (local.get $at)(local.get $end)
                                          (local.get $first)(local.get $first)))
   (br_if $found (i32.eq (local.get $at)(local.get $end)))
   (if (i32.eqz (local.get $width))(then
    ;; Paragraphs end with two newlines. Consume any further blank
    ;; lines without including them in either adjacent paragraph.
    (local.set $previous (local.get $at))
    (if (i32.gt_u (local.get $previous)(local.get $start))(then
     (if (i32.eq (i32.load8_u (i32.sub (local.get $previous)(i32.const 1)))(i32.const 13))
      (then (local.set $previous (i32.sub (local.get $previous)(i32.const 1)))))))
    (if (i32.ne (local.get $previous)(local.get $next))(then
     (br_if $found (i32.ge_u (local.get $run)(i32.const 2)))
     (local.set $run (i32.const 0))))
    (if (i32.eqz (local.get $run))(then
     ;; CRuby scans pairs starting at a CR in paragraph mode. Of a
     ;; contiguous run of CR bytes, only an odd last one joins the LF.
     (local.set $cr (local.get $previous))
     (block $prefix (loop $carriages
      (br_if $prefix (i32.eq (local.get $cr)(local.get $start)))
      (br_if $prefix (i32.ne (i32.load8_u (i32.sub (local.get $cr)(i32.const 1)))(i32.const 13)))
      (local.set $cr (i32.sub (local.get $cr)(i32.const 1)))
      (br $carriages)))
     (local.set $cut (i32.sub (local.get $at)
       (i32.and (i32.sub (local.get $at)(local.get $cr))(i32.const 1))))))
    (local.set $run (i32.add (local.get $run)(i32.const 1)))
    (local.set $at (i32.add (local.get $at)(i32.const 1)))
    (local.set $next (local.get $at))
    (if (i32.and (i32.eq (local.get $run)(i32.const 2))(i32.eqz (local.get $chomp)))
     (then (local.set $cut (local.get $at))))
    (br $search)))
   (br_if $found (i32.gt_u (local.get $width)(i32.sub (local.get $end)(local.get $at))))
   (if (i32.gt_u (local.get $width)(i32.const 1))(then
    (if (i32.eqz (call $equal_bytes (local.get $at)(local.get $sep)(local.get $width)))(then
     (local.set $at (i32.add (local.get $at)(i32.const 1)))
     (br $search)))))
   (local.set $next (i32.add (local.get $at)(local.get $width)))
   (local.set $cut (select (local.get $at)(local.get $next)(local.get $chomp)))
   (if (i32.and (local.get $newline)(i32.gt_u (local.get $cut)(local.get $start)))(then
    (if (i32.eq (i32.load8_u (i32.sub (local.get $cut)(i32.const 1)))(i32.const 13))
     (then (local.set $cut (i32.sub (local.get $cut)(i32.const 1)))))))
   (br $found)))
  (if (i32.and (i32.eqz (local.get $width))(i32.lt_u (local.get $run)(i32.const 2)))(then
   (local.set $next (local.get $end))
   (local.set $cut (local.get $end))))
  (if (i32.eq (local.get $count)(local.get $capacity))(then
   (local.set $capacity (i32.shl (local.get $capacity)(i32.const 1)))
   (local.set $more (call $array_new (local.get $capacity)))
   (memory.copy (i32.add (local.get $more)(i32.const 8))(i32.add (local.get $out)(i32.const 8))
                (i32.shl (local.get $count)(i32.const 2)))
   (local.set $out (local.get $more))))
  (call $array_put (local.get $out)(local.get $count)
   (call $substring (local.get $source)(i32.sub (local.get $start)(local.get $base))
                    (i32.sub (local.get $cut)(local.get $start))))
  (local.set $count (i32.add (local.get $count)(i32.const 1)))
  (local.set $start (local.get $next))
  (br $line)))
 (i32.store offset=4 (local.get $out)(local.get $count))
 (local.get $out))
