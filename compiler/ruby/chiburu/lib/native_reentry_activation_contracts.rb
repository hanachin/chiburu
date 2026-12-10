# frozen_string_literal: true

require 'json'

module ChiburuPrototype
  # Symbolic operand provenance for producer-dependent native selector edges.
  # This ledger describes what an activated edge reads; it does not establish
  # that the producer/consumer pair is live, prove receiver types, or authorize
  # selection or retention.
  module NativeReentryActivationContracts
    VERSION = 'native-reentry-activation-contracts-v1'.freeze
    DSL_PATH = File.join(__dir__, 'native_reentry_activation_contracts.json').freeze
    PRODUCER_CLASSIFICATION = 'producer_dependent_dynamic_edge'.freeze
    FINITE_NAME_APIS = %w[send public_send __send__].freeze
    RETENTION_FAMILY_IDS = %w[active_method_super_dispatch enumerator_method_dispatch
      method_descriptor_call_dispatch object_send_api_dispatch symbol_to_proc_callback].freeze

    module_function

    def dsl
      @dsl ||= begin
        policy = JSON.parse(File.read(DSL_PATH))
        validate_dsl!(policy)
        deep_freeze(policy)
      end
    rescue JSON::ParserError => error
      raise NativeRuntimeEdgeAudit::AuditRejected,
        "invalid native reentry activation contract DSL: #{error.message}"
    end

    # Projects producer-dependent callsite rows onto declared symbolic
    # operands. It records the supplied row/function digests but does not
    # authenticate standalone rows; only the enclosing in-process audit
    # Result binds them to an exact compiler context.
    def project_audit_rows(rows, function_hashes: {})
      raise NativeRuntimeEdgeAudit::AuditRejected, 'native edge rows must be an Array' unless rows.is_a?(Array)
      raise NativeRuntimeEdgeAudit::AuditRejected, 'function hashes must be a Hash' unless function_hashes.is_a?(Hash)

      contracts = dsl.fetch('contracts')
      producer_rows = rows.select { |row| row.is_a?(Hash) && row['classification'] == PRODUCER_CLASSIFICATION }
      assignments = Hash.new { |hash, key| hash[key] = [] }
      unmatched = []

      producer_rows.each do |row|
        matches = contracts.select { |contract| row_matches?(row, contract) }
        if matches.length == 1 && valid_row_binding?(row)
          assignments[matches.first.fetch('id')] << binding_for(row, matches.first, function_hashes)
        else
          unmatched << {
            'site_id' => row['site_id'],
            'owner' => row['owner'],
            'callee' => row['callee'],
            'selector_expression' => row['selector_expression'],
            'classification' => matches.empty? ? 'unmatched_producer_row' : 'ambiguous_or_malformed_producer_row',
            'matching_contract_ids' => matches.map { |contract| contract.fetch('id') }.sort
          }
        end
      end

      contract_rows = contracts.map do |contract|
        id = contract.fetch('id')
        actual = assignments.fetch(id, [])
        expected_by_owner = contract.fetch('matches').fetch('expected_owner_counts')
        actual_by_owner = actual.group_by { |binding| binding.fetch('owner') }.transform_values(&:length)
        count_matches = actual.length == expected_by_owner.values.sum && actual_by_owner == expected_by_owner
        helpers_bound = contract.fetch('helper_functions', []).all? do |name|
          digest = function_hashes[name]
          digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/)
        end
        state = if !count_matches
          'unknown_contract_shape_mismatch'
        elsif !helpers_bound
          'unknown_helper_source_unbound'
        else
          'symbolic_operand_declared_activation_unproved'
        end
        {
          'id' => id,
          'state' => state,
          'expected_row_count' => expected_by_owner.values.sum,
          'actual_row_count' => actual.length,
          'expected_owner_counts' => expected_by_owner,
          'actual_owner_counts' => actual_by_owner,
          'helper_source_binding_complete' => helpers_bound,
          'symbolic_effect' => contract.slice('selector_from', 'selector_transform', 'receiver_from',
            'arguments_from', 'callback_from', 'api_selectors', 'activation_requires', 'unresolved_when',
            'producer_execution_projection', 'invocation_projection'),
          'conformance' => contract.fetch('conformance'),
          'helper_function_sha256' => contract.fetch('helper_functions', []).to_h do |name|
            [name, function_hashes[name]]
          end,
          'site_bindings' => actual.sort_by { |binding| [binding.fetch('owner'), binding.fetch('site_id')] }
        }
      end

      all_bound_ids = contract_rows.flat_map { |contract| contract.fetch('site_bindings').map { |binding| binding.fetch('site_id') } }
      duplicate_site_ids = all_bound_ids.tally.select { |_, count| count > 1 }.keys.sort
      operand_shape_complete = unmatched.empty? && duplicate_site_ids.empty? &&
        contract_rows.all? do |contract|
          contract.fetch('actual_row_count') == contract.fetch('expected_row_count') &&
            contract.fetch('actual_owner_counts') == contract.fetch('expected_owner_counts')
        end
      function_source_binding_complete = operand_shape_complete &&
        contract_rows.all? { |contract| contract.fetch('state') == 'symbolic_operand_declared_activation_unproved' }
      status = if !operand_shape_complete
        'SYMBOLIC_OPERAND_COVERAGE_INCOMPLETE'
      elsif !function_source_binding_complete
        'SYMBOLIC_OPERAND_FUNCTION_SOURCE_UNBOUND'
      else
        'SYMBOLIC_OPERANDS_AND_FUNCTIONS_MATCHED_ACTIVATION_UNVERIFIED'
      end
      {
        'version' => VERSION,
        'status' => status,
        'producer_dependent_row_count' => producer_rows.length,
        'contracted_row_count' => all_bound_ids.length,
        'operand_shape_coverage_complete' => operand_shape_complete,
        'function_source_binding_complete' => function_source_binding_complete,
        'symbolic_contract_coverage_complete' => operand_shape_complete && function_source_binding_complete,
        'activation_coverage_complete' => false,
        'unmatched_rows' => unmatched.sort_by { |row| [row['owner'].to_s, row['site_id'].to_s] },
        'duplicate_site_ids' => duplicate_site_ids,
        'incoming_selector_forwarding' => forwarding_inventory(rows),
        'contracts' => contract_rows,
        'authority' => dsl.fetch('authority').merge(
          'source_authentication' => 'not established by row projection; enclosing NativeRuntimeEdgeAudit::Result binds the exact compiler context')
      }
    end

    # These wrappers preserve the incoming selector. Unlike a descriptor
    # producer they create no name domain: the reached RITE call itself owns
    # the selector obligation. Optional absence is safe; extra or changed
    # forwarding sites are unknown. The enclosing Result authenticates bytes,
    # function hashes and the reviewed wrapper/handler semantic source pins.
    def forwarding_inventory(rows)
      return {'complete'=>false, 'bindings'=>[]} unless rows.is_a?(Array)
      actual = rows.select { |row| row.is_a?(Hash) && row['classification'] == 'incoming_selector_forwarding' }
      declarations = dsl.fetch('incoming_selector_forwarding')
      bindings = actual.filter_map do |row|
        matches = declarations.select do |declaration|
          %w[owner callee selector_expression].all? { |field| row[field] == declaration[field] }
        end
        next unless matches.one? && valid_row_binding?(row) && row['selector_role'] == 'ruby_dispatch'
        row.slice('site_id', 'owner', 'callee', 'selector_expression', 'owner_function_sha256').merge(
          'contract_id'=>matches.first.fetch('id'))
      end
      complete = bindings.length == actual.length &&
        bindings.map { |row| row.fetch('site_id') }.uniq.length == bindings.length &&
        declarations.all? do |declaration|
          bindings.count { |binding| binding['contract_id'] == declaration.fetch('id') } <= declaration.fetch('maximum_row_count')
        end
      {'complete'=>complete, 'bindings'=>bindings,
        'semantics'=>'unchanged incoming selectors are covered by reached RITE selectors and closed producer domains; no standalone retention authority'}
    rescue KeyError, TypeError, NoMethodError
      {'complete'=>false, 'bindings'=>[]}
    end

    # This verifies the boundary inventory, not a caller-supplied activation
    # flag. SelectorExecutionClosure must independently close all producer
    # operand domains at its execution fixpoint before replacing full retention.
    def retention_inventory_complete?(report)
      return false unless report.is_a?(Hash)
      ledger = report.fetch('native_reentry_activation_contracts')
      return false unless ledger.is_a?(Hash) && ledger['symbolic_contract_coverage_complete'] == true
      contracts = ledger.fetch('contracts')
      return false unless contracts.is_a?(Array) &&
        contracts.map { |row| row.fetch('id') }.sort == RETENTION_FAMILY_IDS.sort
      return false unless contracts.all? do |contract|
        declaration = dsl.fetch('contracts').find { |row| row.fetch('id') == contract.fetch('id') }
        counts = declaration.fetch('matches').fetch('expected_owner_counts')
        bindings = contract.fetch('site_bindings')
        valid_projectable_contract?(contract) &&
          contract['expected_owner_counts'] == counts &&
          contract['actual_owner_counts'] == counts &&
          contract['expected_row_count'] == counts.values.sum &&
          contract['actual_row_count'] == counts.values.sum &&
          bindings.group_by { |binding| binding.fetch('owner') }.transform_values(&:length) == counts
      end
      bound_ids = contracts.flat_map { |row| row.fetch('site_bindings').map { |binding| binding.fetch('site_id') } }
      rows = report.fetch('native_edges')
      return false unless rows.is_a?(Array)
      producer_ids = rows.select { |row| row['classification'] == PRODUCER_CLASSIFICATION }.map { |row| row.fetch('site_id') }
      return false unless producer_ids.sort == bound_ids.sort && bound_ids.uniq.length == bound_ids.length
      producer_rows = rows.select { |row| row['classification'] == PRODUCER_CLASSIFICATION }
      return false unless contracts.all? do |contract|
        declaration = dsl.fetch('contracts').find { |row| row.fetch('id') == contract.fetch('id') }
        contract.fetch('site_bindings').all? do |binding|
          actual = producer_rows.find { |row| row['site_id'] == binding['site_id'] }
          actual && row_matches?(actual, declaration) &&
            %w[site_id owner callee selector_expression owner_function_sha256].all? { |field| actual[field] == binding[field] }
        end
      end
      forwarding = forwarding_inventory(rows)
      return false unless forwarding['complete'] == true
      forwarding_ids = forwarding.fetch('bindings').map { |binding| binding.fetch('site_id') }
      return false unless forwarding.fetch('bindings').all? do |binding|
        report.fetch('native_function_sha256')[binding.fetch('owner')] == binding.fetch('owner_function_sha256')
      end
      return false if rows.any? { |row| row['classification'] == 'unclassified_all_mapping_retention' }
      return false unless rows.all? do |row|
        row['retention_rule'] != 'retain_all_method_mappings' ||
          (row['classification'] == PRODUCER_CLASSIFICATION && bound_ids.include?(row['site_id'])) ||
          (row['classification'] == 'incoming_selector_forwarding' && forwarding_ids.include?(row['site_id']))
      end
      coverage = report.fetch('coverage')
      coverage['native_runtime_edge_coverage_complete'] == true &&
        %w[unclassified_native_callsite_count unclassified_indirect_callsite_count
          unsupported_call_syntax_count unresolved_finite_symbol_id_count].all? { |field| coverage[field] == 0 } &&
        report.fetch('unsupported_call_syntax_sites').empty? &&
        report.fetch('native_indirect_edges').none? { |row| row['classification'] == 'unclassified_all_irep_retention' }
    rescue KeyError, TypeError, NoMethodError
      false
    end

    # Uses already-produced selector events to make concrete projection facts
    # for the finite send operand and active SUPER selector. Call only after
    # SelectorExecutionClosure has validated the Result for its compiler
    # context. The output is candidate evidence only: send still needs native
    # receiver-dispatch resolution, and neither row is upgraded to activation
    # proof here.
    def project_selector_events(audit_result, dispatch_edges, compiler_context:, snapshot:)
      result_class = NativeRuntimeEdgeAudit.const_get(:Result, false)
      return unknown_event_projection('only an actual in-process NativeRuntimeEdgeAudit::Result is accepted') unless
        audit_result.instance_of?(result_class)
      return unknown_event_projection('selector dispatch events are malformed') unless dispatch_edges.is_a?(Array)
      return unknown_event_projection('native audit Result failed exact compiler-context validation') unless
        audit_result.validate_for_compiler_context(generator: compiler_context,
          snapshot: snapshot, emitted_wat: audit_result.emitted_wat) == true

      activation_ledger = audit_result.report.fetch('native_reentry_activation_contracts')
      project_bound_selector_events(activation_ledger, dispatch_edges,
        source_context_validated: true)
    rescue StandardError
      unknown_event_projection('native audit result could not supply a valid activation ledger')
    end

    def project_bound_selector_events(activation_ledger, dispatch_edges, source_context_validated: false)
      unless activation_ledger.is_a?(Hash) && dispatch_edges.is_a?(Array)
        return unknown_event_projection('activation ledger or dispatch events are malformed')
      end
      contracts = activation_ledger.fetch('contracts').to_h { |contract| [contract.fetch('id'), contract] }
      send_contract = contracts['object_send_api_dispatch']
      super_contract = contracts['active_method_super_dispatch']
      send_projectable = valid_projectable_contract?(send_contract)
      super_projectable = valid_projectable_contract?(super_contract)

      send_events = if send_projectable
        dispatch_edges.select do |event|
          event.is_a?(Hash) && FINITE_NAME_APIS.include?(event['selector']) &&
            event['reason'] == 'finite selector operand' &&
            event['site'].is_a?(Hash) && %w[SEND SENDB SSEND SSENDB].include?(event['site']['op']) &&
            event['dynamic_names'].is_a?(Array) && !event['dynamic_names'].empty? &&
            event['dynamic_names'].all? { |name| valid_name?(name) }
        end
      else
        []
      end
      super_events = if super_projectable
        dispatch_edges.select do |event|
          event.is_a?(Hash) &&
            event['selector'] == '<SUPER>' &&
            event['reason'] == 'selector recovered from owning method mappings' &&
            event['site'].is_a?(Hash) && event['site']['op'] == 'SUPER' &&
            event['dynamic_names'].is_a?(Array) && !event['dynamic_names'].empty? &&
            event['dynamic_names'].all? { |name| valid_name?(name) }
        end
      else
        []
      end

      {
        'version' => VERSION,
        'status' => 'FINITE_SELECTOR_EVENT_PROJECTION_ONLY',
        'source' => 'existing SelectorExecutionClosure dispatch_edges',
        'selection_authorized' => false,
        'retention_authorized' => false,
        'activation_coverage_complete' => false,
        'source_authentication' => {
          'native_rows' => source_context_validated ?
            'bound to the exact in-process NativeRuntimeEdgeAudit::Result' :
            'not established by this row/event projection',
          'dispatch_events' => 'caller-supplied; not independently validated by this projection'
        },
        'contract_binding_states' => {
          'object_send_api_dispatch' => send_projectable ? 'source_and_shape_bound' : 'unresolved',
          'active_method_super_dispatch' => super_projectable ? 'source_and_shape_bound' : 'unresolved'
        },
        'send_api_events' => send_events.map do |event|
          {
            'site' => event['site'],
            'api_selector' => event['selector'],
            'projected_selectors' => event.fetch('dynamic_names').uniq.sort,
            'candidate_native_site_ids' => send_contract.fetch('site_bindings').map { |binding| binding.fetch('site_id') },
            'native_callsite_relation' => 'family-level candidate; no one-to-one mapping from this IREP event to a WAT row',
            'receiver_source' => 'api receiver self; receiver class/dispatch target is not present in this selector event',
            'native_branch_activation' => 'unproven_until_receiver_dispatch_target_is_resolved'
          }
        end,
        'super_selector_events' => super_events.map do |event|
          {
            'site' => event['site'],
            'projected_selectors' => event.fetch('dynamic_names').uniq.sort,
            'candidate_native_site_ids' => super_contract.fetch('site_bindings').map { |binding| binding.fetch('site_id') },
            'native_callsite_relation' => 'family-level candidate; reached SUPER event supplies selector names recovered from owning method mappings',
            'receiver_source' => 'active method self',
            'activation_fact' => 'reached active SUPER selector candidate from existing closure event; activation context remains unverified'
          }
        end,
        'unresolved_obligations' => [
          'Symbol#to_proc and Method descriptor producer-to-consumer joins are not supplied by these events',
          'Enumerator descriptor producer-to-consumer joins are not supplied by these events',
          'Object send API receiver dispatch target is not supplied by these events'
        ]
      }
    end
    private_class_method :project_bound_selector_events

    def valid_projectable_contract?(contract)
      contract.is_a?(Hash) && contract['state'] == 'symbolic_operand_declared_activation_unproved' &&
        contract['site_bindings'].is_a?(Array) && !contract['site_bindings'].empty? &&
        contract['site_bindings'].all? do |binding|
          binding['site_id'].is_a?(String) && binding['site_id'].match?(/\A[0-9a-f]{64}\z/) &&
            binding['owner_function_sha256'].is_a?(String) && binding['owner_function_sha256'].match?(/\A[0-9a-f]{64}\z/)
        end && contract.fetch('helper_function_sha256').all? do |_, digest|
          digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/)
        end
    end
    private_class_method :valid_projectable_contract?

    # Machine-readable view of the existing Object send contract. This binds
    # registers only; it neither proves native dispatch nor narrows receivers.
    def object_send_invocation_binding(instruction:)
      declaration = dsl.fetch('contracts').find { |row| row['id'] == 'object_send_api_dispatch' }
      projection = declaration && declaration['invocation_projection']
      return nil unless valid_object_send_invocation_projection?(projection)
      return nil unless instruction.is_a?(Hash) && projection['send_opcodes'].include?(instruction['op']) &&
        !instruction['core_operation'] && !instruction['core_fixed']
      args = instruction['args']
      return nil unless args.is_a?(Array) && args.length == 3 &&
        args.all? { |value| value.is_a?(Integer) && value >= 0 } && args[2] <= 255
      positional = args[2] & 15
      keywords = args[2] >> 4
      return nil unless positional.between?(1, 14) && keywords < 15
      offset = projection.fetch('arguments_from').fetch('drop_positional')
      count = positional - offset
      {'contract_id'=>declaration['id'], 'version'=>projection['version'],
        'receiver_register'=>args[0],
        'selector_register'=>args[0] + 1 + projection.fetch('selector_from').fetch('positional_index'),
        'target_positional_count'=>count, 'keyword_count'=>keywords,
        'first_argument_register'=>count > 0 ? args[0] + 1 + offset : nil,
        'first_argument_present'=>count > 0 ? true : keywords.zero? ? false : nil,
        'block_from'=>projection['block_from'],
        'selection_authorized'=>false, 'retention_authorized'=>false}
    rescue StandardError
      nil
    end

    def valid_object_send_invocation_projection?(projection)
      projection == {
        'version'=>'native-invocation-projection-v1',
        'send_opcodes'=>%w[SEND SSEND SENDB SSENDB],
        'receiver_from'=>{'register'=>'call.receiver'},
        'selector_from'=>{'positional_index'=>0},
        'arguments_from'=>{'drop_positional'=>1, 'preserve_keywords'=>true},
        'block_from'=>'call.block',
        'argument_layout'=>'fixed_positional_with_packed_keyword_count',
        'unknown_policy'=>'retain_all_candidates',
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end
    private_class_method :valid_object_send_invocation_projection?

    # Decode the existing descriptor contract at a real producer instruction.
    # This declares only the native branch's target=self relation; a caller
    # must still authenticate the runtime and the current lookup-world fact.
    # It does not bind a later descriptor consumer or exclude Ruby overrides.
    def enumerator_self_producer_binding(record:, instruction:, selector:)
      declaration = dsl.fetch('contracts').find { |row| row['id'] == 'enumerator_method_dispatch' }
      projection = declaration && declaration['producer_execution_projection']
      return nil unless valid_enumerator_producer_projection?(projection)
      return nil unless record.is_a?(Hash) && instruction.is_a?(Hash) &&
        projection['api_selectors'].include?(selector) &&
        projection['send_opcodes'].include?(instruction['op']) &&
        !instruction['core_operation'] && !instruction['core_fixed']
      args = instruction['args']
      return nil unless args.is_a?(Array) && args.length == (instruction['op'] == 'SSEND0' ? 2 : 3) &&
        args.all? { |value| value.is_a?(Integer) && value >= 0 } &&
        record['symbols'].is_a?(Array) && record['symbols'][args[1]] == selector
      argc = instruction['op'] == 'SSEND0' ? 0 : args[2]
      return nil unless argc.between?(0, 14) # 15=packed; high bits encode keywords.
      {'contract_id'=>declaration['id'], 'version'=>projection['version'],
        'receiver_from'=>projection['receiver_from'],
        'selector_register'=>argc.zero? ? nil : args[0] + 1,
        'default_selector'=>argc.zero? ? projection.dig('selector_from', 'default_when_no_arguments') : nil,
        'execution_scope'=>projection['execution_scope'],
        'consumer_receiver_fact'=>projection['consumer_receiver_fact']}
    rescue StandardError
      nil
    end

    def valid_enumerator_producer_projection?(value)
      value == {
        'version'=>'native-enumerator-self-producer-v1',
        'api_selectors'=>%w[to_enum enum_for], 'send_opcodes'=>%w[SSEND SSEND0],
        'receiver_from'=>'current_method.self',
        'selector_from'=>{'argument_index'=>0, 'default_when_no_arguments'=>'each'},
        'argument_layout'=>'unpacked_positional_without_keywords',
        'execution_scope'=>'eager_producer_may_call_candidates_only',
        'consumer_receiver_fact'=>'not_supplied',
        'unknown_policy'=>'retain_all_selector_owners',
        'world_policy'=>'current_unchanged_lookup_world_only'}
    end
    private_class_method :valid_enumerator_producer_projection?

    def validate_dsl!(policy)
      raise NativeRuntimeEdgeAudit::AuditRejected, 'unsupported native activation contract DSL' unless
        policy.is_a?(Hash) && policy['schema'] == 'native-reentry-activation-contract-dsl-v1' &&
          policy['version'] == VERSION &&
          policy.dig('audit_binding', 'audit_version') == NativeRuntimeEdgeAudit::VERSION &&
          policy['contracts'].is_a?(Array) && policy['authority'].is_a?(Hash)

      forwarding = policy['incoming_selector_forwarding']
      raise NativeRuntimeEdgeAudit::AuditRejected, 'malformed incoming-selector forwarding declaration' unless
        forwarding.is_a?(Array) && forwarding.map { |row| row['owner'] }.sort ==
          %w[$vm_expanded_keyword_send $vm_send_vcall].sort &&
          forwarding.all? do |row|
            row['id'].is_a?(String) && row['callee'] == '$vm_send' &&
              row['selector_expression'] == '(local.get $name)' && row['maximum_row_count'] == 1 &&
              row['source_template'].is_a?(String)
          end
      ids = policy.fetch('contracts').map do |contract|
        raise NativeRuntimeEdgeAudit::AuditRejected, 'malformed native activation declaration' unless
          contract.is_a?(Hash) && contract['id'].is_a?(String) &&
            contract['matches'].is_a?(Hash) && contract['matches']['owners'].is_a?(Array) &&
            !contract['matches']['owners'].empty? && contract['matches']['callee'].is_a?(String) &&
            contract['matches']['selector_expression'].is_a?(String) &&
            contract['matches']['expected_owner_counts'].is_a?(Hash) &&
            contract['matches']['expected_owner_counts'].values.all? { |value| value.is_a?(Integer) && value >= 0 } &&
            %w[selector_from selector_transform receiver_from arguments_from activation_requires unresolved_when].all? do |field|
              contract[field].is_a?(String) || contract[field].is_a?(Array)
            end
        expected = contract.fetch('matches').fetch('expected_owner_counts')
        raise NativeRuntimeEdgeAudit::AuditRejected, 'owner counts do not match owner declarations' unless
          expected.keys.sort == contract.fetch('matches').fetch('owners').sort
        contract.fetch('id')
      end
      raise NativeRuntimeEdgeAudit::AuditRejected, 'duplicate native activation contract ids' unless ids.uniq.length == ids.length
      raise NativeRuntimeEdgeAudit::AuditRejected, 'authority claims deletion or activation proof' unless
        policy.dig('authority', 'selection_authorized') == false &&
          policy.dig('authority', 'retention_authorized') == false &&
          policy.dig('authority', 'changes_existing_retention_rule') == false &&
          policy.dig('authority', 'activation_coverage_complete') == false &&
          policy.dig('authority', 'conformance_verified') == false
      raise NativeRuntimeEdgeAudit::AuditRejected, 'native operand conformance must remain unverified' unless
        policy.fetch('contracts').all? do |contract|
          contract.dig('conformance', 'state') == 'unverified'
        end
      true
    end
    private_class_method :validate_dsl!

    def row_matches?(row, contract)
      match = contract.fetch('matches')
      match.fetch('owners').include?(row['owner']) && row['callee'] == match.fetch('callee') &&
        row['selector_expression'] == match.fetch('selector_expression')
    end
    private_class_method :row_matches?

    def valid_row_binding?(row)
      row['site_id'].is_a?(String) && row['site_id'].match?(/\A[0-9a-f]{64}\z/) &&
        row['owner_function_sha256'].is_a?(String) && row['owner_function_sha256'].match?(/\A[0-9a-f]{64}\z/)
    end
    private_class_method :valid_row_binding?

    def binding_for(row, contract, function_hashes)
      {
        'site_id' => row.fetch('site_id'),
        'owner' => row.fetch('owner'),
        'callee' => row.fetch('callee'),
        'selector_expression' => row.fetch('selector_expression'),
        'owner_function_sha256' => row.fetch('owner_function_sha256'),
        'helper_functions' => contract.fetch('helper_functions', []).to_h do |name|
          [name, function_hashes[name]]
        end
      }
    end
    private_class_method :binding_for

    def unknown_event_projection(reason)
      {
        'version' => VERSION,
        'status' => 'UNKNOWN_EVENT_PROJECTION',
        'reason' => reason,
        'selection_authorized' => false,
        'retention_authorized' => false,
        'activation_coverage_complete' => false
      }
    end
    private_class_method :unknown_event_projection

    def valid_name?(name)
      name.is_a?(String) && !name.empty? && name.valid_encoding?
    end
    private_class_method :valid_name?

    def deep_freeze(value)
      case value
      when Hash
        value.each { |key, item| deep_freeze(key); deep_freeze(item) }
      when Array
        value.each { |item| deep_freeze(item) }
      end
      value.freeze
    end
    private_class_method :deep_freeze
  end
end
