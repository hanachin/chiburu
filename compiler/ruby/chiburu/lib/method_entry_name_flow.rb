# frozen_string_literal: true

require 'set'
require_relative 'closure_values'

module ChiburuPrototype
  # Describes finite name facts that are guaranteed to exist in a method's
  # local registers immediately after ENTER. This deliberately models only
  # unambiguous selector-forwarding entry shapes: one required selector
  # formal, with or without a rest formal, a rest-only formal, and a
  # rest-only formal with a separate keyword-rest Hash.
  module MethodEntryNameFlow
    VERSION = 'method-entry-name-flow-v1'
    MAX_FINITE_NAMES = 16

    # LOADSYM and the native missing-send path produce immutable Symbols.
    # Keep that identity distinct from a mutable String whose bytes merely
    # happen to spell the same selector.
    SymbolNameSet = Struct.new(:names, keyword_init: true)

    # `has_first` preserves the distinction between a proven non-empty rest
    # Array, a proven empty one, and an unknown splat's size. `first_names`
    # contains only exact selector strings; nil means TOP for that element.
    RestPrefix = Struct.new(:has_first, :first_names, keyword_init: true)

    module_function

    # Build post-ENTER register facts for one invocation.
    #
    # `first_argument_names` is a finite mutable-String Set, a SymbolNameSet,
    # or nil for TOP.
    # `first_argument_present` is true/false/nil for present/absent/unknown;
    # nil is important for splat calls because an unknown splat may be empty.
    # Returns nil when the ENTER layout is malformed or outside the supported
    # subset. An empty frozen Hash means the layout is supported but there is
    # no finite selector fact to seed.
    #
    # The returned Hash maps a local register to either a finite frozen Set of
    # mutable String names, a SymbolNameSet, or a RestPrefix descriptor.
    # The keyword-rest extension is limited to a rest-only positional layout;
    # explicit keyword formals remain unsupported. Callers should convert
    # RestPrefix to their ArrayNamePrefix domain, using a fresh token for this
    # invocation.
    def seed(record:, first_argument_names:, first_argument_present:,
             max_names: MAX_FINITE_NAMES)
      return nil unless max_names.is_a?(Integer) && max_names.positive?
      return nil unless [true, false, nil].include?(first_argument_present)

      aspec = enter_aspec(record)
      return nil unless aspec
      spec = ClosureValues::PositionalEntry.decode(aspec)
      return nil unless supported_block_flags?(spec)
      return nil unless supported_keyword_shape?(spec)

      return nil unless one_required_only?(spec) ||
        one_required_and_rest?(spec) || rest_only?(spec)
      return nil unless formal_registers_fit?(record, spec)

      names = normalize_names(first_argument_names, max_names)
      registers = {}

      if one_required_only?(spec)
        if first_argument_present == true && names
          registers[1] = names
        end
      elsif one_required_and_rest?(spec)
        if first_argument_present == true && names
          registers[1] = names
        end
      elsif rest_only?(spec)
        # The new keyword-rest shape is seeded only from immutable Symbols.
        # Even though vm_enter builds the keyword Hash from its packed argv,
        # keep mutable String bytes outside this newly supported path.
        rest_names = if spec[:keyword_rest] == 1 && !names.is_a?(SymbolNameSet)
          nil
        else
          names
        end
        registers[1] = RestPrefix.new(
          has_first: first_argument_present,
          first_names: first_argument_present == true ? rest_names : nil
        ).freeze
      end

      registers.freeze
    rescue StandardError
      nil
    end

    def enter_aspec(record)
      return nil unless record.is_a?(Hash)
      instructions = record['instructions']
      return nil unless instructions.is_a?(Array) && !instructions.empty?
      return nil unless instructions.all? { |instruction| instruction.is_a?(Hash) }
      return nil unless instructions.count { |instruction| instruction['op'] == 'ENTER' } == 1
      enter = instructions.first
      return nil unless enter['op'] == 'ENTER' && enter['pc'] == 0
      args = enter['args']
      return nil unless args.is_a?(Array) && args.length == 1
      aspec = args.first
      return nil unless aspec.is_a?(Integer) && aspec.between?(0, 0x00ff_ffff)
      aspec
    end
    private_class_method :enter_aspec

    def formal_registers_fit?(record, spec)
      nregs = record['nregs']
      nlocals = record['nlocals']
      return false unless nregs.is_a?(Integer) && nregs.positive?
      return false unless nlocals.is_a?(Integer) && nlocals.positive? && nlocals <= nregs

      # vm_enter lays out required/optional/rest/post, keyword, keyword-rest,
      # then block formals after R0 (self). Validate the entire frame shape,
      # not just the positional register that receives the tracked fact.
      last_formal_register = spec.values_at(:required, :optional, :rest,
        :post, :keywords, :keyword_rest).sum + spec[:block]
      last_formal_register < nregs && last_formal_register < nlocals
    end
    private_class_method :formal_registers_fit?

    def supported_keyword_shape?(spec)
      return true if spec[:keywords].zero? && spec[:keyword_rest].zero?

      # A keyword-rest Hash is stored after the positional formals. For a
      # rest-only method, it cannot shift or replace the first positional
      # element in R1's rest Array. Do not generalize this to explicit keyword
      # formals or mixed required/optional/post layouts.
      rest_only?(spec) && spec[:keywords].zero? && spec[:keyword_rest] == 1
    end
    private_class_method :supported_keyword_shape?

    def supported_block_flags?(spec)
      # A block local does not change positional register placement. Keep the
      # no-block execution mode outside this narrowly proven method-entry
      # contract.
      [0, 1].include?(spec[:block]) && spec[:no_block].zero?
    end
    private_class_method :supported_block_flags?

    def one_required_only?(spec)
      spec.values_at(:required, :optional, :rest, :post) == [1, 0, 0, 0]
    end
    private_class_method :one_required_only?

    def one_required_and_rest?(spec)
      spec.values_at(:required, :optional, :rest, :post) == [1, 0, 1, 0]
    end
    private_class_method :one_required_and_rest?

    def rest_only?(spec)
      spec.values_at(:required, :optional, :rest, :post) == [0, 0, 1, 0]
    end
    private_class_method :rest_only?

    def normalize_names(value, max_names)
      symbol_names = value.is_a?(SymbolNameSet)
      source = symbol_names ? value.names : value
      return nil unless source.is_a?(Set) && !source.empty? && source.length <= max_names
      names = source.to_a
      return nil unless names.all? do |name|
        name.is_a?(String) && !name.empty? && name.valid_encoding?
      end

      normalized = Set.new(names.sort.map { |name| name.dup.freeze }).freeze
      symbol_names ? SymbolNameSet.new(names: normalized).freeze : normalized
    rescue StandardError
      nil
    end
    private_class_method :normalize_names
  end
end
