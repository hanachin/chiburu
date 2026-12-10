# frozen_string_literal: true
module ChiburuPrototype
  # With no saved NativeProc, the two arbitrary-callable loads in the
  # reviewed runtime need a reached >>/<< producer. Unknown producer inputs
  # activate TOP eagerly; no producer-to-consumer alias proof is assumed.
  module NativeProcComposition
    OPERANDS = [
      '(i64.load (call $vm_array_data (local.get $sequence)))',
      '(i64.load offset=8 (call $vm_array_data (local.get $sequence)))'
    ].freeze
    PRODUCERS = %w[<< >>].freeze
    module_function
    def inventory(plan:, snapshot:, runtime_bound:)
      return {'enabled'=>false,'sites'=>[],'reason'=>'source-bound producer coverage denied'} unless
        runtime_bound == true && plan.is_a?(Hash) && plan['enabled'] == true
      objects=snapshot['objects']
      return {'enabled'=>false,'sites'=>[],'reason'=>'saved NativeProc may encode a composition'} unless
        objects.is_a?(Array) && objects.all? { |o|o.is_a?(Hash) && o['kind']!='NativeProc' }
      sites=Array(plan['sites']).select do |r|
        r['role']=='unknown_callable' && r['owner']=='$vm_native_send' &&
          OPERANDS.include?(r['receiver_expression'])
      end
      exact=sites.length==2 && sites.map { |r|r['receiver_expression'] }.sort==OPERANDS.sort
      {'enabled'=>exact,'sites'=>exact ? sites : [],
        'reason'=>exact ? nil : 'current composition operand census is not exact',
        'activation'=>'any reached possible native Proc#>> or Proc#<< producer; TOP receiver'}
    end
  end
end
