# frozen_string_literal: true
require 'digest'

module ChiburuPrototype
  # A stricter equality check for an already authenticated plain-data snapshot.
  # Marshal encodes types, values, order and shared references without creating
  # the sorted duplicate tree used by stable_digest. Never deserialize it.
  # This is input comparison only, not compiler/Host/deletion authority.
  module SnapshotFingerprintIR
    module_function

    def plain_data?(root)
      pending = [root]
      seen = {}.compare_by_identity
      until pending.empty?
        value = pending.pop
        next if seen.key?(value)
        seen[value] = true
        case value.class.name
        when 'Hash'
          return false unless value.instance_of?(Hash) && value.singleton_methods.empty? &&
            value.default.nil? && value.default_proc.nil? && !value.compare_by_identity?
          return false unless value.keys.all? { |key| key.instance_of?(String) }
          value.each { |key, item| pending << key << item }
        when 'Array'
          return false unless value.instance_of?(Array) && value.singleton_methods.empty?
          pending.concat(value)
        when 'String'
          return false unless value.instance_of?(String) && value.singleton_methods.empty?
        when 'Integer', 'Float', 'TrueClass', 'FalseClass', 'NilClass'
          return false unless [Integer, Float, TrueClass, FalseClass, NilClass].include?(value.class)
        else
          return false
        end
      end
      true
    end

    def digest(snapshot, encoder:)
      Digest::SHA256.hexdigest(encoder.call(snapshot))
    end
  end
end
