# frozen_string_literal: true
require 'json'
require_relative 'instance_type'
module ChiburuPrototype
  # Ordered value candidates with an independently known length. An unknown
  # element never erases its neighbours, and an unknown tail is not empty.
  class PositionalSequence
    LIMIT = 16
    attr_reader :prefix, :length
    def initialize(prefix:, length: nil)
      raise ArgumentError unless prefix.is_a?(Array) && prefix.length <= LIMIT &&
        (length.nil? || length.is_a?(Integer) && length >= prefix.length)
      @prefix = prefix.map do |value|
        next nil if value.nil?
        if value.is_a?(Hash) && value.keys == ['instance_type']
          type = InstanceType.from_h(value['instance_type'])
          raise ArgumentError unless type
          next {'instance_type'=>type}.freeze
        end
        if value.is_a?(Hash) && value == {'non_classref'=>true}
          next {'non_classref'=>true}.freeze
        end
        if value.is_a?(Hash) && value.keys==['classrefs'] && value['classrefs'].is_a?(Array) &&
            value['classrefs'].length>64 && value['classrefs'].all? { |n|n.is_a?(String) && !n.empty? }
          next nil
        end
        raise ArgumentError unless value.is_a?(Hash) && value.keys == ['classrefs'] &&
          value['classrefs'].is_a?(Array) && !value['classrefs'].empty? &&
          value['classrefs'].length <= 64 &&
          value['classrefs'].all? { |name| name.is_a?(String) && !name.empty? }
        {'classrefs'=>value['classrefs'].uniq.sort.map { |n| n.dup.freeze }.freeze}.freeze
      end.freeze
      @length = length
      freeze
    end
    def empty? = length == 0
    def drop(count)
      raise ArgumentError unless count.is_a?(Integer) && count >= 0
      self.class.new(prefix: prefix.drop(count), length: length && [length-count,0].max)
    end
    def prepend(value)
      self.class.new(prefix: ([value] + prefix).take(LIMIT), length: length && length + 1)
    end
    def join(other)
      raise ArgumentError unless other.is_a?(self.class)
      size = [prefix.length, other.prefix.length].min
      values = size.times.map do |i|
        a=prefix[i]; b=other.prefix[i]
        if a && b && a['instance_type'] && b['instance_type']
          type = a['instance_type'].join(b['instance_type'])
          next type && {'instance_type'=>type}
        end
        next {'non_classref'=>true} if a == {'non_classref'=>true} && b == a
        names=a && b && a['classrefs'] && b['classrefs'] && (a['classrefs'] + b['classrefs']).uniq.sort
        names && names.length <= 64 ? {'classrefs'=>names} : nil
      end
      self.class.new(prefix: values, length: length == other.length ? length : nil)
    end
    def to_h = {'prefix'=>prefix, 'length'=>length}
    def to_json(*args) = to_h.to_json(*args)
    def self.from_context(context)
      return unless context.is_a?(Hash)
      value=context['positional_sequence']
      return value if value.is_a?(self)
      return new(prefix: [], length: 0) if context['present']==false && context['keywords']=='none'
      return unless context['present']==true
      tail=context['following']
      new(prefix: [nil], length: tail.is_a?(Hash) && tail['present']==false && context['keywords']=='none' ? 1 : nil)
    end
  end
end
