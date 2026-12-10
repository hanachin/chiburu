# frozen_string_literal: true
require_relative 'receiver_dispatch_context'
module ChiburuPrototype
  # Signature members are possible external calls, not executed-call evidence.
  # Restrict only the owning API; never infer a receiver for its argument hook.
  module RbsDispatchInterfaceScope
    module_function
    def callbacks(types:,selector:,contexts:,receiver_bound:,runtime_bound:)
      mappings=types.methods.keys.select{|m|m.split('#',2).last==selector}
      applied=runtime_bound==true && receiver_bound.is_a?(ReceiverDispatchContext::Bound) &&
        contexts.possible_lookup_owners(receiver_bound).is_a?(Set)
      selected=applied ? mappings.select{|m|contexts.mapping_owner_possible?(receiver_bound,m)} : mappings
      {'callbacks'=>selected.flat_map{|m|types.interface_callbacks(m)}.uniq.sort,
       'candidate_mappings'=>selected,'excluded_mappings'=>mappings-selected,
       'receiver_scope_applied'=>applied,'classification'=>'possible interface calls; argument receivers remain unknown',
       'effects_proven'=>false,'deletion_authority'=>false}
    end
  end
end
