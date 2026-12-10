# frozen_string_literal: true
require_relative '../chiburu/lib/irep_body_ir'

module ChiburuPrototype
  # Keep the pinned lowering recipes as the reference implementation. The
  # owned emitter shares immutable instructions whose operands already match
  # and flattens expression trees into one output array.
  module IREPLoweringIR
    def self.append_expression(tree,output)
      tree.children.each do |child|
        if child.instance_of?(ModuleIR::IREPValue::Expression)
          append_expression(child,output)
        else
          output.concat([child].flat_map(&:lower))
        end
      end
      output << tree.operation
    end

    module Expression
      def lower
        IREPLoweringIR.append_expression(self,[])
      end
    end

    module Body
      def lower(locals:,event_depth:,run_depth:,memory:ModuleIR::Ref.new(:memory,'linear_memory'))
        [event_depth,run_depth].each{|depth|raise ModuleIR::Invalid,'invalid enclosing label depth' unless depth.is_a?(Integer) && depth>=0}
        cases=control.blocks.each_with_index.to_h do |block,index|
          nesting=control.starts.size-index
          body=[]
          (block[:first]...block[:finish]).each do |n|
            operation=operations.fetch(n);origin=operation.origin
            body << ModuleIR::Instruction.new(:call,arguments:[ModuleIR::Ref.new(:function,'vm_step')],origin:origin) unless n==block[:first]
            body.concat(position(n,locals,origin)) unless elided_pc_updates.include?(n)
            lowered=if operation.is_a?(ModuleIR::IREPFlow)
              operation.lower(locals:locals,event_depth:event_depth+nesting,memory:memory)
            else
              operation.lower.map{|instruction|rebind_value_instruction(instruction,locals,memory)}
            end
            site=sites[n]
            body.concat(site.lower_in_body(locals:locals,event_depth:event_depth+nesting,run_depth:run_depth+nesting,memory:memory)) if site
            body.concat(lowered)
          end
          tail=block[:finish]-1
          body.concat(position(tail,locals,operations.fetch(tail).origin)) if elided_pc_updates.include?(tail)
          body << ModuleIR::Instruction.new(:br,arguments:[run_depth+nesting])
          [block[:first],body]
        end
        control.lower_dispatch(pc_local:locals.fetch(:pc),case_bodies:cases)
      end

      private

      def rebind_value_instruction(instruction,locals,memory)
        arguments=instruction.arguments
        if instruction.op==:local_get
          index=locals.fetch(%i[regs self desc].fetch(arguments.first))
          arguments=[index] unless index.is_a?(Integer) && index==arguments.first
        elsif ModuleIR::Instruction::MEMORY.key?(instruction.op)
          ref=arguments.first
          unless memory.instance_of?(ModuleIR::Ref) && memory.kind==:memory && ref.id==memory.id
            arguments=[memory,*arguments.drop(1)]
          end
        end
        if arguments.equal?(instruction.arguments) && instruction.instance_of?(ModuleIR::Instruction) && instruction.frozen? && instruction.bodies.empty? && instruction.results.empty?
          instruction
        else
          ModuleIR::Instruction.new(instruction.op,arguments:arguments,origin:instruction.origin)
        end
      end
    end
  end
  ModuleIR::IREPValue::Expression.prepend(IREPLoweringIR::Expression)
  ModuleIR::IREPBody.prepend(IREPLoweringIR::Body)
end
