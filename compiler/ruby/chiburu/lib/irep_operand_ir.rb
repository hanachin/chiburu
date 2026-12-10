# frozen_string_literal: true
require_relative 'module_ir'
module ChiburuPrototype
  module ModuleIR
    # A decoded runtime operand, distinct from a compile-time integer literal.
    class IREPOperand
      NAMES=%i[a b c].freeze
      attr_reader :name
      def initialize(name)
        raise Invalid, 'unknown runtime operand' unless NAMES.include?(name)
        @name=name
        freeze
      end
      def self.valid?(value)
        value.instance_of?(self) || (value.is_a?(Integer) && (-(2**31)...2**32).cover?(value))
      end
      RUNTIME=NAMES.map { |name| new(name) }.freeze
    end
  end
end
