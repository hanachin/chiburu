# frozen_string_literal: true
require_relative 'native_continuation_ir'; require_relative 'native_callback_continuation_builtins_ir'; module ChiburuPrototype
  # Native callers have their own pending work after a Ruby callback returns.
  module NativeCallbackContinuation
    def callback_suspend(result, context, mode, kind='(i32.const 0)')
      " (if (i32.eq (local.get $s) (i32.const 7)) (then (return (call $vm_native_post (local.get $s) (local.get $#{result}) (local.get $t) #{context} (i32.const #{mode}) #{kind}))))"
    end
    def builtins
      wat=super
      return wat unless @enum_continuation
      # Keep all normal paths identical; only suspension has extra work.
      {
        "(call $vm_exec (local.get $id) (local.get $v) (local.get $argv) (local.get $argc) (local.get $block) (i32.const 0) (i32.const 1)) (local.set $t) (local.set $init_value) (local.set $s)"=>['init_value','(local.get $v)',0],
        "(call $vm_send (local.get $v) #{sid('initialize')} (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)) (local.set $t) (local.set $init_value) (local.set $s)"=>['init_value','(local.get $v)',0],
        "(call $vm_send (local.get $self) #{sid('to_int')} (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s)"=>['v','(i64.const 0)',3],
        "(call $vm_send (local.get $self) #{sid('to_str')} (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s)"=>['v','(i64.const 0)',3,'(i32.const 1)'],
        "(call $vm_send (i64.load (local.get $argv)) #{sid('__to_str')} (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $init_value) (local.set $s)"=>['init_value','(local.get $v)',4]
      }.each do |marker,args|
        next unless wat.include?(marker) # The native method arm may have been pruned.
        wat=wat.sub(marker,marker+callback_suspend(*args))
      end
      wat
    end
    def generic_value_runtime_wat
      wat=super
      return wat unless @enum_continuation
      # FrameTransfer binds the native resume dispatch before WAT emission.
      @manifest['native_callback_continuation']={'enabled'=>true,'families'=>%w[array-construction object-initialization typed-conversion string-construction]}
      @manifest['native_callback_continuation']['families'] << 'collection-hash-loop'
      wat+ModuleIR::AssemblyCatalog.join_sections(native_continuation_irs.values.map { |ir| ModuleIR::SharedFrameWatWriter.new.write(ir) })+"\n"
    end
    def native_continuation_irs
      return {}.freeze unless @enum_continuation
      bindings={'call'=>@symbol_ids.fetch('call'),'hash'=>@symbol_ids.fetch('hash'),'__to_int'=>@symbol_ids.fetch('__to_int'),
        'frozen_error_class'=>frozen_error_class,'type_error_class'=>type_error_class}
      ModuleIR::NativeContinuation::SIGNATURES.keys.to_h { |id| [id,ModuleIR::NativeContinuation.new(id,bindings:bindings)] }.freeze
    end
  end
  GenericGenerator.prepend(NativeCallbackContinuation)
  NativeCallbackContinuation.prepend(NativeCallbackContinuationBuiltinsIR) unless NativeCallbackContinuation.ancestors.include?(NativeCallbackContinuationBuiltinsIR)
end
