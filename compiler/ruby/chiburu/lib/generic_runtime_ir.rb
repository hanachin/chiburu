# frozen_string_literal: true
require_relative 'module_ir'
require_relative 'native_instruction_tree_adapter'

module ChiburuPrototype
  module ModuleIR
    # Dynamic instruction fragments for generic runtime template splices.
    module GenericRuntimeIR
      module_function

      # Replaces GenericGenerator#constants for the vm_constant template hole.
      # `scalar_constants` maps constant name to nil/true/false; `classes` maps
      # class name to the runtime descriptor record containing its integer ID.
      def constants(scalar_constants:, classes:, symbol_ids:)
        nodes = []
        scalar_constants.each do |name, value|
          symbol = symbol_ids[name]
          next unless symbol
          tagged = case value
                   when nil then 0
                   when true then 6
                   when false then 2
                   else raise Invalid, 'unsupported scalar constant value'
                   end
          nodes << Instruction.new(:local_get, arguments: [0])
          nodes << Instruction.new(:i32_const, arguments: [symbol])
          nodes << Instruction.new(:i32_eq)
          nodes << Instruction.new(:if, bodies: [[
            Instruction.new(:i64_const, arguments: [tagged]),
            Instruction.new(:return)
          ]], results: [])
        end
        classes.each do |name, record|
          symbol = symbol_ids[name]
          next unless symbol
          class_id = record.fetch('id')
          raise Invalid, 'class descriptor ID must be an exact integer' unless class_id.instance_of?(Integer) && (0...2**32).cover?(class_id)
          nodes << Instruction.new(:local_get, arguments: [0])
          nodes << Instruction.new(:i32_const, arguments: [symbol])
          nodes << Instruction.new(:i32_eq)
          nodes << Instruction.new(:if, bodies: [[
            Instruction.new(:i32_const, arguments: [class_id]),
            Instruction.new(:local_set, arguments: [2])
          ]], results: [])
        end
        nodes.freeze
      end

      def constants_nodes(**bindings)
        NativeInstructionTreeAdapter.sequence(constants(**bindings), locals: {0 => 'name', 1 => 'p', 2 => 'class'})
      end
    end

    # Base implementation used by GenericGenerator's future constants_ir
    # hook; other prepended emitters can call super and append their arms.
    module GenericRuntimeTypedConstants
      def constants_ir
        GenericRuntimeIR.constants_nodes(scalar_constants:@snapshot.fetch('scalar_constants',{}),
          classes:@snapshot.fetch('classes',{}), symbol_ids:@symbol_ids)
      end
    end
  end
end
