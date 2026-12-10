# frozen_string_literal: true
require_relative 'native_static_runtime_ir'; module ChiburuPrototype
  require_relative 'vm_collection_parity_ir'
  # RITE destructuring is an opcode operation: it does not call Array#[] and
  # treats a non-array value as a one-element sequence.
  module VMCollectionParity
    def enum_support?
      return true if @snapshot['classes'].key?('Enumerator::Generator')
      return true if @snapshot['objects'].any?{|object|object['kind']=='Enumerator'}
      @snapshot['ireps'].any?{|record|(record['symbols'] & %w[to_enum enum_for next_values peek_values]).any?}
    end

    def initialize(snapshot, **options)
      super
      @collection_enum_support=enum_support?
      if @collection_enum_support
        @enum_custom_descriptors=true
        @enum_continuation=true
      end
    end

    def builtins
      plus="(if (i32.and (i32.eq (local.get $kind) (i32.const 2)) (i32.eq (local.get $name) #{sid('+')})) (then (if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_collection_array_plus (local.get $self) (i64.load (local.get $argv)) (local.get $parent)))))"
      extra=''
      if enum_support?
        arms={
          '__enum_target'=>'(return (i32.const 0) (i64.load offset=32 (local.get $p)) (i64.const 0))',
          '__enum_method'=>"(return (i32.const 0) (i64.or (i64.shl (i64.extend_i32_u (call $vm_native_enum_name (i32.load offset=40 (local.get $p)))) (i64.const 3)) (i64.const 3)) (i64.const 0))",
          '__enum_arguments'=>"(return (i32.const 0) (if (result i64) (i32.eqz (i32.load offset=68 (local.get $p))) (then (call $new_array (i32.const 0))) (else (i64.extend_i32_u (i32.load offset=68 (local.get $p))))) (i64.const 0))",
          '__enum_each'=>'(return (call $vm_collection_enum_each (local.get $self) (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)))',
          '__enum_feed'=>"(if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_collection_enum_feed (local.get $p) (i64.load (local.get $argv))))",
          '__enum_rewind'=>"(call $vm_collection_enum_reset (local.get $p)) (return (i32.const 0) (local.get $self) (i64.const 0))"
        }
        arms.each{|name,body|extra+="(if (i32.and (i32.eq (local.get $kind) (i32.const 15)) (i32.eq (local.get $name) #{sid(name)})) (then #{body}))"}
        extra+="(if (i32.eq (local.get $name) #{sid('__enum_stop_result')}) (then (return (i32.const 0) (call $vm_collection_enum_result (local.get $self)) (i64.const 0))))"
      end
      extra+plus+super
    end

    def generic_value_runtime_wat
      wat=super
      return wat unless enum_support?
      wat+NativeStaticRuntimeIR.write('vm_enumerator_parity',constants:{type_error_class:type_error_class})
    end

    def handler(op)
      case op
      when 'AREF'
        put(a, "(call $vm_assignment_ref #{reg(b)} #{c})")
      when 'ASET'
        "(if (i32.ne (call $vm_kind #{reg(b)}) (i32.const 2)) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{type_error_class}))) (br $event))) " \
          "(if (i32.and (i32.load offset=4 (i32.wrap_i64 #{reg(b)})) (i32.const 1)) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{frozen_error_class}))) (br $event))) " \
          "(call $app_array_set #{reg(b)} (i64.or (i64.shl (i64.extend_i32_u #{c}) (i64.const 3)) (i64.const 1)) #{reg(a)}) drop"
      when 'APOST'
        "(call $vm_assignment_post (local.get $regs) #{a} #{b} #{c})"
      else
        super
      end
    end

    def runtime_template
      wat=ModuleIR::AssemblyCatalog.capture_section { NativeStaticRuntimeIR.write('vm_collection_parity',constants:{to_ary:@symbol_ids.fetch('to_ary'),type_error_class:type_error_class}) }
      text=super
      @runtime_main_plan.append_section(wat)
      return '' if @runtime_plan_only
      text + "\n" + wat
    end
  end
  opcodes = GenericGenerator::OPCODES | %w[AREF ASET APOST]
  GenericGenerator.send(:remove_const, :OPCODES)
  GenericGenerator.const_set(:OPCODES, opcodes.freeze)
  GenericGenerator.prepend(VMCollectionParity)
  VMCollectionParity.prepend(ModuleIR::VMCollectionParityTypedBuiltins) unless VMCollectionParity.ancestors.include?(ModuleIR::VMCollectionParityTypedBuiltins)
end
