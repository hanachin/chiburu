# frozen_string_literal: true
module ChiburuPrototype
  # One call shape for method entry and block invocation. Unknown information
  # keeps overloads; an unsupported signature never becomes an empty proof.
  class RbsCallContract
    attr_reader :overloads
    def initialize(overloads, positional_count:, block_presence:, keywords:)
      @overloads = []
      return unless keywords == 'none' && (positional_count.nil? ||
        (positional_count.is_a?(Integer) && positional_count >= 0)) &&
        [nil, 'known_nil', 'known_non_nil'].include?(block_presence)
      @overloads = Array(overloads).select do |mt|
        fn = mt.type
        minimum = fn.required_positionals.length + fn.trailing_positionals.length
        maximum = fn.rest_positionals ? nil : minimum + fn.optional_positionals.length
        arity = positional_count.nil? || (positional_count >= minimum && (!maximum || positional_count <= maximum))
        block = case block_presence
        when 'known_nil' then !mt.block || !mt.block.required
        when 'known_non_nil' then true # Ruby accepts an unused block, too.
        else true
        end
        arity && block && fn.required_keywords.empty?
      end.freeze
    end

    def block_types
      return if overloads.empty? || overloads.any? { |mt| !mt.block }
      overloads.map { |mt| mt.block.type }.freeze
    end

    # nil entries mean no explicit self binding, not a proof of lexical
    # identity. Keep every compatible overload, including unspecified ones.
    def block_self_types
      return if overloads.empty? || overloads.any? { |mt| !mt.block }
      overloads.map { |mt| mt.block.self_type }.freeze
    end

    def finite_block_returns(catalog, scope:)
      types = block_types
      return unless types
      rows = types.map { |fn| catalog.finite_symbols(fn.return_type, scope: scope) }
      return unless rows.all? && rows.none? { |r| r[:nullable] }
      names = rows.flat_map { |r| r[:names] }.uniq.sort
      names.freeze if names.length.between?(1, 16)
    end
  end
end
