# frozen_string_literal: true
require_relative 'irep_body_ir'
require_relative 'irep_operand_ir'
module ChiburuPrototype
  module ModuleIR
    # Dynamic bytecode operands and opcode dispatch share the AOT semantics.
    # Runtime sites have a separate boundary; they cannot enter this IR as text.
    class VMDispatch < IREPFlow
      attr_reader :operations, :early_dispatch
      def initialize(opcodes:,required:nil,continuation:,send_bindings:,runtime_bindings:,targets:{},method_aot:false)
        raise Invalid,'boolean method_aot required' unless [true,false].include?(method_aot)
        raise Invalid,'duplicate opcode' unless opcodes.uniq==opcodes
        raise Invalid,'unknown required opcode' unless required.nil? || (required-opcodes).empty?
        @origin=ModuleIR.freeze_copy({'stage'=>'vm_dispatch'})
        @operations={}
        @nodes=opcodes.each_with_index.filter_map do |op,index|
          next if required && !required.include?(op)
          args=IREPOperand::RUNTIME
          operation=if IREPRuntime.supported?(op)
            IREPRuntime.new(op,args,bindings:runtime_bindings,continuation:continuation)
          elsif IREPSend.supported?(op)
            IREPSend.new(op,args,**send_bindings.merge(continuation:continuation))
          elsif IREPStorage.supported?(op)
            IREPStorage.new(op,args,continuation:continuation)
          elsif IREPEnter.supported?(op)
            IREPEnter.new(op,args,argument_error_class:send_bindings.fetch(:argument_error_class))
          elsif IREPFlow.supported?(op)
            IREPFlow.new(op,args)
          else
            IREPValue.new(op,args)
          end
          @operations[op.dup.freeze]=operation
          body=operation.is_a?(IREPFlow) ? operation.nodes : operation.expression ? [value_node(operation.expression)] : []
          node(:if,node(:i32_eq,get(:op),i32(index)),bodies:[body+[node(:br,arguments:[:run])]])
        end.freeze
        @operations.freeze
        @early_dispatch=targets.map do |id,target|
          raise Invalid,'invalid AOT target' unless [id,target].all? { |n| n.is_a?(Integer) && (0...2**32).cover?(n) }
          args=method_aot ? %i[id self argv argc block lexical strict] : %i[self argc]
          node(:if,node(:i32_eq,get(:id),i32(id)),bodies:[[node(:return,call("vm_aot_#{target}",*args.map { |n| get(n) }))]])
        end.freeze
        freeze
      end
      private
      def value_node(expression)
        instruction=expression.operation;args=instruction.arguments
        args=[%i[regs self desc a b c].fetch(args.first)] if instruction.op==:local_get
        args=args.drop(1) if Instruction::MEMORY.key?(instruction.op)
        node(instruction.op,*expression.children.map { |c| value_node(c) },arguments:args)
      end
    end
    class VMDispatchWatWriter < IREPFlowWatWriter
      def write(dispatch)
        raise Invalid,'VM dispatch IR required' unless dispatch.instance_of?(VMDispatch)
        write_sequence(dispatch.nodes)
      end
      def early(dispatch)
        raise Invalid,'VM dispatch IR required' unless dispatch.instance_of?(VMDispatch)
        write_sequence(dispatch.early_dispatch)
      end
    end
  end
end
