# frozen_string_literal: true

require 'set'
require_relative 'method_entry_name_flow'

module ChiburuPrototype
  # Carries only an immutable Symbol fact from a simple, fixed-positional
  # static Ruby callsite into the target's first-argument entry context.
  # Mutable Strings remain TOP because aliases outside this local flow may
  # change their bytes before the callee consumes the value.
  module OrdinaryFirstArgumentFlow
    VERSION = 'ordinary-first-argument-flow-v1'
    STATIC_CALLS = %w[SEND SEND0 SSEND SSEND0].freeze
    DYNAMIC_SELECTORS = %w[send __send__ public_send].freeze
    MAX_FINITE_NAMES = MethodEntryNameFlow::MAX_FINITE_NAMES

    module_function

    # Returns a first_argument_context Hash for a well-formed fixed call, or
    # nil when the call shape cannot be proven. A known fixed call with no
    # tracked Symbol value preserves argument presence while leaving names TOP.
    def context(record:, instruction:, state:)
      decoded = decode_callsite(record, instruction)
      return nil unless decoded

      return {'names'=>nil, 'present'=>false} if decoded[:count].zero?

      value = state.is_a?(Hash) ? state[decoded[:first_argument_register]] : nil
      {'names'=>immutable_symbol_fact(value), 'present'=>true}
    rescue StandardError
      nil
    end

    def decode_callsite(record, instruction)
      return unless record.is_a?(Hash) && instruction.is_a?(Hash)
      return if instruction.key?('core_operation')

      op = instruction['op']
      return unless STATIC_CALLS.include?(op)
      args = instruction['args']
      expected_length = %w[SEND0 SSEND0].include?(op) ? 2 : 3
      return unless args.is_a?(Array) && args.length == expected_length

      nregs = record['nregs']
      nlocals = record['nlocals']
      return unless nregs.is_a?(Integer) && nregs.positive? &&
        nlocals.is_a?(Integer) && nlocals.positive? && nlocals <= nregs

      receiver_register = args[0]
      selector_index = args[1]
      return unless valid_physical_register?(receiver_register, nregs)

      symbols = record['symbols']
      return unless symbols.is_a?(Array) && selector_index.is_a?(Integer) &&
        selector_index >= 0 && selector_index < symbols.length
      selector = symbols[selector_index]
      return unless valid_name?(selector)
      return if selector == 'method_missing' || DYNAMIC_SELECTORS.include?(selector)

      if %w[SEND0 SSEND0].include?(op)
        return {count: 0}.freeze
      end

      callinfo = args[2]
      return unless callinfo.is_a?(Integer) && callinfo.between?(0, 0xff)
      count = callinfo & 0x0f
      keyword_count = (callinfo >> 4) & 0x0f
      return if count == 15 || keyword_count != 0
      return {count: 0}.freeze if count.zero?

      first_argument_register = receiver_register + 1
      last_argument_register = receiver_register + count
      return unless valid_physical_register?(last_argument_register, nregs)

      {count: count, first_argument_register: first_argument_register}.freeze
    end
    private_class_method :decode_callsite

    def valid_physical_register?(register, nregs)
      register.is_a?(Integer) && register >= 0 && register < nregs
    end
    private_class_method :valid_physical_register?

    def valid_name?(name)
      name.is_a?(String) && !name.empty? && name.valid_encoding?
    rescue StandardError
      false
    end
    private_class_method :valid_name?

    def immutable_symbol_fact(value)
      return unless value.is_a?(MethodEntryNameFlow::SymbolNameSet)
      source = value.names
      return unless source.is_a?(Set) && !source.empty? &&
        source.length <= MAX_FINITE_NAMES && source.all? { |name| valid_name?(name) }

      names = Set.new(source.to_a.sort.map { |name| name.dup.freeze }).freeze
      MethodEntryNameFlow::SymbolNameSet.new(names: names).freeze
    rescue StandardError
      nil
    end
    private_class_method :immutable_symbol_fact
  end
end
