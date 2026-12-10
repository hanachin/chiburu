# frozen_string_literal: true
module ChiburuPrototype
  module ModuleIR
    # Stack/control validation uses only IR. Branch targets are label depths,
    # and unreachable code follows WebAssembly's polymorphic-stack rule.
    class TypeValidator
      def initialize(program, function)
        @program, @function = program, function
        @locals = function.params + function.locals
      end
      def validate!
        sequence(@function.body, @function.results, [@function.results])
        true
      end
      private
      class Stack
        attr_reader :values
        def initialize
          @values = []
          @unreachable = false
        end
        def pop(type = nil)
          if values.empty?
            raise Invalid, 'IR stack underflow' unless @unreachable
            return type
          end
          actual = values.pop
          raise Invalid, "IR type mismatch: #{actual} != #{type}" if type && actual && actual != type
          actual || type
        end
        def pop_types(types) = types.reverse_each { |type| pop(type) }
        def push_types(types) = values.concat(types)
        def unreachable!
          @values.clear
          @unreachable = true
        end
        def finish!(results)
          pop_types(results)
          raise Invalid, 'IR stack has surplus values' unless values.empty?
        end
      end
      def sequence(body, results, labels)
        stack = Stack.new
        body.each do |instruction|
          op, arguments = instruction.op, instruction.arguments
          if Instruction::CONTROL.include?(op)
            stack.pop(:i32) if op == :if
            if op == :if && instruction.bodies.size == 1 && !instruction.results.empty?
              raise Invalid, 'value-producing if needs else'
            end
            label = op == :loop ? [] : instruction.results
            instruction.bodies.each { |child| sequence(child, instruction.results, labels + [label]) }
            stack.push_types(instruction.results)
          elsif Instruction::FLOAT_BITS.include?(op)
            stack.push_types([op == :f32_bits ? :f32 : :f64])
          elsif Instruction::MEMORY.key?(op)
            type, _width, mode = Instruction::MEMORY.fetch(op)
            stack.pop(type) if mode == :store
            stack.pop(:i32)
            stack.push_types([type]) if mode == :load
          elsif Instruction::BULK_MEMORY.include?(op)
            stack.pop_types([:i32, :i32, :i32])
          elsif Instruction::CONVERSIONS.key?(op)
            from, to = Instruction::CONVERSIONS.fetch(op)
            stack.pop(from); stack.push_types([to])
          elsif Instruction::NUMERIC.include?(op)
            type, operation = op.to_s.split('_', 2)
            type = type.to_sym
            if operation == 'const'
              stack.push_types([type])
            elsif operation == 'eqz'
              stack.pop(type); stack.push_types([:i32])
            elsif %w[clz ctz popcnt abs neg ceil floor trunc nearest sqrt].include?(operation)
              stack.pop(type); stack.push_types([type])
            else
              stack.pop(type); stack.pop(type)
              comparison = /\A(eq|ne|lt|gt|le|ge)(_|\z)/.match?(operation)
              stack.push_types([comparison ? :i32 : type])
            end
          else
            case op
            when :call_indirect
              target = @program.fetch(arguments.fetch(0))
              stack.pop(:i32); stack.pop_types(target.params); stack.push_types(target.results)
            when :call
              target = @program.fetch(arguments.fetch(0))
              stack.pop_types(target.params); stack.push_types(target.results)
            when :local_get then stack.push_types([@locals.fetch(arguments[0])])
            when :local_set then stack.pop(@locals.fetch(arguments[0]))
            when :local_tee
              type = @locals.fetch(arguments[0]); stack.pop(type); stack.push_types([type])
            when :global_get then stack.push_types([@program.fetch(arguments[0]).type])
            when :global_set then stack.pop(@program.fetch(arguments[0]).type)
            when :memory_size, :data_address then stack.push_types([:i32])
            when :memory_grow then stack.pop(:i32); stack.push_types([:i32])
            when :drop then stack.pop
            when :select
              stack.pop(:i32)
              right = stack.pop; left = stack.pop(right)
              stack.push_types([left || right])
            when :return
              stack.pop_types(@function.results); stack.unreachable!
            when :br_table
              stack.pop(:i32)
              targets = arguments.map { |depth| labels.fetch(-1 - depth) }
              raise Invalid, 'branch table label types differ' unless targets.uniq.size == 1
              stack.pop_types(targets.first)
              stack.unreachable!
            when :br, :br_if
              stack.pop(:i32) if op == :br_if
              target = labels.fetch(-1 - arguments[0])
              stack.pop_types(target)
              op == :br ? stack.unreachable! : stack.push_types(target)
            when :unreachable then stack.unreachable!
            when :nop
            else raise Invalid, "unvalidated opcode #{op}"
            end
          end
        end
        stack.finish!(results)
      end
    end
  end
end
