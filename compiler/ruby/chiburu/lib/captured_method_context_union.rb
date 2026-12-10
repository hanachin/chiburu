# frozen_string_literal: true
require 'set'
require 'digest'
require_relative 'native_reentry_activation_contracts'
module ChiburuPrototype
  module CapturedMethodContextUnion
    DECLARATION_SHA256 = 'fc3bac0f39537ac7857b9e67ce271d1e0cc9aacfb81f50977428b1427fe481a6'.freeze
    module_function
    def declaration = NativeReentryActivationContracts.dsl.fetch('captured_method_context_union')
    def reviewed? = Digest::SHA256.hexdigest(JSON.generate(declaration)) == DECLARATION_SHA256
    def signature(context)
      return unless context.is_a?(Hash) && !context.empty? && context.all? do |slot,name|
        slot.is_a?(Array) && slot.length == 2 && slot.all? { |v| v.is_a?(Integer) } &&
          slot[0] >= 0 && slot[1] > 0 && name.is_a?(String) && name.valid_encoding? && !name.empty?
      end
      context.sort_by { |slot,_| slot }
    end
    # Group only existing proved finite contexts. Each result contains every
    # original slot value. A missing/unknown slot is never filled from a peer.
    # Grouping introduces cross-products, so it can only add possible calls.
    def project(rows)
      result=rows.to_h; receipts=[]
      return {contexts:result,groups:receipts} unless reviewed?
      finite=rows.select do |_,context|
        signature(context) && (context.values & declaration.fetch('isolate_names')).empty?
      end
      finite.group_by { |_,context| context.keys.sort }.each_value do |partition|
        distinct=partition.group_by { |_,context| signature(context) }
        distinct.keys.sort.each_slice(declaration.fetch('max_distinct_contexts_per_group')) do |batch|
          members=batch.flat_map { |key| distinct.fetch(key) }
          merged=batch.first.to_h.keys.to_h do |slot|
            names=batch.map { |key| key.to_h.fetch(slot) }.uniq.sort.map { |name| name.dup.freeze }
            [slot.dup.freeze,names.length == 1 ? names.first : Set.new(names).freeze]
          end.freeze
          members.each { |key,_| result[key]=merged }
          receipts << {'distinct_input_contexts'=>batch.length,'mapping_count'=>members.length,
            'slot_domains'=>merged.map { |slot,value| {'level'=>slot[0],'slot'=>slot[1],
              'names'=>value.is_a?(Set) ? value.to_a.sort : [value]} }}
        end
      end
      {contexts:result,groups:receipts}
    end
  end
end
