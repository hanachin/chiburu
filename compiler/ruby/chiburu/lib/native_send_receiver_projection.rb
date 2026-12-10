# frozen_string_literal: true
require_relative 'native_reentry_activation_contracts'

module ChiburuPrototype
  # Analysis-only projection of the reviewed, unchanged invocation contract.
  # Receiver identity is independent of the packed selector/argument layout.
  module NativeSendReceiverProjection
    module_function
    def binding(instruction:)
      contracts=NativeReentryActivationContracts
      row=contracts.dsl.fetch('contracts').find { |c|c['id']=='object_send_api_dispatch' }
      projection=row && row['invocation_projection']
      return unless contracts.send(:valid_object_send_invocation_projection?,projection) && instruction.is_a?(Hash)
      args=instruction['args']
      return unless projection['send_opcodes'].include?(instruction['op']) &&
        !instruction.key?('core_operation') && !instruction.key?('core_fixed') &&
        args.is_a?(Array) && args.length==3 && args.all? { |a|a.is_a?(Integer) && a>=0 } && args[2]<=255
      {'contract_id'=>row['id'],'receiver_register'=>args[0],
        'projection'=>'receiver only; selector and argument layout remain independent'}
    rescue StandardError
      nil
    end
  end
end
