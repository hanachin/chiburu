(func $unicode_case_mode_@MODE@ (param $s i32) (result i32)
 ;; The reserved region starts zeroed. An initialized table has at least one row.
 (block $ready
  (br_if $ready (i32.load (i32.const @TABLE@)))
  (br_if $ready (i32.eqz (i32.load offset=4 (local.get $s))))
  (memory.init $unicode_case_data_@MODE@ (i32.const @TABLE@) (i32.const 0) (i32.const @BYTES@)))
 (call $unicode_case (local.get $s) (i32.const @TABLE@)))
