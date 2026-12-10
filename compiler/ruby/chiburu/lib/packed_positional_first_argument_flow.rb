# frozen_string_literal: true

require 'set'
require_relative 'method_entry_name_flow'

module ChiburuPrototype
  # Extracts the first positional argument from the supported packed SENDB forms
  # whose layout is fully bounded here. The packed argument vector must
  # already be represented by an ArrayNamePrefix; this helper never infers
  # Array contents or conversion behavior itself.
  module PackedPositionalFirstArgumentFlow
    VERSION = 'packed-positional-first-argument-flow-v2'
    PACKED_CALLS = %w[SENDB SSENDB].freeze
    MAX_FINITE_NAMES = MethodEntryNameFlow::MAX_FINITE_NAMES

    module_function

    # Returns a first_argument_context Hash for a packed positional call with
    # no keywords or a separate packed keyword Hash, or nil for other shapes.
    # A valid packed call with an untracked/empty-unknown vector returns a
    # context whose names and presence are TOP.
    def context(record:, instruction:, state:)
      return unless record.is_a?(Hash) && instruction.is_a?(Hash)
      return if instruction.key?('core_operation')

      op = instruction['op']
      return unless PACKED_CALLS.include?(op)
      args = instruction['args']
      return unless args.is_a?(Array) && args.length == 3

      base, selector_index, callinfo = args
      return unless callinfo.is_a?(Integer) && [15, 255].include?(callinfo)

      nregs = record['nregs']
      nlocals = record['nlocals']
      return unless nregs.is_a?(Integer) && nregs.positive? &&
        nlocals.is_a?(Integer) && nlocals.positive? && nlocals <= nregs
      return unless valid_register?(base, nregs) &&
        valid_register?(base + 1, nregs) && valid_register?(base + 2, nregs)
      # A+1 is the positional vector. For 255, A+2 is the keyword Hash
      # and the block moves to A+3; keyword contents do not index A+1.
      return unless callinfo == 15 || valid_register?(base + 3, nregs)

      symbols = record['symbols']
      return unless symbols.is_a?(Array) && selector_index.is_a?(Integer) &&
        selector_index >= 0 && selector_index < symbols.length
      selector = symbols[selector_index]
      return unless valid_name?(selector)
      # Explicit method_missing has an established argument-context path.
      return if selector == 'method_missing'

      prefix = state.is_a?(Hash) ? state[base + 1] : nil
      return context_from_prefix(prefix)
    rescue StandardError
      nil
    end

    def context_from_prefix(prefix)
      unless prefix.respond_to?(:has_first) && prefix.respond_to?(:first_names)
        return {'names'=>nil, 'present'=>nil}
      end

      case prefix.has_first
      when true
        {'names'=>immutable_symbol_fact(prefix.first_names), 'present'=>true}
      when false
        {'names'=>nil, 'present'=>false}
      else
        {'names'=>nil, 'present'=>nil}
      end
    end
    private_class_method :context_from_prefix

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

    def valid_register?(register, nregs)
      register.is_a?(Integer) && register >= 0 && register < nregs
    end
    private_class_method :valid_register?

    def valid_name?(name)
      name.is_a?(String) && !name.empty? && name.valid_encoding?
    rescue StandardError
      false
    end
    private_class_method :valid_name?
  end
end
