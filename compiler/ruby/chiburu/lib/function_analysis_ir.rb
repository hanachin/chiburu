# frozen_string_literal: true
require_relative 'module_ir'

module ChiburuPrototype
  module ModuleIR
    # Exact typed instruction equality. Only the definition name and origin
    # metadata are omitted; constants, references and ordering are preserved.
    module FunctionSemantics
      module_function
      def key(function)
        raise Invalid, 'implemented function required' unless function.instance_of?(Function) && !function.import
        JSON.generate([function.params,function.results,function.locals,function.body.map { |instruction| instruction_key(instruction) }],max_nesting:false)
      end
      def instruction_key(instruction)
        [instruction.op,instruction.arguments.map { |arg| arg.is_a?(Ref) ? [arg.kind,arg.id] : arg },
          instruction.results,instruction.bodies.map { |body| body.map { |child| instruction_key(child) } }]
      end
    end

    module FunctionCalls
      module_function
      def counts(functions,target:)
        counts=Hash.new(0)
        functions.each do |function|
          raise Invalid, 'function collection required' unless function.instance_of?(Function)
          function.each_instruction do |instruction|
            next unless %i[call return_call].include?(instruction.op)
            ref=instruction.arguments.first
            counts[function.id]+=1 if ref.instance_of?(Ref) && ref.kind==:function && ref.id==target
          end
        end
        counts.sort.to_h.freeze
      end
    end
  end
end
