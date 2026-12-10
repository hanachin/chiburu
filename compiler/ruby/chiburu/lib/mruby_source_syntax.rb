# frozen_string_literal: true
require 'prism'

module ChiburuPrototype
  # Prism inventories dependencies and source positions. mrbc still parses
  # the original text and remains responsible for its executable semantics.
  module MrubySourceSyntax
    BLOCK_PARAMETER_ERRORS = %i[def_params_term def_params_term_paren lambda_open].freeze

    def self.parse(source, **options)
      original = Prism.parse(source, **options)
      return original if original.success?

      offsets = original.errors.filter_map do |error|
        error.location.start_offset if BLOCK_PARAMETER_ERRORS.include?(error.type)
      end
      return original if offsets.empty?

      # mruby accepts &nil in a parameter list. Hide only that nil from
      # Prism, keeping the byte offsets and the block parameter position.
      masked = source.b.dup
      changed = false
      Prism.lex(source, **options).value.each_cons(2) do |(left, _), (right, _)|
        next unless %i[UAMPERSAND AMPERSAND].include?(left.type) && right.type == :KEYWORD_NIL
        offset = right.location.start_offset
        next unless offsets.include?(offset)

        masked[offset, right.location.length] = ' ' * right.location.length
        changed = true
      end
      return original unless changed

      parsed = Prism.parse(masked.force_encoding(source.encoding), **options)
      parsed.success? ? parsed : original
    end
  end
end
