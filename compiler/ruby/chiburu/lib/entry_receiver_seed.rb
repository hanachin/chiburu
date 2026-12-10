# frozen_string_literal: true
require_relative 'receiver_dispatch_context'
require_relative 'instance_type'
module ChiburuPrototype
  # A fact about this one authenticated entry invocation, never an IREP-wide
  # receiver restriction. Reentry/callback contexts keep their own domains.
  module EntryReceiverSeed
    def self.for_saved_root(snapshot,runtime_bound:)
      return nil unless runtime_bound==true
      objects=snapshot.fetch('objects',[]).select{|o|o['id']==snapshot['root_app_id']}
      return nil unless objects.one?
      root=objects.first
      return nil unless root['kind']=='Instance' && root['class'].is_a?(String)
      contexts=ReceiverDispatchContext.new(snapshot)
      context=contexts.for_instance_type(InstanceType.nominal(root['class']))
      return nil unless context
      start=root['singleton_class'] || root['class']
      context=ReceiverDispatchContext::Bound.new(kind:context.kind,anchor:context.anchor,
        instance_type:context.instance_type,lookup_roots:[start.dup.freeze].freeze).freeze
      return nil unless contexts.possible_lookup_owners(context)&.any?
      context
    rescue StandardError, SystemStackError
      nil
    end

    def self.context(snapshot,lookup:,runtime_bound:)
      return nil unless lookup.is_a?(Hash) && lookup['valid']==true
      context=for_saved_root(snapshot,runtime_bound:runtime_bound)
      return nil unless context
      return nil if lookup['lookup_start'] && lookup['lookup_start']!=context.lookup_roots.first
      return nil unless ReceiverDispatchContext.new(snapshot).possible_lookup_owners(context)&.include?(lookup.dig('winner','owner'))
      context
    rescue StandardError, SystemStackError
      nil
    end
  end
end
