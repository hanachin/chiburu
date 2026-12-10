# frozen_string_literal: true
require_relative 'native_runtime_edge_audit'
require_relative 'callable_scope_semantic_pins'

module ChiburuPrototype
  # The pinned setters write the constant table, display names and lexical
  # constant owners, not method rows or ancestry. This classifies only that
  # intrinsic native branch. Ruby overrides and callback bodies stay ordinary
  # reachability; no serialized declaration can grant an effect capability.
  module NativeConstantMutationEffects
    REVIEWED_RUNTIME_SOURCE_SHA256 = 'aa8c322ce92068a0411b141fa5ccc4703b46a9f1c0b465a252bf8a1fb198ddcc'.freeze
    DECLARATION = {
      'version'=>'native-constant-table-effects-v1',
      'selectors'=>%w[const_set remove_const], 'opcodes'=>%w[SETCONST SETMCNST],
      'invalidates'=>%w[constant_lookup class_display_name lexical_constant_owner
        class_allocation_metadata constructor_receiver_facts],
      'preserves'=>%w[method_table lookup_ancestry mapped_self_identity],
      'native_ruby_reentry'=>'none_in_intrinsic_constant_update',
      'ruby_override_policy'=>'ordinary_body_reachability',
      'unknown_policy'=>'full_world_invalidation',
      'authority'=>'candidate_classification_only'
    }.freeze
    SELECTORS = %w[const_set remove_const].freeze
    OPCODES = %w[SETCONST SETMCNST].freeze
    module_function

    # Bind the reviewed native writers and their allocation/string/error
    # helpers as well as the existing Host/continuation semantic boundary.
    # Analysis-only files are not used as runtime semantic dependencies.
    def runtime_source_identity(root: File.expand_path('..', __dir__))
      relative = CallableScopeSemanticPins::SOURCES.keys +
        Dir.glob(%w[lib/**/*.wat lib/**/*_runtime.rb lib/**/vm_*.rb].map { |pattern| File.join(root, pattern) })
          .map { |path| path.delete_prefix(root + File::SEPARATOR) }
      rows = relative.uniq.sort.map { |name| [name, Digest::SHA256.file(File.join(root,name)).hexdigest] }
      actual = Digest::SHA256.hexdigest(JSON.generate(rows))
      {'supported'=>actual == REVIEWED_RUNTIME_SOURCE_SHA256,
        'sha256'=>actual, 'path_count'=>rows.length,
        'expected_sha256'=>REVIEWED_RUNTIME_SOURCE_SHA256}
    rescue StandardError
      {'supported'=>false, 'reason'=>'runtime source identity is unavailable'}
    end

    def assess(audit:, compiler_context:, snapshot:, root_obligations:,
               receiver_context:, classref_context:)
      pins = CallableScopeSemanticPins.verify(generator: compiler_context)
      runtime_sources = runtime_source_identity
      actual = audit.instance_of?(NativeRuntimeEdgeAudit::Result)
      current = actual && compiler_context && snapshot &&
        audit.entry_contract == 'host_call_json_env' &&
        audit.validate_for_compiler_context(generator: compiler_context,
          snapshot: snapshot, emitted_wat: audit.emitted_wat) == true
      conditions = {
        'current_in_process_host_audit'=>current == true,
        'native_callsite_coverage_complete'=>current == true && audit.coverage_complete? == true,
        'reviewed_runtime_semantics'=>pins['supported'] == true,
        'constant_update_and_helper_semantics'=>runtime_sources['supported'] == true,
        'declared_constant_only_intrinsic'=>NativeReentryActivationContracts.dsl['constant_table_effects'] == DECLARATION,
        'saved_callable_and_child_roots'=>root_obligations.is_a?(Hash) &&
          root_obligations['complete'] == true && root_obligations['candidate_checks'].is_a?(Hash) &&
          root_obligations['candidate_checks'].values.all? { |value| value == true },
        'receiver_graph_complete'=>receiver_context&.metadata_complete? == true,
        'classref_graph_complete'=>classref_context&.metadata_complete? == true
      }
      {'version'=>DECLARATION['version'],
        'authorized_for_candidate_classification'=>conditions.values.all?,
        'conditions'=>conditions, 'unresolved'=>conditions.filter_map { |k,v| k unless v },
        'declaration'=>DECLARATION, 'pin_set_sha256'=>pins['pin_set_sha256'],
        'runtime_sources'=>runtime_sources,
        'selection_authorized'=>false, 'retention_authorized'=>false,
        'purity_claim'=>false, 'consumer_type_proof'=>false}
    rescue StandardError, SystemStackError => error
      {'version'=>DECLARATION['version'], 'authorized_for_candidate_classification'=>false,
        'conditions'=>{}, 'unresolved'=>["constant effect gate refused: #{error.class}"],
        'selection_authorized'=>false,'retention_authorized'=>false}
    end
  end
end
