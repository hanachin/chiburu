# frozen_string_literal: true
require_relative '../chiburu/lib/module_ir'
module ChiburuPrototype
  # The generic validator remains the fallback. Recognize only the two exact
  # integer-constant forms, preserving ownership, bounds and error precedence.
  module ScalarInstructionValidationIR
    IR=ModuleIR
    CONSTANTS=%i[CONTROL FLOAT_BITS MEMORY BULK_MEMORY REFERENCED INDEXED].map { |name| [name,IR::Instruction.const_get(name,false)].freeze }.freeze
    def self.original_categories?
      CONSTANTS.all? { |name,value| IR::Instruction.const_get(name,false).equal?(value) }
    end
    module Validation
      private
      def validate_shape!
        return super unless instance_of?(IR::Instruction) && (op==:i32_const || op==:i64_const) &&
          bodies.empty? && results.empty? && ScalarInstructionValidationIR.original_categories?
        raise IR::Invalid,'integer constant required; floating constants unsupported' unless arguments.size==1 && arguments[0].is_a?(Integer)
        value=arguments[0]
        valid=op==:i32_const ? value>=-2147483648 && value<4294967296 : value>=-9223372036854775808 && value<18446744073709551616
        raise IR::Invalid,'integer constant out of range' unless valid
      end
    end
  end
  ModuleIR::Instruction.prepend(ScalarInstructionValidationIR::Validation)
end
