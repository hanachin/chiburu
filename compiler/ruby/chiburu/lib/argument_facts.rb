# frozen_string_literal: true
module ChiburuPrototype
  # A reached signature is a product of the existing value domains.
  # Missing callsites remain absent; zero arguments are an empty signature.
  class ArgumentFacts
    attr_reader :types
    def initialize(types)
      @types=types.freeze
    end
    def join(other)
      raise Unsupported, 'argument signature arity mismatch' unless types.length==other.types.length
      self.class.new(types.zip(other.types).map{|left,right|left.union(right)})
    end
    def ==(other) = other.is_a?(self.class) && types==other.types
    def first = types.first || WatGenerator::TypeSet.new([])
    def manifest = types.map(&:to_s)
  end
end
