# frozen_string_literal: true

require 'yaml'

if defined?(Chiburu)
  module Psych
    def self.safe_load(text)
      raise TypeError, 'YAML source must be a String' unless text.is_a?(String)

      __wit_safe_load(text)
    rescue RuntimeError, ArgumentError, RangeError => error
      reason = error.message
      raise Psych::AliasesNotEnabled.new if reason == 'alias'
      if reason.start_with?('class:')
        raise Psych::DisallowedClass.new('load', reason.delete_prefix('class:'))
      end
      raise Psych::SyntaxError.new(nil, 0, 0, 0, reason, nil)
    end
  end
end
