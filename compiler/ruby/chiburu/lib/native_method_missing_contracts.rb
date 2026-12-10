# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'native_runtime_edge_audit'
require_relative 'runtime_source_loader_boundary'

module ChiburuPrototype
  # Source-bound inventory for the native method_missing lookup and the
  # currently reviewed producer boundary. This is a diagnostic candidate only:
  # it does not prove every miss producer or authorize dropping the fallback
  # method_missing root.
  module NativeMethodMissingContracts
    VERSION = 'native-method-missing-contracts-v142'.freeze
    DSL_PATH = File.join(__dir__, 'native_method_missing_contracts.json').freeze
    PROJECT_ROOT = File.expand_path('..', __dir__).freeze
    SELECTOR = 'method_missing'.freeze
    REQUIRED_COVERAGE_FIELDS = %w[
      unclassified_native_callsite_count unclassified_indirect_callsite_count
      unsupported_call_syntax_count unresolved_finite_symbol_id_count
    ].freeze

    module_function

    def dsl
      @dsl ||= begin
        value = JSON.parse(File.read(DSL_PATH))
        validate_dsl!(value)
        deep_freeze(value)
      end
    rescue JSON::ParserError => error
      raise NativeRuntimeEdgeAudit::AuditRejected,
        "invalid native method_missing contract DSL: #{error.message}"
    end

    # Bind the candidate to the exact in-process HostCodec audit Result,
    # compiler context, emitted WAT, reviewed source tree, native edge census,
    # and strict emitter boundary. A serialized report is never accepted as
    # authority. Even a complete candidate keeps the hook root and fallback
    # because producer closure and argument-flow coverage are still open.
    def project(audit_result:, generator:, snapshot:, emitted_wat: nil)
      result_class = NativeRuntimeEdgeAudit.const_get(:Result, false)
      unless audit_result.instance_of?(result_class)
        return unknown_projection('an in-process NativeRuntimeEdgeAudit::Result is required')
      end

      wat = emitted_wat || audit_result.emitted_wat
      unless audit_result.entry_contract == 'host_call_json_env' &&
          audit_result.validate_for_compiler_context(generator: generator,
            snapshot: snapshot, emitted_wat: wat) == true
        return unknown_projection('audit Result is not bound to this HostCodec compiler context')
      end

      source_check = source_pin_check(PROJECT_ROOT)
      inventory = report_inventory(audit_result.report,
        emitted_symbol_ids: audit_result.emitted_symbol_ids)
      emitter_boundary = RuntimeSourceLoaderBoundary.prove(generator: generator,
        runtime_edge_audit: audit_result)
      emitter_boundary_complete = emitter_boundary.is_a?(Hash) &&
        emitter_boundary['certified_source_loader_boundary'] == true &&
        emitter_boundary.dig('source_binding', 'complete') == true &&
        emitter_boundary.dig('loaded_emitter_methods', 'complete') == true

      unless source_check.fetch('complete') && inventory.fetch('complete') && emitter_boundary_complete
        return unknown_projection(
          'method_missing source, emitter boundary, or native lookup inventory is incomplete',
          source_pins: source_check,
          native_method_missing_lookup: inventory,
          emitter_boundary: emitter_boundary,
          unresolved: source_check.fetch('unmatched') + inventory.fetch('unmatched') +
            (emitter_boundary_complete ? [] : [{'reason' => 'reviewed_emitter_boundary_incomplete'}]))
      end

      deep_freeze({
        'version' => VERSION,
        'status' => 'SOURCE_BOUND_METHOD_MISSING_LOOKUP_INVENTORY_CANDIDATE',
        'compiler_context_validated' => true,
        'entry_contract' => 'host_call_json_env',
        'emitted_wat_sha256' => audit_result.wat_sha256,
        'source_pins_complete' => true,
        'source_pins' => source_check.fetch('bindings'),
        'source_callsite_inventory' => source_check.fetch('callsite_bindings'),
        'emitter_source_boundary_complete' => true,
        'emitter_source_boundary' => {
          'status' => emitter_boundary['status'],
          'certified_source_loader_boundary' => true,
          'source_binding_complete' => true,
          'loaded_emitter_methods_complete' => true,
          'wat_resource_tree_sha256' => emitter_boundary.dig('source_binding', 'wat_resource_tree_sha256'),
          'role' => 'strict HostCodec full-direct emitter/source prerequisite only; does not establish miss-producer closure'
        },
        'native_edge_coverage_complete' => true,
        'native_method_missing_lookup_inventory_complete' => true,
        'native_method_missing_lookup' => inventory.fetch('bindings').first,
        'native_method_missing_execution' => inventory.fetch('execution_binding'),
        'direct_missing_send_callsite_inventory_complete' => true,
        'execution_callsite_inventory_complete' => true,
        'failed_selector_prepend_contract_supported' => true,
        'native_hash_send_selector_domain' => dsl.fetch('native_hash_send_selector_domain'),
        'native_hash_send_implicit_miss_obligations' => dsl.fetch('native_hash_send_implicit_miss_obligations'),
        'producer_inventory' => dsl.fetch('producer_inventory'),
        'producer_coverage_complete' => false,
        'argument_flow_coverage_complete' => false,
        'unresolved_producer_obligations' => dsl.fetch('unresolved_producer_obligations'),
        'failed_selector_argument_rule' => dsl.fetch('failed_selector_argument_rule'),
        'fallback_required' => true,
        'method_missing_root_skip_authorized' => false,
        'selection_authorized' => false,
        'retention_authorized' => false,
        'boundary' => dsl.fetch('boundary').merge(
          'native_method_missing_lookup_inventory_complete' => true,
          'direct_missing_send_callsite_inventory_complete' => true,
          'execution_callsite_inventory_complete' => true,
          'failed_selector_prepend_contract_supported' => true,
          'producer_coverage_complete' => false,
          'runtime_producer_closure' => 'not established by this projection',
          'remaining_action' => 'SelectorExecutionClosure must bind every failed-selector producer and every explicit or indirect method_missing entry before omitting the unconditional hook root')
      })
    rescue StandardError, SystemStackError => error
      unknown_projection("method_missing projection failed closed: #{error.class}")
    end

    # Verify source hashes and the complete `lib/**/*.wat` path set. The full
    # WAT set is pinned so a newly added native callsite cannot silently escape
    # this reviewed boundary.
    def source_pin_check(root = PROJECT_ROOT)
      pins = dsl.fetch('source_pins')
      root_path = File.expand_path(root)
      pinned_wat_paths = pins.filter_map do |pin|
        relative = pin['path']
        relative if relative.is_a?(String) && relative.match?(/\Alib\/.*\.wat\z/)
      end.sort
      current_wat_paths = Dir.glob(File.join(root_path, 'lib/**/*.wat')).map do |path|
        path.delete_prefix(root_path + File::SEPARATOR)
      end.sort
      unmatched = []
      if pinned_wat_paths != current_wat_paths
        unmatched << {'reason' => 'wat_source_inventory_mismatch',
          'missing_pins' => current_wat_paths - pinned_wat_paths,
          'missing_sources' => pinned_wat_paths - current_wat_paths}
      end

      bindings = []
      pins.each do |pin|
        relative = pin.fetch('path')
        path = File.expand_path(relative, root_path)
        unless path.start_with?(root_path + File::SEPARATOR) && File.file?(path)
          unmatched << {'path' => relative, 'reason' => 'missing_or_outside_source_root'}
          next
        end
        actual = Digest::SHA256.file(path).hexdigest
        if actual == pin.fetch('sha256')
          bindings << pin.merge('actual_sha256' => actual)
        else
          unmatched << {'path' => relative, 'reason' => 'semantic_source_sha256_mismatch',
            'expected_sha256' => pin.fetch('sha256'), 'actual_sha256' => actual}
        end
      end
      callsites = source_callsite_check(root_path)
      unmatched.concat(callsites.fetch('unmatched'))
      {'complete' => unmatched.empty? && bindings.length == pins.length && callsites.fetch('complete'),
        'bindings' => bindings, 'callsite_bindings' => callsites.fetch('bindings'),
        'unmatched' => unmatched}
    rescue KeyError, TypeError, SystemCallError
      {'complete' => false, 'bindings' => [],
        'unmatched' => [{'reason' => 'source_pin_check_failed'}]}
    end
    private_class_method :source_pin_check

    # Count the reviewed direct calls within their named function bodies. This
    # is a source inventory only; the authenticated WAT audit and producer
    # closure remain separate requirements.
    def source_callsite_check(root_path)
      bindings = []
      unmatched = []
      dsl.fetch('source_callsite_inventory').each do |row|
        source = File.expand_path(row.fetch('source'), root_path)
        unless source.start_with?(root_path + File::SEPARATOR) && File.file?(source)
          unmatched << {'id' => row['id'], 'reason' => 'missing_callsite_source'}
          next
        end
        paths=[source]+Array(row['additional_sources']).map { |relative| File.expand_path(relative,root_path) }
        raise ArgumentError,'callsite source outside reviewed root' unless paths.all? { |path| path.start_with?(root_path+File::SEPARATOR) && File.file?(path) }
        contents = paths.map { |path| File.binread(path) }.join("\n")
        haystack = row['owner'] ? wat_function_body(contents, row.fetch('owner')) : contents
        unless haystack
          unmatched << {'id' => row['id'], 'reason' => 'missing_callsite_owner_function'}
          next
        end
        targets = row['targets'] || [row['target']]
        counts = targets.to_h do |target|
          [target, call_count(haystack, target)]
        end
        expected = row.fetch('source_sites')
        unless counts.values.all? { |count| count == expected }
          unmatched << {'id' => row['id'], 'reason' => 'reviewed_callsite_count_mismatch',
            'expected' => expected, 'actual' => counts}
        end
        missing_fragments = Array(row['required_fragments']).reject do |fragment|
          haystack.include?(fragment)
        end
        unless missing_fragments.empty?
          unmatched << {'id' => row['id'], 'reason' => 'reviewed_source_semantic_fragment_mismatch',
            'missing_fragments' => missing_fragments}
        end
        global_counts = Array(row['global_call_targets']).to_h do |global_target|
          target = global_target.fetch('target')
          actual = Dir.glob(File.join(root_path, 'lib/**/*.{rb,wat}')).sum do |path|
            call_count(File.binread(path), target)
          end
          [target, {'expected' => global_target.fetch('expected'), 'actual' => actual}]
        end
        global_counts.each do |target, counts_for_target|
          next if counts_for_target['actual'] == counts_for_target['expected']
          unmatched << {'id' => row['id'], 'reason' => 'reviewed_global_callsite_count_mismatch',
            'target' => target, **counts_for_target}
        end
        bindings << row.merge('actual_call_counts' => counts,
          'semantic_fragments_complete' => missing_fragments.empty?,
          'missing_semantic_fragments' => missing_fragments,
          'global_call_counts' => global_counts)
      end

      dsl.fetch('execution_callsite_inventory').each do |row|
        source = File.expand_path(row.fetch('source'), root_path)
        unless source.start_with?(root_path + File::SEPARATOR) && File.file?(source)
          unmatched << {'owner' => row['owner'], 'reason' => 'missing_execution_callsite_source'}
          next
        end
        paths=[source]+Array(row['additional_sources']).map { |relative| File.expand_path(relative,root_path) }
        raise ArgumentError,'callsite source outside reviewed root' unless paths.all? { |path| path.start_with?(root_path+File::SEPARATOR) && File.file?(path) }
        contents = paths.map { |path| File.binread(path) }.join("\n")
        haystack = row['source'].end_with?('.wat') ? wat_function_body(contents, row.fetch('owner')) : contents
        unless haystack
          unmatched << {'owner' => row['owner'], 'reason' => 'missing_execution_callsite_owner_function'}
          next
        end
        count = call_count(haystack, '$vm_object_exec_method')
        if count != row.fetch('count')
          unmatched << {'owner' => row['owner'], 'reason' => 'reviewed_execution_callsite_count_mismatch',
            'expected' => row.fetch('count'), 'actual' => count}
        end
        missing_fragments = Array(row['required_fragments']).reject do |fragment|
          haystack.include?(fragment)
        end
        unless missing_fragments.empty?
          unmatched << {'owner' => row['owner'], 'reason' => 'reviewed_execution_semantic_fragment_mismatch',
            'missing_fragments' => missing_fragments}
        end
        global_counts = Array(row['global_call_targets']).to_h do |global_target|
          target = global_target.fetch('target')
          actual = Dir.glob(File.join(root_path, 'lib/**/*.{rb,wat}')).sum do |path|
            call_count(File.binread(path), target)
          end
          [target, {'expected' => global_target.fetch('expected'), 'actual' => actual}]
        end
        global_counts.each do |target, counts_for_target|
          next if counts_for_target['actual'] == counts_for_target['expected']
          unmatched << {'owner' => row['owner'], 'reason' => 'reviewed_global_execution_callsite_count_mismatch',
            'target' => target, **counts_for_target}
        end
        bindings << row.merge('actual_call_count' => count,
          'semantic_fragments_complete' => missing_fragments.empty?,
          'missing_semantic_fragments' => missing_fragments,
          'global_call_counts' => global_counts)
      end

      {'complete' => unmatched.empty? && bindings.length ==
        dsl.fetch('source_callsite_inventory').length + dsl.fetch('execution_callsite_inventory').length,
        'bindings' => bindings, 'unmatched' => unmatched}
    rescue KeyError, TypeError, SystemCallError
      {'complete' => false, 'bindings' => [],
        'unmatched' => [{'reason' => 'source_callsite_check_failed'}]}
    end
    private_class_method :source_callsite_check

    def wat_function_body(contents, owner)
      start = contents.index("(func #{owner} ")
      return nil unless start
      finish = contents.index("\n(func ", start + 1) || contents.length
      contents[start...finish]
    end
    private_class_method :wat_function_body

    def call_count(contents, target)
      # Native source is a byte-identified build input. Scan bytes, not the
      # process locale's external encoding (which may be US-ASCII).
      contents = contents.b
      wat_count=contents.scan(Regexp.new("\\(call\\s+#{Regexp.escape(target)}(?=[\\s)])")).length
      # Typed Ruby producers use call('helper', ...); count the real construction
      # sites as well as retained legacy WAT. The emitted edge audit is separate.
      name=Regexp.escape(target.delete_prefix('$'))
      typed_count=contents.scan(Regexp.new("(?<![a-zA-Z0-9_])call\\(\\s*['\"]#{name}['\"](?=\\s*[,\\)])")).length
      wat_count+typed_count
    end
    private_class_method :call_count

    # The native audit currently exposes one finite row for this selector. It
    # is lookup metadata only; it is deliberately not treated as an execution
    # root or as evidence that all calls to the hook have been bounded.
    def report_inventory(report, emitted_symbol_ids:)
      unless report.is_a?(Hash) && report['native_edges'].is_a?(Array) &&
          report['native_function_sha256'].is_a?(Hash) && report['coverage'].is_a?(Hash) &&
          report['selector_supersets'].is_a?(Hash) && emitted_symbol_ids.is_a?(Hash)
        return incomplete_inventory('native edge report or emitted symbols are malformed')
      end

      selector_id = emitted_symbol_ids[SELECTOR]
      unless selector_id.is_a?(Integer) && selector_id >= 0
        return incomplete_inventory('emitted method_missing symbol ID is unavailable')
      end

      rows = report.fetch('native_edges')
      lookup_rows = rows.select do |row|
        next false unless row.is_a?(Hash)
        names = row['selector_superset_names']
        ids = row['selector_superset_ids']
        Array(names).include?(SELECTOR) || Array(ids).include?(selector_id) ||
          Array(row['unresolved_symbol_ids']).include?(selector_id)
      end

      expected_expression = "(i32.const #{selector_id})"
      unmatched = []
      unless lookup_rows.length == 1
        unmatched << {'reason' => 'native_method_missing_row_count_mismatch',
          'expected' => 1, 'actual' => lookup_rows.length}
      end

      # Keep the executable hook edge separate from the metadata lookup row.
      # This edge still requires all matching hook IREPs unless a separate
      # producer-bound activation proof narrows its target set.
      execution_group = dsl.fetch('native_method_missing_execution')
      execution_rows = rows.select do |row|
        row.is_a?(Hash) && row['owner'] == execution_group['owner'] &&
          row['callee'] == execution_group['callee']
      end
      execution_binding = nil
      unless execution_rows.length == execution_group.fetch('expected_row_count')
        unmatched << {'reason' => 'native_method_missing_execution_row_count_mismatch',
          'expected' => execution_group.fetch('expected_row_count'),
          'actual' => execution_rows.length}
      end
      execution_rows.each do |row|
        exact = %w[owner callee classification subtype selector_role retention_rule].all? do |field|
          row[field] == execution_group[field]
        end
        unless exact
          unmatched << {'site_id' => row['site_id'],
            'reason' => 'native_method_missing_execution_row_mismatch'}
          next
        end
        unless valid_digest?(row['site_id'])
          unmatched << {'site_id' => row['site_id'],
            'reason' => 'native_method_missing_execution_site_id_malformed'}
        end
        owner_hash = report.fetch('native_function_sha256')[execution_group.fetch('owner')]
        unless valid_digest?(owner_hash) && row['owner_function_sha256'] == owner_hash
          unmatched << {'site_id' => row['site_id'],
            'reason' => 'native_method_missing_execution_owner_function_unbound'}
        end
        execution_binding = execution_group.slice('id', 'owner', 'callee',
          'classification', 'subtype', 'selector_role', 'retention_rule').merge(
            'site_id' => row['site_id'],
            'owner_function_sha256' => row['owner_function_sha256'])
      end

      bindings = []
      lookup_rows.each do |row|
        expected = dsl.fetch('native_method_missing_lookup')
        exact = %w[owner callee classification selector_role retention_rule].all? do |field|
          row[field] == expected[field]
        end && row['selector_superset_names'] == [SELECTOR] &&
          row['selector_superset_ids'] == [selector_id] &&
          row['selector_expression'] == expected_expression &&
          row['unresolved_symbol_ids'] == []
        unless exact
          unmatched << {'site_id' => row['site_id'],
            'reason' => 'native_method_missing_lookup_row_mismatch'}
          next
        end

        site_id = row['site_id']
        unless valid_digest?(site_id)
          unmatched << {'site_id' => site_id,
            'reason' => 'native_method_missing_site_id_malformed'}
        end
        owner_hash = report.fetch('native_function_sha256')[expected.fetch('owner')]
        unless valid_digest?(owner_hash) && row['owner_function_sha256'] == owner_hash
          unmatched << {'site_id' => site_id,
            'reason' => 'native_method_missing_owner_function_unbound'}
        end
        bindings << expected.slice('id', 'selector', 'owner', 'callee',
          'classification', 'selector_role', 'retention_rule').merge(
            'site_id' => site_id,
            'selector_expression' => row['selector_expression'],
            'selector_superset_names' => row['selector_superset_names'],
            'owner_function_sha256' => row['owner_function_sha256'])
      end

      aggregate = report.fetch('selector_supersets')
      finite_ids = aggregate['finite_symbol_ids']
      finite_names = aggregate['finite_names']
      aggregate_rows = aggregate['per_callsite']
      aggregate_lookup_rows = if aggregate_rows.is_a?(Array)
        aggregate_rows.select do |row|
          row.is_a?(Hash) && (Array(row['selector_superset_names']).include?(SELECTOR) ||
            Array(row['selector_superset_ids']).include?(selector_id))
        end
      else
        []
      end
      aggregate_fields_match = %w[site_id owner callee classification selector_role selector_expression
        selector_superset_ids selector_superset_names retention_rule].all? do |field|
        aggregate_lookup_rows.first && aggregate_lookup_rows.first[field] == lookup_rows.first&.[](field)
      end
      unless finite_ids.is_a?(Array) && finite_ids.include?(selector_id) &&
          finite_names.is_a?(Array) && finite_names.include?(SELECTOR) &&
          aggregate_lookup_rows.length == 1 && lookup_rows.length == 1 && aggregate_fields_match
        unmatched << {'reason' => 'native_method_missing_selector_aggregate_mismatch'}
      end

      coverage = report.fetch('coverage')
      indirect = report['native_indirect_edges']
      unsupported = report['unsupported_call_syntax_sites']
      coverage_ok = coverage['native_runtime_edge_coverage_complete'] == true &&
        REQUIRED_COVERAGE_FIELDS.all? { |field| coverage[field] == 0 } &&
        unsupported == [] && indirect.is_a?(Array) && indirect.none? do |row|
          row.is_a?(Hash) && row['classification'] == 'unclassified_all_irep_retention'
        end
      unmatched << {'reason' => 'native_runtime_edge_coverage_incomplete'} unless coverage_ok
      site_ids = lookup_rows.map { |row| row['site_id'] }
      all_site_ids = site_ids + execution_rows.map { |row| row['site_id'] }
      if all_site_ids.any? { |id| !valid_digest?(id) } || all_site_ids.uniq.length != all_site_ids.length
        unmatched << {'reason' => 'native_method_missing_site_ids_malformed_or_duplicated'}
      end

      {'complete' => unmatched.empty? && bindings.length == 1 &&
        execution_binding.is_a?(Hash) && aggregate_lookup_rows.length == 1,
        'expected_row_count' => 1,
        'actual_row_count' => lookup_rows.length,
        'bindings' => bindings,
        'execution_binding' => execution_binding,
        'unmatched' => unmatched}
    rescue KeyError, TypeError, NoMethodError
      incomplete_inventory('native method_missing row validation failed')
    end
    private_class_method :report_inventory

    def validate_dsl!(value)
      unless value.is_a?(Hash) && value['schema'] == VERSION && value['version'] == VERSION &&
          value['source_pins'].is_a?(Array) && value['native_method_missing_lookup'].is_a?(Hash) &&
          value['source_callsite_inventory'].is_a?(Array) &&
          value['execution_callsite_inventory'].is_a?(Array) &&
          value['producer_inventory'].is_a?(Array) &&
          value['unresolved_producer_obligations'].is_a?(Array) &&
          value['failed_selector_argument_rule'].is_a?(Hash) && value['boundary'].is_a?(Hash)
        raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing contract DSL schema is malformed'
      end
      paths = value.fetch('source_pins').map do |pin|
        unless pin.is_a?(Hash) && pin['path'].is_a?(String) && valid_digest?(pin['sha256']) &&
            pin['role'].is_a?(String)
          raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing semantic source pin is malformed'
        end
        pin.fetch('path')
      end
      raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing source pins contain duplicate paths' unless paths.uniq.length == paths.length
      groups = value.fetch('native_method_missing_lookup')
      expected = {
        'id' => 'method_missing_metadata_lookup', 'selector' => SELECTOR,
        'owner' => '$vm_object_missing_send', 'callee' => '$vm_lookup',
        'classification' => 'metadata_only_lookup', 'selector_role' => 'metadata_observation',
        'retention_rule' => 'preserve_lookup_and_method_metadata', 'expected_row_count' => 1
      }
      raise NativeRuntimeEdgeAudit::AuditRejected, 'native method_missing lookup group is not reviewed' unless groups == expected
      expected_execution = {
        'id' => 'method_missing_hook_execution', 'owner' => '$vm_object_missing_send',
        'callee' => '$vm_object_exec_method', 'classification' => 'direct_irep_reentry',
        'subtype' => 'method_irep_execution', 'selector_role' => 'irep_execution',
        'retention_rule' => 'retain the target execution root, its saved Closure/Method/fixed-helper/child/autoload provenance, and all unresolved IREP targets',
        'expected_row_count' => 1
      }
      unless value['native_method_missing_execution'] == expected_execution
        raise NativeRuntimeEdgeAudit::AuditRejected, 'native method_missing execution group is not reviewed'
      end
      producer_ids = value.fetch('producer_inventory').map do |producer|
        unless producer.is_a?(Hash) && producer['id'].is_a?(String) &&
            producer['path'].is_a?(String) && producer['coverage'].is_a?(String) &&
            (producer['closure_family'].nil? || producer['closure_family'].is_a?(String)) &&
            producer['closure_family_status'].is_a?(String)
          raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing producer inventory is malformed'
        end
        producer.fetch('id')
      end
      raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing producer IDs are duplicated' unless producer_ids.uniq.length == producer_ids.length
      hash_domain = {
        'id' => 'native_hash_send_finite_selector_domain',
        'caller' => '$vm_send',
        'callee' => '$vm_native_hash_send',
        'selector_guard' => 'Hash-kind literal selector guard in generated vm_send',
        'selector_names' => %w[each each_pair each_key each_value keys values to_proc [] []=],
        'forwarded_name' => 'same incoming $name',
        'forwarded_argv' => 'same incoming $argv and $argc',
        'forwarded_parent_and_block' => 'same incoming $parent and $block',
        'implicit_miss_rule' => 'for conservative may-call retention, each guarded selector contributes Symbol(selector) at method_missing argv[0]',
        'reachability_pruning_applied' => false,
        'joined_domain' => 'vm_send finite-selector census; no separate native producer family'
      }
      unless value['native_hash_send_selector_domain'] == hash_domain
        raise NativeRuntimeEdgeAudit::AuditRejected, 'native Hash send selector-domain binding is not reviewed'
      end
      hash_obligations = hash_domain.fetch('selector_names').map do |name|
        {'producer' => 'native_hash_send', 'selector' => name,
          'failed_selector' => name, 'method_missing_argv0_symbol_name' => name,
          'status' => 'conservative_may_call_obligation'}
      end
      unless value['native_hash_send_implicit_miss_obligations'] == hash_obligations
        raise NativeRuntimeEdgeAudit::AuditRejected, 'native Hash send implicit-miss obligations are not reviewed'
      end
      source_callsite_ids = value.fetch('source_callsite_inventory').map do |row|
        unless row.is_a?(Hash) && row['id'].is_a?(String) && row['source'].is_a?(String) &&
            row['source_sites'].is_a?(Integer) && row['source_sites'].positive? &&
            (row['owner'].nil? || row['owner'].is_a?(String)) &&
            (row['target'].is_a?(String) || (row['targets'].is_a?(Array) && row['targets'].all? { |target| target.is_a?(String) })) &&
            (row['additional_sources'].nil? || (row['additional_sources'].is_a?(Array) && row['additional_sources'].all? { |path| path.is_a?(String) && path.start_with?('lib/') && value.fetch('source_pins').any? { |pin| pin['path']==path } })) &&
            (row['required_fragments'].nil? || (row['required_fragments'].is_a?(Array) && row['required_fragments'].all? { |fragment| fragment.is_a?(String) })) &&
            (row['global_call_targets'].nil? || (row['global_call_targets'].is_a?(Array) && row['global_call_targets'].all? { |target|
              target.is_a?(Hash) && target['target'].is_a?(String) && target['expected'].is_a?(Integer) && target['expected'] >= 0
            }))
          raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing direct callsite inventory is malformed'
        end
        row.fetch('id')
      end
      raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing source callsite IDs are duplicated' unless
        source_callsite_ids.uniq.length == source_callsite_ids.length
      execution_callsite_ids = value.fetch('execution_callsite_inventory').map do |row|
        unless row.is_a?(Hash) && row['owner'].is_a?(String) && row['source'].is_a?(String) &&
            row['count'].is_a?(Integer) && row['count'].positive? && row['role'].is_a?(String) &&
            (row['additional_sources'].nil? || (row['additional_sources'].is_a?(Array) && row['additional_sources'].all? { |path| path.is_a?(String) && path.start_with?('lib/') && value.fetch('source_pins').any? { |pin| pin['path']==path } })) &&
            (row['required_fragments'].nil? || (row['required_fragments'].is_a?(Array) && row['required_fragments'].all? { |fragment| fragment.is_a?(String) })) &&
            (row['global_call_targets'].nil? || (row['global_call_targets'].is_a?(Array) && row['global_call_targets'].all? { |target|
              target.is_a?(Hash) && target['target'].is_a?(String) && target['expected'].is_a?(Integer) && target['expected'] >= 0
            }))
          raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing execution callsite inventory is malformed'
        end
        row.fetch('owner')
      end
      raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing execution owners are duplicated' unless
        execution_callsite_ids.uniq.length == execution_callsite_ids.length
      obligations = value.fetch('unresolved_producer_obligations')
      raise NativeRuntimeEdgeAudit::AuditRejected, 'method_missing obligations are malformed' unless
        obligations.all? { |row| row.is_a?(Hash) && row['id'].is_a?(String) && row['requirement'].is_a?(String) }
      rule = value.fetch('failed_selector_argument_rule')
      raise NativeRuntimeEdgeAudit::AuditRejected, 'failed-selector argument rule is malformed' unless
        rule['implicit_miss'] == 'prepend the actual failed selector as a Symbol to method_missing argv[0]' &&
        rule['explicit_method_missing'] == 'ordinary explicit dispatch; argv[0] is the caller supplied first argument' &&
        rule['unknown_or_unbounded'] == 'TOP; keep the generic hook root and all candidate mappings'
      true
    end
    private_class_method :validate_dsl!

    def incomplete_inventory(reason)
      {'complete' => false, 'expected_row_count' => 1,
        'actual_row_count' => 0, 'bindings' => [],
        'execution_binding' => nil,
        'unmatched' => [{'reason' => reason}]}
    end
    private_class_method :incomplete_inventory

    def unknown_projection(reason, source_pins: nil, native_method_missing_lookup: nil,
                           emitter_boundary: nil, unresolved: [])
      deep_freeze({
        'version' => VERSION,
        'status' => 'UNKNOWN_METHOD_MISSING_LOOKUP_INVENTORY',
        'reason' => reason,
        'source_pins' => source_pins,
        'native_method_missing_lookup' => native_method_missing_lookup,
        'emitter_source_boundary' => emitter_boundary,
        'unresolved' => unresolved,
        'native_method_missing_lookup_inventory_complete' => false,
        'direct_missing_send_callsite_inventory_complete' => false,
        'execution_callsite_inventory_complete' => false,
        'failed_selector_prepend_contract_supported' => false,
        'producer_coverage_complete' => false,
        'argument_flow_coverage_complete' => false,
        'fallback_required' => true,
        'method_missing_root_skip_authorized' => false,
        'selection_authorized' => false,
        'retention_authorized' => false
      })
    end
    private_class_method :unknown_projection

    def valid_digest?(value)
      value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
    end
    private_class_method :valid_digest?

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
