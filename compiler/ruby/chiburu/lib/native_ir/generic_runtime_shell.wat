;; Packed RITE counts use the low nibble. Expanded positional arrays use bit31
;; and retain the full count in the remaining bits; keyword packs stay separate.
{{native_generic_vm_positional_count}}
(global $vm_steps (export "_vm_steps") (mut i64) (i64.const 0))
(global $vm_aot_calls (export "_vm_aot_calls") (mut i64) (i64.const 0))
(global $vm_fallback_steps (export "_vm_fallback_steps") (mut i64) (i64.const 0))
(global $vm_depth (export "_vm_depth") (mut i32) (i32.const 0))
{{native_execution_vm_error}}
{{native_generic_vm_string}}
{{native_generic_vm_add}}
{{native_generic_vm_array_add}}
{{native_generic_vm_numeric_value}}
{{native_generic_vm_compare}}
{{native_object_shell_class}}
{{native_object_shell_parent}}
{{native_object_shell_lookup}}
{{native_object_shell_constant}}
{{native_object_shell_is_a}}
{{native_object_shell_closure}}
{{native_generic_vm_lexical}}
{{native_generic_vm_lexical_block_given}}
{{native_generic_vm_lexical_root}}
{{native_generic_vm_cell}}
{{native_generic_vm_upvar}}
{{native_generic_vm_set_upvar}}
{{native_execution_vm_enter}}
{{native_execution_vm_keyword}}
{{native_execution_vm_keywords_left}}
{{frame_transfer_unwind}}
{{native_generic_vm_name}}
{{native_generic_vm_define_ivar}}
{{native_generic_vm_instance}}






{{native_generic_vm_send}}
{{vm_interpreter}}

































{{native_generic_app_call}}

{{native_execution_vm_optional_count}}
{{native_object_shell_class_value}}
{{native_generic_vm_array_fill_store}}
{{native_generic_vm_array_new}}
{{native_generic_vm_array_initialize}}
{{native_generic_vm_array_builtin}}
{{native_generic_vm_class_eq}}
{{native_generic_vm_class_descendant}}
{{native_generic_vm_array_change}}
{{native_generic_vm_int_multiply}}
{{native_generic_vm_scalar_compare}}
{{native_generic_vm_enclosing_block}}
{{native_generic_vm_string_compare}}
