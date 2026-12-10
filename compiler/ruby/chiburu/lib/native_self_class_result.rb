# frozen_string_literal: true
require_relative 'native_constant_mutation_effects'
require_relative 'native_reentry_activation_contracts'

module ChiburuPrototype
  module NativeSelfClassResult
    DECLARATION_SHA256 = 'e14dea661ba46eda0bd329fb199f902f2f9812622a7e7bb05c50d9cbc11e8cde'.freeze
    module_function
    def declaration = NativeReentryActivationContracts.dsl.fetch('self_class_result')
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

    def self_classrefs(context:, receiver_dispatch:, runtime_bound:)
      return unless runtime_bound == true && reviewed?
      receiver_dispatch.classref_receiver_classes(context)
    rescue StandardError
      nil
    end

    def classrefs(snapshot:, context:, receiver_dispatch:, runtime_bound:)
      return unless runtime_bound == true && reviewed? &&
        context.is_a?(ReceiverDispatchContext::Bound) && receiver_dispatch.metadata_complete?
      classes=snapshot['classes']
      return unless classes.is_a?(Hash)
      # An override/alias anywhere is deliberately a conservative refusal.
      return if %w[methods core_methods method_native_aliases].any? do |field|
        table=snapshot.fetch(field,{})
        !table.is_a?(Hash) || table.keys.any? { |key| !key.is_a?(String) || key.end_with?('#class') }
      end
      receiver_dispatch.nominal_receiver_classes(context)
    rescue StandardError
      nil
    end
  end
end
