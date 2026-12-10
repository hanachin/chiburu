# frozen_string_literal: true
require_relative 'irep_flow_ir'
module ChiburuPrototype
  module ModuleIR
    class IREPEnter < IREPFlow
      SUPPORTED = ['ENTER'].freeze
      def self.supported?(op) = SUPPORTED.include?(op)
      def initialize(opcode, operands, argument_error_class:, origin: {})
        raise Invalid, 'invalid ArgumentError class ID' unless argument_error_class.is_a?(Integer) && (0...2**32).cover?(argument_error_class)
        @argument_error_class = argument_error_class
        super(opcode,operands,origin:origin)
      end
      private
      def build
        failure=node(:i32_ne,call('vm_enter',get(:desc),get(:regs),get(:argv),get(:argc),get(:strict),
          node(:i64_load,get(:frame),arguments:[24,8])),i32(0))
        check=node(:if,failure,bodies:[[set(:status,i32(1)),set(:value,call('vm_error',i32(@argument_error_class))),node(:br,arguments:[:event])]])
        advance=set(:pc,node(:i32_add,get(:pc),call('vm_optional_count',get(:desc),get(:argc))))
        spec=i32(operands.first)
        slot=node(:i32_add,call('vm_keyword_slot',spec),node(:i32_ne,node(:i32_and,spec,i32(126)),i32(0)))
        address=node(:i32_add,get(:regs),node(:i32_mul,slot,i32(8)))
        block=node(:if,node(:i32_and,spec,i32(1)),bodies:[[node(:i64_store,address,get(:block),arguments:[0,8])]])
        [check,advance,block]
      end
    end
  end
end
