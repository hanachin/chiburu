# frozen_string_literal: true
require 'digest'
require 'json'
require 'set'
require_relative 'native_reentry_activation_contracts'
require_relative 'method_entry_name_flow'
require_relative 'argument_prefix_relations'
require_relative 'positional_sequence'
module ChiburuPrototype
  # Monotone joins of existing facts, not declarations that invent input types.
  module ReceiverArgumentContextUnion
    DECLARATION_SHA256 = '87848b98e1be57208a5b85b32033eea1717e3556ea21cfc1bc3a5a60417a61ec'.freeze
    module_function
    def declaration = NativeReentryActivationContracts.dsl.fetch('receiver_argument_context_union')
    def reviewed? = Digest::SHA256.hexdigest(JSON.generate(declaration)) == DECLARATION_SHA256
    def partition(argument)
      return [:unknown] unless argument.is_a?(Hash)
      value = argument['names']
      kind = if value.is_a?(MethodEntryNameFlow::SymbolNameSet)
        :symbols
      elsif value.is_a?(Set)
        :strings
      else
        :unknown
      end
      base=[argument['present'], kind]
      base << ArgumentPrefixRelations.tail_partition(argument) if ArgumentPrefixRelations.tail_signature(argument)
      base
    end
    def names(argument)
      value = argument.is_a?(Hash) && argument['names']
      value = value.names if value.is_a?(MethodEntryNameFlow::SymbolNameSet)
      return unless value.is_a?(Set) && !value.empty? && value.all? { |v| v.is_a?(String) && !v.empty? }
      value
    end
    def compatible?(left, right)
      return false unless partition(left) == partition(right)
      return false unless ArgumentPrefixRelations.tail_compatible?(left,right)
      a = names(left); b = names(right)
      return true if a.nil? && b.nil?
      return false unless a && b
      (a | b).length <= declaration.fetch('max_names')
    end
    def join_argument(left, right)
      return nil unless left.is_a?(Hash) && right.is_a?(Hash)
      present = left['present'] == right['present'] ? left['present'] : nil
      a = names(left); b = names(right)
      value = nil
      if partition(left) == partition(right) && a && b
        combined = a | b
        if combined.length <= declaration.fetch('max_names')
          combined = Set.new(combined.map { |n| n.dup.freeze }).freeze
          value = partition(left)[1] == :symbols ?
            MethodEntryNameFlow::SymbolNameSet.new(names: combined).freeze : combined
        end
      end
      result=ArgumentPrefixRelations.attach_join({'present'=>present,'names'=>value},left,right)
      a=left['positional_sequence'];b=right['positional_sequence']
      result['positional_sequence']=a.join(b) if a.is_a?(PositionalSequence) && b.is_a?(PositionalSequence)
      result['argument_type_binding']='fixed_call' if left['argument_type_binding']=='fixed_call' && right['argument_type_binding']=='fixed_call'
      result.freeze
    end
  end
end
