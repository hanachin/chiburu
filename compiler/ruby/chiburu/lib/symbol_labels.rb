# frozen_string_literal: true
module ChiburuPrototype
  module SymbolLabels
    # Hash labels and Symbol#inspect have different rules (e.g. :@x and :+).
    # The host Ruby formats the name only; no guest method is invoked.
    def self.text(name)
      {name.to_sym=>nil}.inspect.delete_prefix('{').delete_suffix(': nil}')
    end
    def self.quoted?(name) = text(name)!=name
  end
end
