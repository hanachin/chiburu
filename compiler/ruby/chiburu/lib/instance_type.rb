# frozen_string_literal: true
require 'json'

module ChiburuPrototype
  # A value-local nominal type, not a mutable owner-wide type environment.
  # Alternatives retain their own arguments; unknown is represented by nil.
  class InstanceType
    LIMIT = 16
    DEPTH = 8
    NODES = 256
    attr_reader :alternatives

    def initialize(alternatives:, depth: 0, budget: nil)
      budget ||= [NODES]
      raise ArgumentError if (budget[0] -= 1) < 0
      raise ArgumentError unless depth < DEPTH && alternatives.is_a?(Array) && alternatives.length.between?(1, LIMIT)
      rows = alternatives.map do |row|
        raise ArgumentError unless row.is_a?(Hash) && row.keys.sort == %w[args name] &&
          row['name'].is_a?(String) && !row['name'].empty? && row['args'].is_a?(Array) && row['args'].length <= LIMIT
        args = row['args'].map do |arg|
          next nil if arg.nil?
          value = arg.is_a?(InstanceType) ? arg.to_h : arg
          raise ArgumentError unless value.is_a?(Hash) && value.keys == ['alternatives']
          self.class.new(alternatives: value['alternatives'], depth: depth + 1, budget: budget)
        end.freeze
        {'name'=>row['name'].dup.freeze, 'args'=>args}.freeze
      end
      @alternatives = rows.uniq { |r| JSON.generate(serialize(r)) }.sort_by { |r| JSON.generate(serialize(r)) }.freeze
      freeze
    end

    def self.nominal(name, args = []) = new(alternatives: [{'name'=>name, 'args'=>args}])
    def self.from_h(value)
      return value if value.is_a?(self)
      return unless value.is_a?(Hash) && value.keys == ['alternatives']
      new(alternatives: value['alternatives'])
    rescue ArgumentError, SystemStackError
      nil
    end

    def join(other)
      return unless other.is_a?(self.class)
      rows = (alternatives + other.alternatives).uniq { |r| JSON.generate(serialize(r)) }
      self.class.new(alternatives: rows) if rows.length <= LIMIT
    rescue ArgumentError
      nil
    end

    def names = alternatives.map { |row| row['name'] }.uniq.sort
    def to_h = {'alternatives'=>alternatives.map { |row| serialize(row) }}
    def to_json(*args) = to_h.to_json(*args)
    def ==(other) = other.is_a?(self.class) && to_h == other.to_h
    alias eql? ==
    def hash = to_h.hash

    private

    def serialize(row)
      {'name'=>row['name'], 'args'=>row['args'].map { |arg| arg&.to_h }}
    end
  end
end
