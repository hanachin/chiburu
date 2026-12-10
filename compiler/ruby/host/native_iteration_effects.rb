# frozen_string_literal: true
require_relative 'native_callback_interfaces'
module ChiburuWIT
  # Consumer of the source-checked ClosedRackFrontier data domain. Facts here
  # affect native arms only; ordinary Ruby dispatch and child bodies remain
  # in the method closure. A returned Hash is diagnostic, not an authority.
  module NativeIterationEffects
    module_function
    def assess(selector:, receiver: nil, block: 'unknown', mode: nil)
      broad = NativeCallbackInterfaces.callbacks(selector)
      return unless %w[each each_pair each_key each_value to_enum enum_for next next_values peek peek_values to_a entries].include?(selector)
      row = {'selector'=>selector, 'receiver'=>receiver || 'unknown', 'block'=>block,
        'mode'=>mode, 'stage'=>'unknown_or_advance', 'callbacks'=>broad,
        'deferred_callbacks'=>[], 'applied'=>false, 'required_facts'=>[]}
      if %w[to_enum enum_for].include?(selector) && mode
        # Construction does not invoke the stored target. Preserve the broad
        # retention obligation as deferred until descriptor uses are bounded.
        row.merge('stage'=>'construct', 'callbacks'=>[], 'deferred_callbacks'=>broad,
          'deferred_target'=>mode, 'applied'=>true,
          'required_facts'=>%w[reviewed_native_runtime finite_literal_mode],
          'remaining_obligation'=>'descriptor uses/escape are not yet tracked')
      elsif receiver == 'Hash' && %w[each each_pair each_key each_value].include?(selector)
        callbacks = NativeCallbackInterfaces.callbacks('each_pair')
        raise ArgumentError, 'Hash iteration protocol changed' unless callbacks == %w[call keys size values]
        # vm_native_hash_send's zero-block branch returns a descriptor. The
        # other arm uses vm_native_sequence then vm_hash_iteration (or its
        # inline equivalent). Both call the block and the Hash storage APIs.
        row.merge('stage'=>block == 'nil' ? 'construct' : block == 'Proc' ? 'advance' : 'construct_or_advance',
          'callbacks'=>block == 'nil' ? [] : callbacks,
          'deferred_callbacks'=>block == 'nil' ? callbacks : [],
          'deferred_target'=>block == 'nil' ? selector : nil, 'applied'=>true,
          'required_facts'=>%w[reviewed_native_runtime checked_Rack_data_domain Hash_receiver],
          'callback_receivers'=>{'call'=>'block', 'keys'=>'receiver', 'values'=>'receiver', 'size'=>'receiver'})
      else
        row.merge('remaining_obligation'=>'receiver/descriptor target or native branch not proven')
      end
    end

    def callback_owners(snapshot, effect, selector)
      role=effect.fetch('callback_receivers',{})[selector]
      receiver=role=='receiver' ? effect['receiver'] : role=='block' && effect['block']=='Proc' ? 'Proc' : nil
      return unless receiver
      flow=ChiburuPrototype::ConstructorReceiverFlow.allocate
      flow.instance_variable_set(:@classes,snapshot.fetch('classes'))
      flow.send(:constant_ancestors,receiver)
    end

    # Called only after all ClosedRackFrontier boundary/body/constant/data
    # checks have succeeded. The first each uses codec fields (Array), the
    # second is dominated by the Hash header guard. Body#each stays unknown.
    def checked_boundary_sites(snapshot)
      id = snapshot.fetch('methods').fetch('Host::Rack::Application#call')
      record = snapshot.fetch('ireps').find { |r| r.fetch('id') == id }
      calls = record.fetch('instructions').select do |ins|
        %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(ins['op']) &&
          record.fetch('symbols').fetch(ins.fetch('args')[1]) == 'each'
      end
      raise ArgumentError, 'reviewed Rack iteration sites changed' unless calls.size == 3
      [[id,calls[0].fetch('pc')],[id,calls[1].fetch('pc')]].zip(%w[Array Hash]).to_h
    end
  end
end
