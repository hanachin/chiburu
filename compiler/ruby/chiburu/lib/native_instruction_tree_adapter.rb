# frozen_string_literal: true
require_relative 'module_ir'
require 'json'

module ChiburuPrototype
  module ModuleIR
    # Adapts already-typed flat instruction sequences to the folded recipe
    # writer's structural node schema. It never parses WAT or accepts strings
    # as instructions.
    module NativeInstructionTreeAdapter
      module_function

      # Fold only adjacent, self-contained stack expressions. This retains
      # opcode order while keeping native call operands visible to the existing
      # folded-call audit. Multi-value results and statements are barriers.
      def fold_sequence(nodes)
        output=[]
        nodes.each do |original|
          node=original.merge('bodies'=>original.fetch('bodies',[]).map { |body| fold_sequence(body) },
            'children'=>fold_sequence(original.fetch('children',[])))
          inputs,results=stack_shape(node)
          complete=inputs && node.fetch('children').length==inputs
          if inputs && node.fetch('children').empty? && inputs.positive?
            tail=output.last(inputs)
            if tail.length==inputs && tail.all? { |_,count| count==1 }
              output.pop(inputs)
              node=node.merge('children'=>tail.map(&:first))
              complete=true
            end
          end
          output << [node,complete ? results : nil]
        end
        output.map(&:first)
      end

      def stack_shape(node)
        op=node.fetch('op').to_sym
        if op==:call
          @native_signatures ||= ModuleIR.freeze_copy(JSON.parse(File.binread(File.expand_path('native_ir/native_function_signatures.json',__dir__))).fetch('functions'))
          signature=@native_signatures[node.fetch('arguments').first]
          return signature ? [signature.fetch('params').length,signature.fetch('results').length] : [nil,nil]
        end
        return [1,1] if Instruction::CONVERSIONS.key?(op)
        return [Instruction::MEMORY.fetch(op)[2]==:load ? 1 : 2,Instruction::MEMORY.fetch(op)[2]==:load ? 1 : 0] if Instruction::MEMORY.key?(op)
        return [0,1] if %i[local_get global_get memory_size f32_bits f64_bits].include?(op) || op.to_s.end_with?('_const')
        return [1,0] if %i[local_set global_set drop].include?(op)
        return [1,1] if %i[local_tee memory_grow].include?(op)
        return [3,0] if %i[memory_copy memory_fill].include?(op)
        return [3,1] if op==:select
        return [1,node.fetch('results',[]).length] if op==:if
        return [0,node.fetch('results',[]).length] if %i[block loop].include?(op)
        if Instruction::NUMERIC.include?(op)
          unary=%w[eqz clz ctz popcnt abs neg ceil floor trunc nearest sqrt].include?(op.to_s.split('_',2).last)
          return [unary ? 1 : 2,1]
        end
        [nil,nil]
      end

      def sequence(instructions, locals: {})
        raise Invalid, 'expected typed ModuleIR instruction sequence' unless instructions.is_a?(Array) && instructions.all? { |node| node.instance_of?(Instruction) }
        instructions.map do |node|
          args = case node.op
                 when :call, :global_get, :global_set
                   [node.arguments.fetch(0).id]
                 when *Instruction::MEMORY.keys
                   node.arguments.drop(1)
                 when :memory_copy, :memory_fill, :memory_size, :memory_grow
                   []
                 else
                   node.arguments.map { |argument| argument.is_a?(Ref) ? argument.id : argument }
                 end
          {
            'op' => node.op.to_s,
            'arguments' => args.map { |argument| %i[local_get local_set local_tee].include?(node.op) ? locals.fetch(argument, argument) : argument },
            'children' => [],
            'bodies' => node.bodies.map { |body| sequence(body, locals: locals) },
            'results' => node.results.map(&:to_s)
          }
        end
      end
    end
  end
end
