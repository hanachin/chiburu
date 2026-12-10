# frozen_string_literal: true
require_relative 'callable_body_closure'
require_relative 'receiver_dispatch_context'

module ChiburuPrototype
  # A freshly allocated native Method is immediately consumed by native
  # Method#owner. There is no alias, callback, handler or captured local through
  # which this descriptor can subsequently be invoked. Acquisition callbacks
  # remain ordinary execution obligations of the original method API.
  class NativeMethodMetadataUse
    def initialize(snapshot)
      @snapshot = snapshot
      @cfg = CallableBodyClosure.new(snapshot)
      @receivers = ReceiverDispatchContext.new(snapshot)
    end

    def prove(record:, instruction:, runtime_bound:, world_stable:)
      return unless runtime_bound == true && world_stable == true && native_owner?
      return unless record.is_a?(Hash) && record['children'] == [] && record['catch_handlers'] == []
      return unless @cfg.analyze_record(record).complete?
      rows = record.fetch('instructions')
      index = rows.index { |row| row.equal?(instruction) }
      return unless index && (consumer = rows[index + 1])
      args = instruction['args']
      return unless %w[SEND SSEND].include?(instruction['op']) && args.is_a?(Array) && args.length == 3 && args[2] == 1
      return unless %w[method public_method singleton_method instance_method].include?(record.fetch('symbols')[args[1]])
      register = args[0]
      return unless register.is_a?(Integer) && record['nlocals'].is_a?(Integer) && record['nregs'].is_a?(Integer) &&
        register >= record['nlocals'] && register + 1 < record['nregs']
      return unless consumer['op'] == 'SEND0' && consumer['args'].is_a?(Array) && consumer['args'].length == 2 &&
        consumer['args'][0] == register && record.fetch('symbols')[consumer['args'][1]] == 'owner'
      return if [instruction, consumer].any? { |row| row.key?('core_fixed') || row.key?('core_operation') }
      {'producer_pc'=>instruction['pc'], 'consumer_pc'=>consumer['pc'], 'temporary_register'=>register,
       'consumer'=>'native Method#owner', 'descriptor_escapes'=>false,
       'acquisition_callbacks_retained'=>true, 'target_mappings_and_bodies_retained'=>true}
    rescue StandardError
      nil
    end

    private

    def native_owner?
      return @native_owner unless @native_owner.nil?
      @native_owner = false
      classes = @snapshot['classes']
      return false unless classes.is_a?(Hash) && @receivers.metadata_complete? &&
        %w[Method UnboundMethod].all? { |name| classes[name].is_a?(Hash) && classes[name]['builtin'] == true }
      # Conservative whole-image check: even an unrelated owner override
      # disables this narrow optimization. Native owner is a fixed field read
      # in the compiler-bound vm_object_parity runtime, with no Ruby callback.
      %w[methods core_methods method_native_aliases method_visibility method_definition_names method_closures].each do |field|
        table = @snapshot.fetch(field, {})
        return false unless table.is_a?(Hash)
        table.each do |mapping, value|
          return false unless mapping.is_a?(String) && mapping.include?('#')
          return false if mapping.split('#', 2).last == 'owner' || (field == 'method_definition_names' && value == 'owner')
        end
      end
      classes.each_value do |row|
        %w[undefined_methods removed_native_methods native_methods].each do |field|
          names = row.fetch(field, [])
          return false unless names.is_a?(Array) && names.all? { |name| name.is_a?(String) } && !names.include?('owner')
        end
      end
      @native_owner = true
    rescue StandardError
      false
    end
  end
end
