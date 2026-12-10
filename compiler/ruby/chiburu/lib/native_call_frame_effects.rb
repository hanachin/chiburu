# frozen_string_literal: true
require_relative 'native_constant_mutation_effects'
require_relative 'native_reentry_activation_contracts'

module ChiburuPrototype
  module NativeCallFrameEffects
    DECLARATION_SHA256 = '8a3bf42f7a2bbeb3b4ac0538f7056d50e2158968d360bca6b543a67d7e54aeff'.freeze
    module_function
    def declaration = NativeReentryActivationContracts.dsl.fetch('call_frame_effects')
    def reviewed?(value = declaration)
      Digest::SHA256.hexdigest(JSON.generate(value)) == DECLARATION_SHA256
    end

    def unpublished_frame?(snapshot)
      objects=snapshot['objects']
      objects.is_a?(Array) && objects.all? do |object|
        object.is_a?(Hash) && !%w[Frame CallFrame Binding].include?(object['kind'])
      end
    end

    def assess(audit:, compiler_context:, snapshot:)
      current = audit.instance_of?(NativeRuntimeEdgeAudit::Result) &&
        audit.entry_contract == 'host_call_json_env' &&
        audit.validate_for_compiler_context(generator:compiler_context,snapshot:snapshot,emitted_wat:audit.emitted_wat) == true
      checks = {'current_host_audit'=>current == true,
        'native_callsite_coverage'=>current == true && audit.coverage_complete? == true,
        'runtime_and_continuation_sources'=>NativeConstantMutationEffects.runtime_source_identity['supported'] == true,
        'active_semantic_chains'=>CallableScopeSemanticPins.verify(generator:compiler_context)['supported'] == true,
        'reviewed_declaration'=>reviewed?,
        'no_published_frame'=>unpublished_frame?(snapshot)}
      {'enabled'=>checks.values.all?,'checks'=>checks,'declaration'=>declaration,
        'selection_authorized'=>false,'retention_authorized'=>false}
    rescue StandardError, SystemStackError => error
      {'enabled'=>false,'reason'=>error.class.name,'selection_authorized'=>false,'retention_authorized'=>false}
    end

    # Only the normal-return caller locals preceding the outgoing call area
    # survive. Heap mutation cannot change physical nil/Proc kinds, but a
    # captured slot write can replace the value and therefore prevents reuse.
    def project(state:, record:, instruction:, captured_writes:, runtime_bound:)
      return Array.new(state.length) unless runtime_bound == true && reviewed?
      a=instruction.fetch('args',[])[0]
      return Array.new(state.length) unless declaration['opcodes'].include?(instruction['op']) &&
        !instruction.key?('core_fixed') && !instruction.key?('core_operation') &&
        a.is_a?(Integer) && a >= 0 && a < state.length &&
        record['nlocals'].is_a?(Integer) && captured_writes.is_a?(Set)
      state.each_with_index.map do |kinds, register|
        kinds if register < a && register < record['nlocals'] &&
          !captured_writes.include?(register) && kinds.is_a?(Set) &&
          !kinds.empty? && (kinds - Set[0,10,14]).empty?
      end
    rescue StandardError
      Array.new(state.length)
    end
  end
end
