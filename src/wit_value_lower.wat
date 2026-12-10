;; Track the encoding of non-ASCII content only. -1 means no content has
;; selected a mode yet and -2 means two non-ASCII encodings conflict.
(func $wit_output_mode (param $mode i32) (param $value i32) (result i32)
 (local $tag i32)
 (local.set $tag (i32.load8_u offset=1 (local.get $value)))
 (if (i32.eq (local.get $tag)(local.get $mode))(then (return (local.get $mode))))
 (if (call $ascii (local.get $value))(then (return (local.get $mode))))
 (select (local.get $tag)(i32.const -2)(i32.eq (local.get $mode)(i32.const -1))))
