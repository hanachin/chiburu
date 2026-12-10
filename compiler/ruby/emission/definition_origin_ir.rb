# frozen_string_literal: true
require_relative '../chiburu/lib/module_assembly_ir'

module ChiburuPrototype
  # This is construction provenance, not a cached validation result. Only the
  # actual builder return can bind a field. The emitted native record is an
  # owned deep immutable copy; explicitly supplied definitions have no entry.
  module DefinitionOriginIR
    DEFINITIONS = ObjectSpace::WeakMap.new
    VALUES = ObjectSpace::WeakMap.new
    OPTIONS = ObjectSpace::WeakMap.new
    private_constant :DEFINITIONS, :VALUES, :OPTIONS
    module_function

    def remember(field, result)
      value = field.value
      supported = if field.style == :native
        value.instance_of?(Hash) && value.frozen? && ModuleIR::IMMUTABLE_COPIES[value]
      elsif field.style == :frame && defined?(FrameDefinitionOriginIR)
        FrameDefinitionOriginIR.built_from?(value, result, id: field.options[:id])
      end
      return unless supported && field.options.frozen?
      # Ruby 3.2 WeakMap values are weak too. Store objects already owned by
      # the field, rather than a receipt array that GC could discard early.
      DEFINITIONS[field] = result
      VALUES[field] = value
      OPTIONS[field] = field.options
    end
    private_class_method :remember

    def owned_definition?(field)
      if field.instance_of?(ModuleIR::AssemblyField) && field.frozen? && field.style == :frame &&
          field.options.instance_of?(Hash) && field.options.frozen? && ModuleIR::IMMUTABLE_COPIES[field.options] &&
          defined?(FrameDefinitionOriginIR)
        return true if FrameDefinitionOriginIR.built_from?(field.value, field.definition, id: field.options[:id])
      end
      return false unless DEFINITIONS[field]
      field.instance_of?(ModuleIR::AssemblyField) && field.frozen? &&
        DEFINITIONS[field].equal?(field.definition) && VALUES[field].equal?(field.value) &&
        OPTIONS[field].equal?(field.options) &&
        ((field.style == :native && field.value.instance_of?(Hash)) ||
          (field.style == :frame && field.value.instance_of?(ModuleIR::IREPFrame)))
    end

    module Builder
      def build_definition
        result = super
        DefinitionOriginIR.send(:remember, self, result)
        result
      end
    end
  end
  ModuleIR::AssemblyField.prepend(DefinitionOriginIR::Builder)
end
