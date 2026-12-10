# frozen_string_literal: true
require_relative 'native_iteration_effects'
module ChiburuWIT
  # Consumed only AFTER ClosedRackFrontier validates the wrapper source/body,
  # builtin lookup, and ClosedEntryEffectSlice's Array-of-String response body.
  # Facts describe the receiver at a specific call, never a global selector.
  module ClosedRackCallReceivers
    module_function
    def checked_sites(snapshot)
      sites=NativeIterationEffects.checked_boundary_sites(snapshot)
      id=snapshot.fetch('methods').fetch('Host::Rack::Application#call')
      record=snapshot.fetch('ireps').find{|r|r.fetch('id')==id}
      calls=record.fetch('instructions').select{|i|ChiburuPrototype::GenericReachability::SENDS.include?(i['op'])}
      named=->(name){calls.select{|i|record.fetch('symbols').fetch(i.fetch('args')[1])==name}}
      deletes=named.call('delete');each=named.call('each')
      raise ArgumentError,'reviewed Rack receiver sites changed' unless deletes.size==1 && each.size==3
      # env starts as {}, is not reassigned, and delete precedes the app call.
      sites[[id,deletes.first.fetch('pc')]]='Hash'
      # The app effect proof validates this return shape; no guest mutation
      # occurs between destructuring the response and iterating its body.
      sites[[id,each.last.fetch('pc')]]='Array'
      # The reviewed wrapper validates Integer status before these bounds.
      comparisons=record.fetch('instructions').select{|i|%w[GE LE].include?(i['op'])}
      raise ArgumentError,'reviewed status bounds changed' unless comparisons.map{|i|i['op']}.sort==%w[GE LE]
      comparisons.each{|i|sites[[id,i.fetch('pc')]]='Integer'}
      sites
    end
    def owners(snapshot, receiver)
      return unless receiver
      flow=ChiburuPrototype::ConstructorReceiverFlow.allocate
      flow.instance_variable_set(:@classes,snapshot.fetch('classes'))
      flow.send(:constant_ancestors,receiver)
    end
  end
end
