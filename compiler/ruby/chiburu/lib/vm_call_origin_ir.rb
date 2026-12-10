# frozen_string_literal: true
require_relative 'irep_send_ir'
require_relative 'irep_operand_ir'
module ChiburuPrototype
  module ModuleIR
    # Source call style is explicit metadata, independent of the bytecode
    # selector. Missing bare identifiers use NameError on both VM and AOT.
    class VMCallOrigin < IREPFlow
      attr_reader :sites
      def initialize(sites:,send_bindings:)
        @origin=ModuleIR.freeze_copy({'stage'=>'vm_call_origin'})
        @sites=ModuleIR.freeze_copy(sites)
        positions=[]
        @nodes=@sites.map do |site|
          id,at,opcode=site.values_at(:irep,:at,:opcode)
          raise Invalid,'invalid call-origin location' unless [id,at].all? { |n| n.is_a?(Integer) && n>=0 }
          raise Invalid,'duplicate call-origin location' if positions.include?([id,at])
          positions<<[id,at]
          send_ir=IREPSend.new(opcode,IREPOperand::RUNTIME,**send_bindings,call_kind: :vcall)
          condition=node(:i32_and,node(:i32_eq,get(:id),i32(id)),node(:i32_eq,get(:at),i32(at)))
          node(:if,condition,bodies:[send_ir.nodes+[node(:br,arguments:[:run])]])
        end.freeze
        freeze
      end
    end
  end
end
