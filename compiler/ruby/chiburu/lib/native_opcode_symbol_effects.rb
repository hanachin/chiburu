# frozen_string_literal: true
require_relative 'native_constant_mutation_effects'
require_relative 'native_reentry_activation_contracts'

module ChiburuPrototype
  module NativeOpcodeSymbolEffects
    DECLARATION_SHA256 = '986d2f65b6b8c4d1cb99b5322d1804e3c86db17f19deeb972b07463f9fc1482b'.freeze
    module_function
    def declaration = NativeReentryActivationContracts.dsl.fetch('opcode_symbol_effects')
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
        'reviewed_declaration'=>reviewed?}
      {'enabled'=>checks.values.all?,'checks'=>checks,'declaration'=>declaration,
        'selection_authorized'=>false,'retention_authorized'=>false}
    rescue StandardError, SystemStackError => error
      {'enabled'=>false,'reason'=>error.class.name,'selection_authorized'=>false,'retention_authorized'=>false}
    end

    # ADD uses the pinned call_result emitter: A is replaced on normal
    # return; its argument area starts at A+1. Keep only immutable literal
    # Symbols below that area, and only where no captured writer can replace
    # the caller slot. Callback, heap and method-world effects remain active.
    def project(input:, record:, instruction:, runtime_bound:, captures_complete:,
                symbol_fact:, stable_register:, frame_unpublished:, contract: declaration)
      return {} unless runtime_bound == true && captures_complete == true && frame_unpublished == true && reviewed?(contract)
      args=instruction['args'];limit=record['nregs']
      return {} unless instruction['op']=='ADD' && !instruction.key?('core_operation') && !instruction.key?('core_fixed') &&
        args.is_a?(Array) && args.length==1 && args[0].is_a?(Integer) &&
        limit.is_a?(Integer) && args[0]>=0 && args[0]+1<limit
      input.select do |register,fact|
        register.is_a?(Integer) && register>=0 && register<args[0] &&
          symbol_fact.call(fact) && stable_register.call(register) == true
      end
    rescue StandardError
      {}
    end
  end
end
