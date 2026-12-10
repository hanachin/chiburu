# frozen_string_literal: true
require_relative 'closure_values'

module ChiburuPrototype
  # Heap-independent ENTER and keyword-opcode contract. Keyword keys are opaque
  # caller-owned identities; a positional Hash never enters this channel.
  module AppKeywordEntry
    def self.decode(aspec)
      spec = ClosureValues::PositionalEntry.decode(aspec)
      count = spec.values_at(:required, :optional, :rest, :post).sum
      keyword = spec[:keywords] != 0 || spec[:keyword_rest] != 0
      spec.merge(positional_slots: count, keyword_slot: keyword ? count + 1 : nil,
                 block_slot: count + (keyword ? 2 : 1))
    end

    def self.decode_call(encoded)
      positional = encoded & 15
      keywords = (encoded >> 4) & 15
      { positional_count: positional, keyword_count: keywords,
        packed_positional: positional == 15, packed_keywords: keywords == 15 }
    end

    def self.argument_error(message)
      { error: { class: 'ArgumentError', message: message } }
    end

    def self.bind(aspec, arguments, keywords: [], strict: true,
                  array_elements: ->(_value) { nil }, make_array: ->(values) { values },
                  missing_value: nil)
      spec = decode(aspec)
      # The positional binder receives only its own bits. Keyword values are
      # never appended as positional arguments or used to satisfy arity.
      positional_aspec = aspec & ~((31 << 2) | (1 << 1))
      bound = ClosureValues::PositionalEntry.bind(positional_aspec, arguments,
        strict: strict, array_elements: array_elements, make_array: make_array,
        missing_value: missing_value)
      return argument_error(bound[:error]) if bound[:error]
      entries = []
      keywords.each do |key, value|
        existing = entries.index { |pair| pair[0] == key }
        existing ? entries[existing] = [key, value] : entries << [key, value]
      end
      bound.merge(spec: spec, keyword_entries: entries,
                  keyword_slot: spec[:keyword_slot], block_slot: spec[:block_slot])
    end

    def self.key_present(plan, key)
      plan.fetch(:keyword_entries).any? { |pair| pair[0] == key }
    end

    def self.take_keyword(plan, key, key_name: ->(identity) { identity.to_s })
      entries = plan.fetch(:keyword_entries)
      index = entries.index { |pair| pair[0] == key }
      return argument_error("missing keyword: #{key_name.call(key)}") unless index
      { value: entries[index][1], plan: plan.merge(keyword_entries:
          entries.each_with_index.reject { |_pair, offset| offset == index }.map(&:first)) }
    end

    def self.end_keywords(plan, key_name: ->(identity) { identity.to_s })
      first = plan.fetch(:keyword_entries).first
      return argument_error("unknown keyword: #{key_name.call(first[0])}") if first
      { plan: plan }
    end
  end
end
