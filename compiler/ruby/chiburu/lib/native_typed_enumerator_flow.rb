# frozen_string_literal: true
require_relative 'native_constant_mutation_effects'
require_relative 'native_reentry_activation_contracts'
require_relative 'native_values'

module ChiburuPrototype
  # Reviewed static signatures for all native descriptor constructor routes.
  # Only the selector union is consumed by reachability in this first version.
  # Receiver/argument correlations describe the descriptor, not facts that can
  # be injected into a later consumer without a value-flow proof.
  module NativeTypedEnumeratorFlow
    DECLARATION_SHA256 = '14b6b506df4ef809c13b91d1beef9d46f57490c1642b549dfd8da159d393918d'.freeze
    NATIVE_VALUES_SHA256 = '68c179b2c0ef207e3b14e65b7d142ce1f7ca12ce71d6cd9adeb562426d271762'.freeze
    module_function

    def declaration
      NativeReentryActivationContracts.dsl.fetch('typed_enumerator_flow')
    end

    def reviewed_declaration?(value)
      Digest::SHA256.hexdigest(JSON.generate(value)) == DECLARATION_SHA256
    end

    # The input types here are proved by the pinned native branch, rather
    # than annotations asserted about arbitrary Ruby receivers/call sites.
    def instantiate_implicit(receiver_type:, selector:, argument_types:, block_type:, contract: declaration)
      return unless reviewed_declaration?(contract)
      row = contract.fetch('implicit_producer')
      return unless receiver_type == row['receiver_type'] &&
        row.dig('selector_type','enum').include?(selector) &&
        argument_types == row['argument_types'] && block_type == row['block_type']
      {'type'=>row.dig('returns','type'), 'target_from'=>row.dig('returns','target','from'),
        'selector'=>selector, 'arguments'=>row.dig('returns','arguments','literal'),
        'receiver_type'=>receiver_type}
    end

    def implicit_selector_domain(contract: declaration)
      return unless reviewed_declaration?(contract)
      row = contract.fetch('implicit_producer')
      row.fetch('selector_type').fetch('enum').map do |name|
        instantiate_implicit(receiver_type:row['receiver_type'],selector:name,
          argument_types:row['argument_types'],block_type:row['block_type'],contract:contract).fetch('selector')
      end
    rescue KeyError, NoMethodError
      nil
    end

    def assess(audit:, compiler_context:, snapshot:, root: File.expand_path('..',__dir__))
      current = audit.instance_of?(NativeRuntimeEdgeAudit::Result) &&
        audit.entry_contract == 'host_call_json_env' &&
        audit.validate_for_compiler_context(generator:compiler_context,snapshot:snapshot,emitted_wat:audit.emitted_wat) == true
      # Reuse only the reviewed runtime byte identity, NOT the unrelated
      # constant-mutation effect capability. It covers native factory bodies,
      # copies, allocation and Host entry. NativeValues binds enum encoding.
      runtime = NativeConstantMutationEffects.runtime_source_identity(root:root)
      checks = {
        'current_host_audit'=>current == true,
        'native_callsite_coverage'=>current == true && audit.coverage_complete? == true,
        'runtime_source_identity'=>runtime['supported'] == true,
        'semantic_method_chains'=>CallableScopeSemanticPins.verify(root:root,generator:compiler_context)['supported'] == true,
        'enum_encoding_identity'=>Digest::SHA256.file(File.join(root,'lib/native_values.rb')).hexdigest == NATIVE_VALUES_SHA256,
        'reviewed_typed_declaration'=>reviewed_declaration?(declaration)
      }
      enabled = checks.values.all?
      {'version'=>declaration['version'],'enabled'=>enabled,'checks'=>checks,
        'implicit_selectors'=>enabled ? implicit_selector_domain : NativeValues::ENUM_METHODS,
        'legacy_catalog_size'=>NativeValues::ENUM_METHODS.length,
        'scope'=>'implicit native selector union only; explicit/saved/unknown producers remain independent',
        'consumer_facts_supplied'=>false,'selection_authorized'=>false,'retention_authorized'=>false}
    rescue StandardError, SystemStackError => error
      {'enabled'=>false,'reason'=>error.class.name,'implicit_selectors'=>NativeValues::ENUM_METHODS,
        'selection_authorized'=>false,'retention_authorized'=>false}
    end
  end
end
