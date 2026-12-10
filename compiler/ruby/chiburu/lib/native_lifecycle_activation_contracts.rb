# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'native_runtime_edge_audit'
require_relative 'runtime_source_loader_boundary'

module ChiburuPrototype
  # Source-bound inventory for deferred native constructor obligations.
  # This module binds generic lifecycle edge groups to one exact compiler
  # Result. It does not prove producer execution, receiver flow, lookup
  # winners, callback closure, or retention authority.
  module NativeLifecycleActivationContracts
    VERSION = 'native-lifecycle-activation-contracts-v1'.freeze
    DSL_PATH = File.join(__dir__, 'native_lifecycle_activation_contracts.json').freeze
    PROJECT_ROOT = File.expand_path('..', __dir__).freeze
    LIFECYCLE_SELECTORS = %w[initialize inherited].freeze
    KNOWN_ACTIVATION_PRODUCER_KINDS = %w[
      direct_static_send unbounded_selector_route class_instruction
      native_finite_selector_new native_finite_selector_exception
      native_alias_to_new native_alias_to_exception saved_native_method_new
      saved_native_method_exception
    ].freeze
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
        "invalid native lifecycle activation contract DSL: #{error.message}"
    end

    # Requires the actual immutable audit Result for this generator, snapshot,
    # emitted WAT, source tree, and environment. Serialized reports and
    # caller-provided authority flags cannot produce a bound projection.
    def project(audit_result:, generator:, snapshot:, emitted_wat: nil)
      result_class = NativeRuntimeEdgeAudit.const_get(:Result, false)
      unless audit_result.instance_of?(result_class)
        return unknown_projection('an in-process NativeRuntimeEdgeAudit::Result is required')
      end

      wat = emitted_wat || audit_result.emitted_wat
      unless audit_result.validate_for_compiler_context(generator: generator,
          snapshot: snapshot, emitted_wat: wat) == true
        return unknown_projection('native audit Result is not bound to this compiler context')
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
        return unknown_projection('lifecycle source, emitter boundary, or native edge inventory is incomplete',
          source_pins: source_check, native_inventory: inventory,
          emitter_boundary: emitter_boundary,
          unresolved: source_check.fetch('unmatched') + inventory.fetch('unmatched') +
            (emitter_boundary_complete ? [] : [{'reason'=>'reviewed_emitter_boundary_incomplete'}]))
      end

      deep_freeze({
        'version' => VERSION,
        'status' => 'SOURCE_BOUND_LIFECYCLE_INVENTORY_CANDIDATE',
        'compiler_context_validated' => true,
        'source_pins_complete' => true,
        'emitter_source_boundary_complete' => true,
        'emitter_source_boundary' => {
          'status' => emitter_boundary['status'],
          'certified_source_loader_boundary' => true,
          'source_binding_complete' => true,
          'loaded_emitter_methods_complete' => true,
          'wat_resource_tree_sha256' => emitter_boundary.dig('source_binding', 'wat_resource_tree_sha256'),
          'role' => 'source and loaded-emitter authentication prerequisite only; does not establish lifecycle producer coverage or authorize selection'
        },
        'native_edge_inventory_complete' => true,
        'activation_coverage_complete' => false,
        'fallback_required' => true,
        'selection_authorized' => false,
        'retention_authorized' => false,
        'explicit_ruby_initialize_preserved' => true,
        'source_pins' => source_check.fetch('bindings'),
        'native_lifecycle_edges' => inventory.fetch('bindings'),
        'producer_inventory' => dsl.fetch('producer_inventory'),
        'boundary' => dsl.fetch('boundary').merge(
          'runtime_producer_closure' => 'not established by this projection',
          'remaining_action' => 'SelectorExecutionClosure must independently close every producer and consumer before changing fallback retention')
      })
    rescue StandardError, SystemStackError => error
      unknown_projection("lifecycle projection failed closed: #{error.class}")
    end

    # Normalize closure-produced events for reporting only. Event rows are
    # observations from a candidate analysis, not proof that every constructor
    # route was found. This helper intentionally has no success state that can
    # authorize selector narrowing or retention changes.
    def project_activation_events(inventory:, events:)
      inventory_valid = activation_inventory_candidate?(inventory)
      unless events.is_a?(Array)
        return unknown_activation_events(inventory,
          reason: 'activation events must be an array')
      end

      counts = {
        'events' => events.length,
        'malformed_events' => 0,
        'unresolved_events' => 0,
        'unknown_producer_kinds' => 0,
        'by_selector' => Hash.new(0),
        'by_producer_kind' => Hash.new(0),
        'by_event_status' => Hash.new(0),
        'by_argument_count' => Hash.new(0),
        'activated_mappings' => {'initialize' => 0, 'inherited' => 0}
      }

      events.each do |event|
        normalized = normalize_activation_event(event)
        unless normalized
          counts['malformed_events'] += 1
          counts['unresolved_events'] += 1
          next
        end

        counts['by_selector'][normalized.fetch('selector')] += 1
        counts['by_producer_kind'][normalized.fetch('producer_kind')] += 1
        counts['by_event_status'][normalized.fetch('status')] += 1
        counts['by_argument_count'][normalized.fetch('argument_count')&.to_s || 'unknown'] += 1
        counts['unknown_producer_kinds'] += 1 unless
          KNOWN_ACTIVATION_PRODUCER_KINDS.include?(normalized.fetch('producer_kind'))
        counts['unresolved_events'] += 1 if normalized.fetch('unresolved')
        normalized.fetch('activated_mappings').each do |selector, count|
          counts['activated_mappings'][selector] += count
        end
      end

      counts['by_selector'] = counts['by_selector'].sort.to_h
      counts['by_producer_kind'] = counts['by_producer_kind'].sort.to_h
      counts['by_event_status'] = counts['by_event_status'].sort.to_h
      counts['by_argument_count'] = counts['by_argument_count'].sort.to_h
      valid = inventory_valid && counts['malformed_events'].zero?
      deep_freeze({
        'version' => VERSION,
        'status' => valid ? 'LIFECYCLE_ACTIVATION_EVENTS_CANDIDATE_ONLY' :
          'UNKNOWN_LIFECYCLE_ACTIVATION_EVENTS',
        'reason' => if valid
          'normalized counts only; producer coverage and retention authority remain unproven'
        elsif !inventory_valid
          'source-bound lifecycle inventory is missing or malformed'
        else
          'one or more activation event rows are malformed'
        end,
        'inventory_candidate' => inventory_valid,
        'inventory_status' => inventory.is_a?(Hash) ? inventory['status'] : nil,
        'counts' => counts,
        'activation_coverage_complete' => false,
        'fallback_required' => true,
        'selection_authorized' => false,
        'retention_authorized' => false,
        'explicit_ruby_initialize_preserved' => true
      })
    rescue StandardError, SystemStackError => error
      unknown_activation_events(inventory,
        reason: "activation event normalization failed closed: #{error.class}")
    end

    # Checks semantic source pins against the checked-out compiler tree. This
    # diagnostic cannot authorize a retention change.
    def source_pin_check(root = PROJECT_ROOT)
      pins = dsl.fetch('source_pins')
      bindings = []
      unmatched = []
      root_path = File.expand_path(root)
      pinned_wat_paths = pins.filter_map do |pin|
        relative = pin['path']
        relative if relative.is_a?(String) && relative.match?(/\Alib\/.*\.wat\z/)
      end.sort
      current_wat_paths = Dir.glob(File.join(root_path, 'lib/**/*.wat')).map do |path|
        path.delete_prefix(root_path + File::SEPARATOR)
      end.sort
      if pinned_wat_paths != current_wat_paths
        unmatched << {'reason' => 'wat_source_inventory_mismatch',
          'missing_pins' => current_wat_paths - pinned_wat_paths,
          'missing_sources' => pinned_wat_paths - current_wat_paths}
      end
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
      {'complete' => unmatched.empty? && bindings.length == pins.length,
        'bindings' => bindings, 'unmatched' => unmatched}
    rescue KeyError, TypeError, SystemCallError
      {'complete' => false, 'bindings' => [],
        'unmatched' => [{'reason' => 'source_pin_check_failed'}]}
    end
    private_class_method :source_pin_check

    # Group declarations are generic across emissions. Selector expressions
    # derive from the current Result's emitted symbol IDs; site IDs are accepted
    # only as unique SHA-256 digests from that Result; owner function digests
    # must match its current native_function_sha256 table.
    def report_inventory(report, emitted_symbol_ids:)
      unless report.is_a?(Hash) && report['native_edges'].is_a?(Array) &&
          report['native_function_sha256'].is_a?(Hash) && report['coverage'].is_a?(Hash) &&
          emitted_symbol_ids.is_a?(Hash)
        return incomplete_inventory('native edge report or emitted symbols are malformed')
      end

      groups = dsl.fetch('native_lifecycle_edge_groups')
      selector_ids = {}
      groups.map { |group| group.fetch('selector') }.uniq.each do |selector|
        id = emitted_symbol_ids[selector]
        unless id.is_a?(Integer) && id >= 0
          return incomplete_inventory("emitted symbol ID for #{selector} is unavailable")
        end
        selector_ids[selector] = id
      end
      expected_expressions = selector_ids.transform_values { |id| "(i32.const #{id})" }
      rows = report.fetch('native_edges')
      lifecycle_rows = rows.select do |row|
        row.is_a?(Hash) && Array(row['selector_superset_names']).any? do |name|
          LIFECYCLE_SELECTORS.include?(name)
        end
      end
      unmatched = []
      site_ids = lifecycle_rows.map { |row| row['site_id'] }
      unless site_ids.all? { |id| valid_digest?(id) } && site_ids.uniq.length == site_ids.length
        unmatched << {'reason' => 'native_lifecycle_site_ids_malformed_or_duplicated'}
      end

      assigned = Hash.new { |hash, key| hash[key] = [] }
      lifecycle_rows.each do |row|
        names = row['selector_superset_names']
        matches = groups.select do |group|
          names == [group.fetch('selector')] &&
            row['owner'] == group.fetch('owner') &&
            row['callee'] == group.fetch('callee') &&
            row['classification'] == group.fetch('classification') &&
            row['retention_rule'] == group.fetch('retention_rule')
        end
        unless matches.one?
          unmatched << {'site_id' => row['site_id'],
            'reason' => matches.empty? ? 'undeclared_or_mismatched_native_lifecycle_site' : 'ambiguous_native_lifecycle_site'}
          next
        end

        group = matches.first
        selector = group.fetch('selector')
        unless row['selector_expression'] == expected_expressions.fetch(selector)
          unmatched << {'site_id' => row['site_id'], 'reason' => 'native_lifecycle_selector_operand_mismatch'}
        end

        owner_hash = report.fetch('native_function_sha256')[group.fetch('owner')]
        unless valid_digest?(owner_hash) && row['owner_function_sha256'] == owner_hash
          unmatched << {'site_id' => row['site_id'], 'reason' => 'native_lifecycle_function_hash_unbound'}
        end
        assigned[group.fetch('id')] << row
      end

      groups.each do |group|
        actual_count = assigned[group.fetch('id')].length
        next if actual_count == group.fetch('expected_row_count')
        unmatched << {'group_id' => group.fetch('id'), 'reason' => 'native_lifecycle_group_count_mismatch',
          'expected' => group.fetch('expected_row_count'), 'actual' => actual_count}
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

      bindings = groups.flat_map do |group|
        assigned[group.fetch('id')].sort_by { |row| row.fetch('site_id').to_s }.map do |row|
          group.slice('id', 'family', 'selector', 'owner', 'callee', 'classification',
            'retention_rule').merge(
              'site_id' => row['site_id'],
              'selector_expression' => row['selector_expression'],
              'selector_superset_names' => row['selector_superset_names'],
              'owner_function_sha256' => row['owner_function_sha256'])
        end
      end
      expected_count = groups.sum { |group| group.fetch('expected_row_count') }
      {'complete' => unmatched.empty? && bindings.length == expected_count,
        'expected_row_count' => expected_count,
        'actual_row_count' => lifecycle_rows.length,
        'bindings' => bindings,
        'unmatched' => unmatched}
    rescue KeyError, TypeError, NoMethodError
      incomplete_inventory('native lifecycle row validation failed')
    end
    private_class_method :report_inventory

    def activation_inventory_candidate?(inventory)
      return false unless inventory.is_a?(Hash) &&
        inventory['status'] == 'SOURCE_BOUND_LIFECYCLE_INVENTORY_CANDIDATE' &&
        inventory['compiler_context_validated'] == true &&
        inventory['source_pins_complete'] == true &&
        inventory['emitter_source_boundary_complete'] == true &&
        inventory['native_edge_inventory_complete'] == true &&
        inventory['activation_coverage_complete'] == false &&
        inventory['fallback_required'] == true

      source_pins = inventory['source_pins']
      return false unless source_pins.is_a?(Array) && source_pins.length == dsl.fetch('source_pins').length
      expected_pins = dsl.fetch('source_pins').to_h { |pin| [pin.fetch('path'), pin.fetch('sha256')] }
      return false unless source_pins.all? do |pin|
        pin.is_a?(Hash) && expected_pins[pin['path']] == pin['sha256'] &&
          pin['actual_sha256'] == pin['sha256']
      end

      emitter_boundary = inventory['emitter_source_boundary']
      return false unless emitter_boundary.is_a?(Hash) &&
        emitter_boundary['certified_source_loader_boundary'] == true &&
        emitter_boundary['source_binding_complete'] == true &&
        emitter_boundary['loaded_emitter_methods_complete'] == true &&
        valid_digest?(emitter_boundary['wat_resource_tree_sha256']) &&
        emitter_boundary['role'].is_a?(String)

      bindings = inventory['native_lifecycle_edges']
      return false unless bindings.is_a?(Array) && bindings.length ==
        dsl.fetch('native_lifecycle_edge_groups').sum { |group| group.fetch('expected_row_count') }
      site_ids = bindings.map { |row| row.is_a?(Hash) ? row['site_id'] : nil }
      return false unless site_ids.all? { |id| valid_digest?(id) } && site_ids.uniq.length == site_ids.length

      assigned = Hash.new(0)
      bindings.all? do |row|
        next false unless row.is_a?(Hash)
        groups = dsl.fetch('native_lifecycle_edge_groups').select do |group|
          %w[id family selector owner callee classification retention_rule].all? do |field|
            row[field] == group[field]
          end
        end
        next false unless groups.one? && valid_digest?(row['owner_function_sha256']) &&
          row['selector_expression'].is_a?(String) &&
          row['selector_expression'].match?(/\A\(i32\.const [0-9]+\)\z/) &&
          row['selector_superset_names'] == [groups.first.fetch('selector')]
        assigned[groups.first.fetch('id')] += 1
        true
      end && dsl.fetch('native_lifecycle_edge_groups').all? do |group|
        assigned[group.fetch('id')] == group.fetch('expected_row_count')
      end
    rescue KeyError, TypeError, NoMethodError
      false
    end
    private_class_method :activation_inventory_candidate?

    def normalize_activation_event(event)
      return unless event.is_a?(Hash) && %w[new CLASS exception].include?(event['selector']) &&
        event['producer_kind'].is_a?(String) && !event['producer_kind'].empty? &&
        event['status'].is_a?(String) && valid_activation_site?(event['site'])

      reasons = event.key?('activation_reasons') ? event['activation_reasons'] : event['reasons']
      return if reasons && !(reasons.is_a?(Array) && reasons.all? { |reason| reason.is_a?(String) })
      return if event.key?('reason') && !event['reason'].is_a?(String)

      receiver = normalize_activation_fact(event['receiver_fact'])
      first_argument = normalize_activation_fact(event['first_argument_fact'])
      return unless receiver && first_argument
      argument_count = event['argument_count']
      return unless argument_count.nil? || (argument_count.is_a?(Integer) && argument_count >= 0)

      activated = event.fetch('activated_selectors', {})
      return unless activated.is_a?(Hash) &&
        (activated.keys - LIFECYCLE_SELECTORS).empty?
      return if event['selector'] == 'CLASS' && activated.key?('initialize') &&
        !activated['initialize'].empty?
      return if event['selector'] == 'exception' && activated.key?('inherited') &&
        !activated['inherited'].empty?

      activated_counts = {'initialize' => 0, 'inherited' => 0}
      activated.each do |selector, rows|
        return unless rows.is_a?(Array) && rows.all? { |row| valid_lifecycle_mapping_row?(row) }
        activated_counts[selector] = rows.uniq.length
      end

      producer_kind = event.fetch('producer_kind')
      status = event.fetch('status')
      class_new_default_parent = event['selector'] == 'new' &&
        receiver.fetch('classrefs').include?('Class') && argument_count == 0
      unresolved = status != 'producer_triggered_candidate_activation' ||
        !KNOWN_ACTIVATION_PRODUCER_KINDS.include?(producer_kind) ||
        event['selector'] == 'CLASS' || receiver.fetch('state') != 'exact_classrefs' ||
        (event['selector'] == 'new' && receiver.fetch('classrefs').include?('Class') &&
          !class_new_default_parent &&
          first_argument.fetch('state') != 'exact_classrefs')
      {'selector' => event.fetch('selector'), 'producer_kind' => producer_kind,
        'status' => status, 'argument_count' => argument_count,
        'activated_mappings' => activated_counts,
        'unresolved' => unresolved}
    rescue KeyError, TypeError, NoMethodError
      nil
    end
    private_class_method :normalize_activation_event

    def normalize_activation_fact(value)
      return {'state' => 'top', 'classrefs' => []} if value.nil?
      return unless value.is_a?(Hash)
      state = value['state']
      return unless %w[exact_classrefs definitely_not_classref top].include?(state)
      names = value['classrefs']
      if state == 'exact_classrefs'
        return unless names.is_a?(Array) && !names.empty? &&
          names.all? { |name| name.is_a?(String) && !name.empty? }
        names = names.uniq.sort
      elsif state == 'definitely_not_classref'
        return unless names.nil? || names == []
        names = []
      else
        return unless names.nil? || names == []
        names = []
      end
      if value.key?('excludes_class_constructor') &&
          ![true, false].include?(value['excludes_class_constructor'])
        return
      end
      {'state' => state, 'classrefs' => names}
    rescue NoMethodError
      nil
    end
    private_class_method :normalize_activation_fact

    def valid_activation_site?(site)
      return true if site.nil?
      site.is_a?(Hash) && site['irep'].is_a?(Integer) && site['irep'] >= 0 &&
        site['pc'].is_a?(Integer) && site['pc'] >= 0 &&
        site['op'].is_a?(String) && !site['op'].empty?
    end
    private_class_method :valid_activation_site?

    def valid_lifecycle_mapping_row?(row)
      row.is_a?(Array) && row.length == 3 && row[0].is_a?(String) &&
        row[1].is_a?(String) && row[2].is_a?(Integer) && row[2] >= 0
    end
    private_class_method :valid_lifecycle_mapping_row?

    def unknown_activation_events(inventory, reason:)
      deep_freeze({
        'version' => VERSION,
        'status' => 'UNKNOWN_LIFECYCLE_ACTIVATION_EVENTS',
        'reason' => reason,
        'inventory_candidate' => activation_inventory_candidate?(inventory),
        'inventory_status' => inventory.is_a?(Hash) ? inventory['status'] : nil,
        'counts' => {'events' => 0, 'malformed_events' => 0,
          'unresolved_events' => 0, 'unknown_producer_kinds' => 0,
          'by_selector' => {}, 'by_producer_kind' => {}, 'by_event_status' => {},
          'by_argument_count' => {},
          'activated_mappings' => {'initialize' => 0, 'inherited' => 0}},
        'activation_coverage_complete' => false,
        'fallback_required' => true,
        'selection_authorized' => false,
        'retention_authorized' => false,
        'explicit_ruby_initialize_preserved' => true
      })
    end
    private_class_method :unknown_activation_events

    def unknown_projection(reason, source_pins: nil, native_inventory: nil,
        emitter_boundary: nil, unresolved: [])
      deep_freeze({
        'version' => VERSION,
        'status' => 'UNKNOWN_LIFECYCLE_ACTIVATION_INVENTORY',
        'reason' => reason,
        'compiler_context_validated' => false,
        'source_pins_complete' => false,
        'emitter_source_boundary_complete' => false,
        'emitter_source_boundary' => emitter_boundary || {
          'certified_source_loader_boundary' => false,
          'role' => 'source and loaded-emitter authentication prerequisite only'
        },
        'native_edge_inventory_complete' => false,
        'activation_coverage_complete' => false,
        'fallback_required' => true,
        'selection_authorized' => false,
        'retention_authorized' => false,
        'explicit_ruby_initialize_preserved' => true,
        'source_pins' => source_pins || {'complete' => false, 'bindings' => [], 'unmatched' => []},
        'native_inventory' => native_inventory || {'complete' => false, 'bindings' => [], 'unmatched' => []},
        'unresolved' => unresolved
      })
    end
    private_class_method :unknown_projection

    def incomplete_inventory(reason)
      expected = dsl.fetch('native_lifecycle_edge_groups').sum do |group|
        group.fetch('expected_row_count')
      end
      {'complete' => false, 'expected_row_count' => expected,
        'actual_row_count' => 0, 'bindings' => [],
        'unmatched' => [{'reason' => reason}]}
    end
    private_class_method :incomplete_inventory

    def validate_dsl!(value)
      raise NativeRuntimeEdgeAudit::AuditRejected, 'lifecycle DSL must be an object' unless value.is_a?(Hash)
      raise NativeRuntimeEdgeAudit::AuditRejected, 'unexpected lifecycle DSL version' unless
        value['schema'] == VERSION && value['version'] == VERSION
      raise NativeRuntimeEdgeAudit::AuditRejected, 'source pins must be a nonempty array' unless
        value['source_pins'].is_a?(Array) && !value['source_pins'].empty?
      raise NativeRuntimeEdgeAudit::AuditRejected, 'lifecycle edge groups must be an array' unless
        value['native_lifecycle_edge_groups'].is_a?(Array) && !value['native_lifecycle_edge_groups'].empty?
      group_ids = value.fetch('native_lifecycle_edge_groups').map { |row| row['id'] }
      raise NativeRuntimeEdgeAudit::AuditRejected, 'lifecycle edge group IDs must be unique' unless
        group_ids.length == group_ids.uniq.length && group_ids.none?(&:nil?)
      families = value.fetch('native_lifecycle_edge_groups').map { |row| row['family'] }.uniq.sort
      raise NativeRuntimeEdgeAudit::AuditRejected, 'both initialize and inherited groups are required' unless
        families == %w[inherited initialize]
      groups_valid = value.fetch('native_lifecycle_edge_groups').all? do |row|
        row['selector'] == row['family'] && row['expected_row_count'].is_a?(Integer) &&
          row['expected_row_count'].positive? &&
          row.values_at('owner', 'callee', 'classification', 'retention_rule').all? { |field| field.is_a?(String) }
      end
      raise NativeRuntimeEdgeAudit::AuditRejected, 'lifecycle edge group declaration is malformed' unless groups_valid
      raise NativeRuntimeEdgeAudit::AuditRejected, 'producer inventory must be explicit' unless
        value['producer_inventory'].is_a?(Array) && !value['producer_inventory'].empty?
      raise NativeRuntimeEdgeAudit::AuditRejected, 'activation authority must remain disabled' unless
        value.dig('boundary', 'activation_coverage_complete') == false &&
          value.dig('boundary', 'selection_authorized') == false &&
          value.dig('boundary', 'retention_authorized') == false
      true
    rescue KeyError, NoMethodError
      raise NativeRuntimeEdgeAudit::AuditRejected, 'lifecycle DSL is incomplete'
    end
    private_class_method :validate_dsl!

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
