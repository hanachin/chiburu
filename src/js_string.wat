;; JS owns immutable strings. Each Ruby object owns its mutable header.
;; The reserved prefix exceeds the 64 MiB address limit and cannot alias
;; an embedded body (negative prefix) or a frame-view offset. The low
;; bits cache the address of an immutable UTF-8 span, initially absent.
;; The default backing operand is a host ID. With request GC it is the
;; header offset itself. Both include the ASCII flag in bit 30.
;; Materializing bytes preserves the reference and the Ruby identity.
(func $js_id (param $s i32) (result i32)
 (if (i32.and (local.get $s)(i32.const 4))(then
  (if (i32.eq (i32.shr_u (i32.load (i32.sub (local.get $s)(i32.const 4)))(i32.const 30))(i32.const 1))(then
   (return
   ;; JS_OWNER
   )))))
 (i32.const 0))
;; Equality and concatenation can stay in Wasm when both byte spans
;; are available. Consult the host only for an unexpanded operand.
(func $js_only (param $s i32)(result i32)
 (if (result i32) (i32.and (local.get $s)(i32.const 4))
  (then (i32.eq (i32.load (i32.sub (local.get $s)(i32.const 4)))(i32.const 0x40000000)))
  (else (i32.const 0))))
;; When a byte span already exists, slicing it can reuse the same bytes.
;; A new JS substring would need another transfer on the next byte read.
(func $js_unexpanded_id (param $s i32)(result i32)
 (if (result i32) (call $js_only (local.get $s))
  (then
   ;; JS_OWNER
  )
  (else (i32.const 0))))
(func $js_new (param $n i32)(param $tag i32)(result i32)
 (local $p i32)
 (block $ready
  ;; JS_HEADER_SLOT
  (local.set $p (i32.add (call $alloc (i32.const 16))(i32.const 4))))
 (i32.store (i32.sub (local.get $p)(i32.const 4))(i32.const 0x40000000))
 (i32.store (local.get $p)(i32.or (local.get $tag)(i32.const 0x10000)))
 (i32.store offset=4 (local.get $p)(local.get $n))
 (local.get $p))
(func $js_copy (param $s i32)(param $tag i32)(result i32)
 (local $v i32)
 (local.set $v (call $js_header (call $js_id (local.get $s))(i32.load offset=4 (local.get $s))(local.get $tag)))
 (i32.store (i32.sub (local.get $v)(i32.const 4))(i32.load (i32.sub (local.get $s)(i32.const 4))))
 (local.get $v))
(func $string_data (param $s i32)(result i32)
 (local $p i32)(local $n i32)(local $prefix i32)
 (if (i32.and (local.get $s)(i32.const 4))(then
  (local.set $prefix (i32.sub (local.get $s)(i32.const 4)))
  (local.set $p (i32.xor (i32.load (local.get $prefix))(i32.const 0x40000000)))
  (if (i32.lt_u (local.get $p)(i32.const 0x40000000))(then
   (if (local.get $p)(then (return (local.get $p))))
   (local.set $n (i32.load offset=4 (local.get $s)))
   (local.set $p (call $alloc (local.get $n)))
   (call $js_write (call $js_id (local.get $s))(local.get $p)(local.get $n))
   (i32.store (local.get $prefix)(i32.or (local.get $p)(i32.const 0x40000000)))
   (return (local.get $p))))))
 (call $byte_string_data (local.get $s)))
(func $put_host_text (param $p i32)(param $s i32)(result i32)
 (local $id i32)
 (if (local.tee $id (call $js_id (local.get $s)))(then
  ;; JS_SEND
  ;; Reserve canonical width so size bounds and failure order remain unchanged.
  (return (i32.add (i32.add (local.get $p)(i32.const 4))(i32.load offset=4 (local.get $s))))))
 (call $put_string (local.get $p)(local.get $s)))
(func $js_operand (param $s i32)(result i32)
 ;; Test the backing span, since a new Ruby header can still borrow a
 ;; literal. Negative operands identify module bytes to the JS decoder.
 (local $ptr i32)
 (local.set $ptr (call $byte_string_data (local.get $s)))
 (select (i32.sub (i32.const 0)(local.get $ptr))(local.get $ptr)
   (i32.lt_u (local.get $ptr)
     ;; LITERAL_END
   )))
(func $js_join (param $a i32)(param $b i32)(result i32)
 (if (i32.eqz (i32.or (call $js_only (local.get $a))(call $js_only (local.get $b))))
  (then (return (i32.const 0))))
 (if (i32.or (i32.ne (i32.load16_u (local.get $a))(i32.const 3))
             (i32.ne (i32.load16_u (local.get $b))(i32.const 3)))(then (return (i32.const 0))))
 (call $js_join_utf8 (local.get $a)(local.get $b)))
