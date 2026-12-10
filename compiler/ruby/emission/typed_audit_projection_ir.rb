# frozen_string_literal: true
module ChiburuPrototype
  # A finite i32 projection of the existing stack-to-expression reader. It
  # recognizes exactly its const/select/if vocabulary. Unknowns are read by
  # the original full expression reader on demand, never treated as finite.
  module TypedAuditProjectionIR
    # Count structural ordinals and calls first. Value propagation is a
    # separate demand: unused parameter witnesses create no value graph.
    class Census
      attr_reader :ordinal, :calls
      def initialize(function, ordinal:, effect:)
        @ordinal = ordinal + function.params.length + function.locals.length + (function.results.empty? ? 0 : 1)
        @calls = []
        frame = ->(body) { {body:body, pc:0, depth:0, pending:nil} }
        frames = [frame.call(function.body)]
        until frames.empty?
          current = frames.last
          if (pending = current[:pending])
            instruction, outputs = pending[:instruction], pending[:outputs]
            if pending[:next] < instruction.bodies.length
              branch = instruction.bodies[pending[:next]]
              pending[:next] += 1
              frames << frame.call(branch)
              next
            end
            current[:pending] = nil
          elsif current[:pc] == current[:body].length
            frames.pop
            @ordinal += 1 if !frames.empty? && frames.last[:pending][:instruction].op == :if
            next
          else
            instruction = current[:body][current[:pc]]
            current[:pc] += 1
            inputs, outputs = effect.call(instruction, function)
            missing = inputs - current[:depth]
            @ordinal += missing if missing > 0
            current[:depth] = [current[:depth] - inputs, 0].max
            if ModuleIR::Instruction::CONTROL.include?(instruction.op)
              current[:pending] = {instruction:instruction, outputs:outputs, next:0}
              next
            end
          end
          @ordinal += 1
          @calls << [instruction, @ordinal] if instruction.op == :call || instruction.op == :call_indirect
          current[:depth] += outputs
          current[:depth] = 0 if %i[return br br_table unreachable].include?(instruction.op)
        end
        @ordinal += 1
      end
    end
    class Engine
      attr_reader :ordinal, :calls, :arguments
      def initialize(function, ordinal:, effect:)
        @ordinal = ordinal + function.params.length + function.locals.length + (function.results.empty? ? 0 : 1)
        @effect, @function = effect, function
        @calls, @arguments = [], {}
        scan(function.body)
        @ordinal += 1 # function root
      end

      private
      def union(left, right)
        return nil if left.nil? || right.nil?
        return left if left == right
        (Array(left) | Array(right)).sort.freeze
      end
      def scan(body)
        frame = ->(items) { {body:items, pc:0, stack:[], pending:nil} }
        frames = [frame.call(body)]
        until frames.empty?
          current = frames.last
          if (pending = current[:pending])
            instruction = pending[:instruction]
            if pending[:next] < instruction.bodies.length
              branch = instruction.bodies[pending[:next]]
              pending[:next] += 1
              frames << frame.call(branch)
              next
            end
            outputs = pending[:outputs]
            value = instruction.op == :if && pending[:values].length == 2 ? union(*pending[:values]) : nil
            current[:pending] = nil
          elsif current[:pc] == current[:body].length
            # Full reader returns statements + unique stack nodes. A final
            # statement is never a finite i32 expression in this vocabulary.
            last = current[:stack].uniq { |token| token[0] }.last
            frames.pop
            return last && last[1] if frames.empty?
            parent = frames.last[:pending]
            parent[:values] << (last && last[1])
            @ordinal += 1 if parent[:instruction].op == :if # then/else node
            next
          else
            instruction = current[:body][current[:pc]]
            current[:pc] += 1
            inputs, outputs = @effect.call(instruction, @function)
            stack = current[:stack]
            actual = [inputs, stack.length].min
            args = actual.zero? ? [] : stack.pop(actual)
            missing = inputs - actual
            if missing > 0
              unknowns = Array.new(missing) { @ordinal += 1; [@ordinal, nil] }
              args = unknowns + args
            end
            if ModuleIR::Instruction::CONTROL.include?(instruction.op)
              current[:pending] = {instruction:instruction, outputs:outputs, next:0, values:[]}
              next
            end
            value = case instruction.op
            when :i32_const
              number = instruction.arguments.first
              number if number >= 0
            when :select then union(args[0][1], args[1][1])
            end
            if instruction.op == :call || instruction.op == :call_indirect
              @calls << [instruction, @ordinal + 1]
              @arguments[@ordinal + 1] = args.map { |token| token[1] }.freeze
            end
          end
          @ordinal += 1
          if outputs > 0
            token = [@ordinal, value].freeze
            outputs.times { current[:stack] << token }
          end
          current[:stack].clear if %i[return br br_table unreachable].include?(instruction.op)
        end
      end
    end
  end
end
