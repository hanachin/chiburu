# frozen_string_literal: true
require_relative 'module_ir'
require_relative 'native_values'
require_relative 'native_instruction_tree_adapter'

module ChiburuPrototype
  module ModuleIR
    # Typed dynamic fragments for NativeValueRuntime. These builders return
    # instruction nodes only; they never construct WAT or retain source text.
    module NativeValueRuntimeIR
      module_function

      def array_enum_targets(symbol_ids:, targets:)
        targets.each_with_object([]) do |(selector, target), nodes|
          method_index = NativeValues::ENUM_METHODS.index(selector.to_s)
          next unless method_index
          symbol = symbol_ids.fetch(selector.to_s)
          raise Invalid, 'array Enumerator target must be an exact integer' unless target.instance_of?(Integer) && (0...2**32).cover?(target)
          raise Invalid, 'array Enumerator symbol ID must be an exact integer' unless symbol.instance_of?(Integer) && (0...2**32).cover?(symbol)

          nodes.concat([
            local(1), const32(method_index), ins(:i32_eq),
            local(0), call('vm_class'), const32(symbol), call('vm_lookup'),
            const32(target), ins(:i32_eq), ins(:i32_and),
            Instruction.new(:if, bodies: [[const32(1), ins(:return)], []], results: [])
          ])
        end.freeze
      end

      def local(index) = Instruction.new(:local_get, arguments: [index])
      def const32(value) = Instruction.new(:i32_const, arguments: [value])
      def call(id) = Instruction.new(:call, arguments: [Ref.new(:function, id)])
      def ins(op) = Instruction.new(op)
    end

    # Prepared hook for binding structural sequences into the folded native
    # value template. Other emitters may contribute splice sequences via super.
    module NativeValueRuntimeTypedSequences
      def native_value_sequences_ir
        base = super
        targets = @array_enum_step_targets || {}
        active = ChiburuPrototype::NativeValues::ENUM_STEP_METHODS.filter_map do |selector|
          target = targets[selector]
          [selector, target] if target
        end.to_h
        nodes = NativeValueRuntimeIR.array_enum_targets(symbol_ids:@symbol_ids, targets:active)
        base.merge('array_enum_targets' => NativeInstructionTreeAdapter.sequence(nodes))
      end
    end
  end
end
