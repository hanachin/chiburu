# frozen_string_literal: true
require_relative 'direct_dispatch_ir'
module ChiburuPrototype
  module ModuleIR
    # Transitional writer for the existing module assembler. It consumes the
    # semantic dispatch node, preserving the reviewed folded-WAT presentation.
    # New module assembly can instead use DirectDispatch#function/table_definitions.
    class DirectDispatchWatWriter
      PARAMETERS = '(param $id i32) (param $self i64) (param $argv i32) (param $argc i32) (param $block i64) (param $lexical i32) (param $strict i32) (result i32 i64 i64)'.freeze
      ARGUMENTS = '(local.get $id) (local.get $self) (local.get $argv) (local.get $argc) (local.get $block) (local.get $lexical) (local.get $strict)'.freeze
      def initialize(plan)
        raise Invalid, 'structured dispatch required' unless plan.instance_of?(DirectDispatch)
        @plan = plan
      end
      def function(id: 'vm_exec')
        raise Invalid, 'invalid dispatch function ID' unless /\A[A-Za-z_][A-Za-z0-9_]*\z/.match?(id)
        body = if @plan.table
          table_site
        else
          branches = @plan.targets.map do |logical, target|
            "(if (i32.eq (local.get $id) (i32.const #{logical})) (then (return (call $#{target.id} #{ARGUMENTS}))))"
          end.join("\n")
          "#{branches} (return #{unknown_result})"
        end
        "(func $#{id} #{PARAMETERS} #{body})"
      end
      def unknown_result
        "(i32.const 1) (call $vm_exception_new (i32.const #{@plan.exception_class}) (call $string_copy (i32.const #{@plan.message_address}) (i32.const #{DirectDispatch::MESSAGE.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0)"
      end
      def table_site
        "(if (i32.ge_u (i32.sub (local.get $id) (i32.const #{@plan.minimum})) (i32.const #{@plan.span})) (then (return #{unknown_result}))) (return (call_indirect (type $vm_aot_type) #{ARGUMENTS} (i32.sub (local.get $id) (i32.const #{@plan.minimum}))))"
      end
      def table
        return '' unless @plan.table
        slots = @plan.slots.map { |ref| "$#{ref.id}" }
        unknown = @plan.holes.positive? ? "(func $vm_aot_unknown (type $vm_aot_type) #{PARAMETERS} (return #{unknown_result}))" : ''
        "(type $vm_aot_type (func (param i32 i64 i32 i32 i64 i32 i32) (result i32 i64 i64))) (table $vm_aot_table #{@plan.span} funcref) (elem (i32.const 0) #{slots.join(' ')}) #{unknown}"
      end
    end
  end
end
