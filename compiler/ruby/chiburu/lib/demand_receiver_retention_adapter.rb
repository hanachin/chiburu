# frozen_string_literal: true
require 'digest'
require 'json'
require 'set'
require_relative '../source-loader/demand_receiver_query'

module ChiburuPrototype
  # Runs the bounded receiver query in-process against the exact normalized
  # snapshot passed by GenericGenerator. The result is useful as diagnostic
  # evidence only: the raw app_call export has no host-codec contract, and
  # this query does not seed every closure, method-value, or runtime helper.
  class DemandReceiverRetentionAdapter
    INPUT_CONTRACT = {'profile' => 'host_call_json_env'}.freeze
    DEFAULT_STEP_BUDGET = 20_000
    DEFAULT_MAX_DEPTH = 16

    # GenericReachability's legacy entry resolver only follows class/superclass
    # mappings. Retention evidence must start at the actual receiver lookup
    # winner, which may be a singleton method or a prepend/include winner.
    # Resolve this independently against the normalized snapshot and fail
    # closed on malformed lookup metadata or competing dispatch mechanisms.
    def self.audit_entry_lookup(snapshot, root_object_id, expected_entry: nil)
      errors = []
      objects = snapshot.fetch('objects', [])
      classes = snapshot.fetch('classes', {})
      methods = snapshot.fetch('methods', {})
      core_methods = snapshot.fetch('core_methods', {})
      records = snapshot.fetch('ireps', [])
      unless objects.is_a?(Array) && classes.is_a?(Hash) && methods.is_a?(Hash) &&
          core_methods.is_a?(Hash) && records.is_a?(Array)
        return {'valid' => false, 'resolved_entry' => nil,
          'errors' => ['snapshot lookup tables are malformed']}
      end

      roots = objects.select { |row| row.is_a?(Hash) && row['id'] == root_object_id }
      root = roots.one? ? roots.first : nil
      errors << 'root object id is missing or duplicated' unless root
      errors << 'root object differs from normalized root_app_id' unless snapshot['root_app_id'] == root_object_id
      errors << 'root object is not a saved Instance' unless root && root['kind'] == 'Instance'
      errors << 'root class name is malformed' unless root && root['class'].is_a?(String)
      object_ids = objects.filter_map { |row| row['id'] if row.is_a?(Hash) }
      errors << 'object IDs are missing, malformed, or duplicated' unless
        objects.all? { |row| row.is_a?(Hash) && row['id'].is_a?(Integer) } && object_ids.uniq.length == object_ids.length
      return {'valid' => false, 'resolved_entry' => nil,
        'errors' => errors} unless errors.empty?

      class_id_rows = Hash.new { |hash, key| hash[key] = [] }
      classes.each do |name, row|
        unless name.is_a?(String) && row.is_a?(Hash) && row['id'].is_a?(Integer)
          errors << "class metadata is malformed for #{name.inspect}"
          next
        end
        class_id_rows[row['id']] << name
      end
      class_id_rows.each do |id, names|
        errors << "duplicate class metadata id #{id}" unless names.one?
      end
      ireps_by_id = records.group_by { |row| row.is_a?(Hash) ? row['id'] : nil }
      irep_ids = records.filter_map { |row| row['id'] if row.is_a?(Hash) }
      errors << 'IREP IDs are missing, malformed, or duplicated' unless
        records.all? { |row| row.is_a?(Hash) && row['id'].is_a?(Integer) } && irep_ids.uniq.length == irep_ids.length
      errors << 'root class metadata is missing' unless classes.key?(root['class'])
      start = root['singleton_class'] || root['class']
      errors << 'root singleton class metadata is missing' if root['singleton_class'] && !classes.key?(start)

      # Validate the whole lookup graph before resolving a winner. An earlier
      # saved method must not hide dangling superclass IDs, cycles, or malformed
      # prepend/include rows later in the normalized ancestry graph.
      graph_order = []
      active = []
      visited = Set.new
      visit = lambda do |owner|
        return if visited.include?(owner)
        if active.include?(owner)
          errors << "lookup metadata contains a cycle at #{owner.inspect}"
          return
        end
        row = classes[owner]
        unless owner.is_a?(String) && row.is_a?(Hash)
          errors << "lookup metadata is missing class #{owner.inspect}"
          return
        end
        %w[prepends includes].each do |field|
          ancestors = row.fetch(field, [])
          unless ancestors.is_a?(Array) && ancestors.all? { |ancestor| ancestor.is_a?(String) }
            errors << "#{field} lookup metadata is malformed for #{owner}"
            next
          end
        end
        %w[undefined_methods removed_native_methods native_methods].each do |field|
          entries = row.fetch(field, [])
          errors << "#{field} lookup metadata is malformed for #{owner}" unless entries.is_a?(Array) && entries.all? { |name| name.is_a?(String) }
        end
        active << owner
        graph_order << owner
        Array(row['prepends']).each { |ancestor| visit.call(ancestor) }
        Array(row['includes']).each { |ancestor| visit.call(ancestor) }
        parent_id = row['super']
        if parent_id
          if !parent_id.is_a?(Integer) || class_id_rows[parent_id].length != 1
            errors << "superclass id #{parent_id.inspect} is dangling or ambiguous for #{owner}"
          else
            visit.call(class_id_rows[parent_id].first)
          end
        end
        active.pop
        visited << owner
      end
      visit.call(start)
      return {'valid' => false, 'resolved_entry' => nil,
        'lookup_start' => start, 'lookup_order' => graph_order.uniq,
        'errors' => errors.uniq} unless errors.empty?

      winner = nil
      lookup = lambda do |owner|
        row = classes.fetch(owner)
        Array(row['prepends']).each do |ancestor|
          result = lookup.call(ancestor)
          return result if result
        end

        key = "#{owner}#call"
        # These rows can alter the meaning of a mapped entry even if a legacy
        # resolver sees an ordinary app/core mapping at the same key.
        if snapshot.fetch('method_closures', {}).key?(key) ||
            snapshot.fetch('aot_lookup_methods', {}).key?(key) ||
            snapshot.fetch('method_native_aliases', {}).key?(key)
          return {'owner' => owner, 'mapping' => key, 'status' => 'blocked_by_closure_aot_or_native_alias'}
        end
        if Array(row['undefined_methods']).include?('call') ||
            Array(row['removed_native_methods']).include?('call')
          return {'owner' => owner, 'mapping' => key, 'status' => 'blocked_by_undef_or_native_tombstone'}
        end

        source = if methods.key?(key)
          'app_methods'
        elsif core_methods.key?(key)
          'core_methods'
        end
        if source
          target = source == 'app_methods' ? methods[key] : core_methods[key]
          return {'owner' => owner, 'mapping' => key, 'source' => source,
            'target_irep' => target, 'status' => 'saved_mapping'} if target.is_a?(Integer) &&
              target >= 0 && ireps_by_id[target]&.length == 1
          return {'owner' => owner, 'mapping' => key, 'source' => source,
            'target_irep' => target, 'status' => 'blocked_by_invalid_mapping'}
        end
        if Array(row['native_methods']).include?('call')
          return {'owner' => owner, 'mapping' => key, 'status' => 'blocked_by_native_method'}
        end
        Array(row['includes']).each do |ancestor|
          result = lookup.call(ancestor)
          return result if result
        end
        parent_id = row['super']
        parent = parent_id && class_id_rows.fetch(parent_id).first
        lookup.call(parent) if parent
      end
      winner = lookup.call(start)
      valid = winner.is_a?(Hash) && winner['status'] == 'saved_mapping' &&
        (expected_entry.nil? || winner['target_irep'] == expected_entry)
      visibility = nil
      if winner && winner['status'] == 'saved_mapping'
        visibility_table = snapshot['method_visibility']
        if visibility_table.nil?
          has_visibility_mutation = records.any? do |record|
            symbols = record['symbols']
            symbols.is_a?(Array) && (symbols & %w[private protected public module_function]).any?
          end
          if has_visibility_mutation
            valid = false
            errors << 'visibility profile is absent despite visibility-changing instructions'
          else
            visibility = 'public (default; no visibility-changing instructions in captured IREPs)'
          end
        elsif !visibility_table.is_a?(Hash)
          valid = false
          errors << 'method visibility table is malformed'
        elsif !visibility_table.key?(winner['mapping'])
          valid = false
          errors << 'method visibility table has no row for the root call winner'
        else
          visibility = visibility_table[winner['mapping']]
          unless visibility == 'public'
            valid = false
            errors << "root call winner visibility is #{visibility.inspect}, not public app_call visibility"
          end
        end
      end
      error = if !winner
        'root call lookup has no saved method winner'
      elsif winner['status'] != 'saved_mapping'
        "root call lookup is blocked: #{winner['status']} at #{winner['mapping']}"
      elsif expected_entry && winner['target_irep'] != expected_entry
        "legacy/query entry #{expected_entry.inspect} differs from runtime winner #{winner['target_irep'].inspect}"
      end
      {'valid' => valid, 'lookup_start' => start, 'lookup_order' => graph_order.uniq,
        'winner' => winner, 'resolved_entry' => winner && winner['target_irep'],
        'visibility' => visibility, 'expected_entry' => expected_entry,
        'errors' => (error ? [error] : []) + errors}
    rescue StandardError => error
      {'valid' => false, 'resolved_entry' => nil,
        'errors' => ["entry lookup audit error: #{error.class}: #{error.message}"]}
    end

    def initialize(snapshot, entry:, root_object_id:, step_budget: DEFAULT_STEP_BUDGET,
      max_depth: DEFAULT_MAX_DEPTH)
      @snapshot = snapshot
      @entry = entry
      @root_object_id = root_object_id
      @step_budget = step_budget
      @max_depth = max_depth
    end

    def analyze
      before = snapshot_digest
      entry_lookup = self.class.audit_entry_lookup(@snapshot, @root_object_id,
        expected_entry: @entry)
      unless entry_lookup['valid']
        return blocked_entry_report(before, entry_lookup)
      end
      host_report = run_query(INPUT_CONTRACT)
      host_schema = validate_report(host_report)
      roots = additional_roots
      after_host = snapshot_digest
      host_complete = host_schema['candidate_graph_complete'] && before == after_host
      raw_report = nil
      raw_schema = nil
      raw_before = nil
      raw_after = nil
      # The raw query is explicitly scoped to the normalized root entry. It
      # does not claim to cover saved callable/helper roots; a separate proof
      # must preserve those. This lets an input-insensitive root close without
      # confusing that result with complete coverage of every runtime root.
      raw_ran = host_complete
      if raw_ran
        # The Host.call profile is only a useful first pass. The compiled ABI
        # also exposes app_call directly, so absence is authorized only when
        # the same program closes over the analyzer's unconstrained input fact.
        raw_before = snapshot_digest
        raw_report = run_query(nil)
        raw_schema = validate_report(raw_report)
        raw_after = snapshot_digest
      end
      raw_complete = raw_ran && raw_schema['candidate_graph_complete'] &&
        raw_schema['valid'] && raw_before == raw_after && before == raw_before &&
        (host_schema['candidate_target_mappings'] - raw_schema['candidate_target_mappings']).empty?
      raw_fallback = if !raw_ran
        host_complete ? 'raw query skipped because additional execution roots are not covered' :
          'raw query skipped because host-codec query is incomplete'
      elsif !raw_schema['candidate_graph_complete']
        raw_report['fallback'] || 'raw unannotated-input query retains an unknown frontier'
      elsif raw_schema['candidate_target_mappings'].length < host_schema['candidate_target_mappings'].length
        'raw query candidate graph omitted a host-codec candidate mapping'
      end
      blockers = []
      blockers << 'host-codec query report failed in-process structural validation' unless host_schema['valid']
      blockers << 'query snapshot mutated during host-codec analysis' unless before == after_host
      blockers << "host-codec query incomplete: #{host_report['fallback'] || 'unknown query frontier'}" unless host_schema['candidate_graph_complete']
      blockers << 'query does not cover saved closure roots' unless roots['saved_closure_count'].zero?
      blockers << 'query does not cover saved method-value roots' unless roots['saved_method_value_count'].zero?
      blockers << 'query does not cover fixed helper roots' unless roots['fixed_helper_count'].zero?
      blockers << 'query does not cover native enumerator helper roots' unless roots['native_enum_helper_count'].zero?
      blockers << "raw app_call unannotated-input query is incomplete: #{raw_fallback}" unless raw_complete
      blockers << 'query snapshot mutated during raw-input analysis' if raw_ran && raw_before != raw_after

      {
        'version' => 'demand-receiver-retention-adapter-v1',
        'invoked_in_process' => true,
        'snapshot_sha256_before' => before,
        'snapshot_sha256_after' => raw_ran ? raw_after : after_host,
        'snapshot_identity_preserved' => before == after_host && (!raw_ran || raw_before == raw_after),
        'snapshot_phase' => 'GenericGenerator normalized snapshot after core-library installation',
        'entry_irep' => @entry,
        'root_object_id' => @root_object_id,
        'entry_lookup' => entry_lookup,
        'input_contract' => INPUT_CONTRACT.dup,
        'input_authority' => 'GuestHost.call JSON codec profile only; no Rack RBS hints or required fields',
        'raw_app_call_covered' => !!raw_complete,
        'raw_entry_query_complete' => !!raw_complete,
        'query_version' => host_report['version'],
        'query_finished' => host_report['query_finished'] == true,
        'query_fallback' => host_report['fallback'],
        'query_metrics' => host_report['metrics'],
        'query_unknowns' => host_report['unknowns'],
        'candidate_target_mappings' => (raw_complete ? raw_schema : host_schema)['candidate_target_mappings'],
        'additional_roots' => roots,
        'validation' => host_schema,
        # This remains the whole execution-root gate. A closed root-entry
        # query alone cannot claim the closures/helpers outside that query.
        'candidate_graph_complete' => raw_complete && roots['all_execution_roots_covered'],
        'diagnostic_report_accepted' => host_schema['valid'] && before == after_host,
        'candidate_graph_accepted' => raw_complete && roots['all_execution_roots_covered'],
        'evidence_accepted_for_deletion' => false,
        'compiler_selection_authorized' => false,
        'raw_app_call_query' => {
          'invoked' => raw_ran,
          'scope' => 'DemandReceiverQuery default unconstrained app_call input (no host codec profile or Rack hints)',
          'query_version' => raw_report && raw_report['version'],
          'query_finished' => raw_report && raw_report['query_finished'] == true,
          'query_fallback' => raw_report && raw_report['fallback'] || raw_fallback,
          'query_metrics' => raw_report && raw_report['metrics'],
          'query_unknowns' => raw_report && raw_report['unknowns'],
          'validation' => raw_schema,
          'snapshot_sha256_before' => raw_before,
          'snapshot_sha256_after' => raw_after,
          'candidate_graph_complete' => !!raw_complete,
          'candidate_graph_accepted' => !!raw_complete,
          'report' => raw_report
        },
        'blockers' => blockers.uniq,
        'query_report' => host_report
      }
    rescue StandardError => error
      {
        'version' => 'demand-receiver-retention-adapter-v1',
        'invoked_in_process' => false,
        'snapshot_sha256_before' => (before rescue nil),
        'snapshot_sha256_after' => (after rescue nil),
        'snapshot_phase' => 'GenericGenerator normalized snapshot after core-library installation',
        'entry_irep' => @entry,
        'root_object_id' => @root_object_id,
        'input_contract' => INPUT_CONTRACT.dup,
        'input_authority' => 'GuestHost.call JSON codec profile only; no Rack RBS hints or required fields',
        'raw_app_call_covered' => false,
        'query_finished' => false,
        'query_fallback' => "adapter error: #{error.class}: #{error.message}",
        'candidate_target_mappings' => [],
        'additional_roots' => additional_roots,
        'validation' => {'valid' => false, 'candidate_graph_complete' => false,
          'error' => "#{error.class}: #{error.message}"},
        'candidate_graph_complete' => false,
        'diagnostic_report_accepted' => false,
        'candidate_graph_accepted' => false,
        'evidence_accepted_for_deletion' => false,
        'compiler_selection_authorized' => false,
        'blockers' => ['in-process demand receiver query adapter failed',
          'raw app_call export input scope is unannotated']
      }
    end

    private

    def blocked_entry_report(before, entry_lookup)
      roots = additional_roots
      digest = snapshot_digest
      reason = entry_lookup.fetch('errors', ['root call runtime winner is unresolved']).join('; ')
      {'version' => 'demand-receiver-retention-adapter-v1',
        'invoked_in_process' => false,
        'snapshot_sha256_before' => before, 'snapshot_sha256_after' => digest,
        'snapshot_identity_preserved' => before == digest,
        'snapshot_phase' => 'GenericGenerator normalized snapshot after core-library installation',
        'entry_irep' => @entry, 'root_object_id' => @root_object_id,
        'entry_lookup' => entry_lookup,
        'input_contract' => INPUT_CONTRACT.dup,
        'input_authority' => 'GuestHost.call JSON codec profile only; no Rack RBS hints or required fields',
        'raw_app_call_covered' => false, 'query_finished' => false,
        'raw_entry_query_complete' => false,
        'query_fallback' => "root call runtime winner unresolved: #{reason}",
        'candidate_target_mappings' => [], 'additional_roots' => roots,
        'validation' => {'valid' => false, 'candidate_graph_complete' => false,
          'errors' => entry_lookup.fetch('errors', [])},
        'candidate_graph_complete' => false, 'diagnostic_report_accepted' => false,
        'candidate_graph_accepted' => false, 'evidence_accepted_for_deletion' => false,
        'compiler_selection_authorized' => false,
        'raw_app_call_query' => {'invoked' => false, 'candidate_graph_complete' => false,
          'candidate_graph_accepted' => false, 'query_fallback' => 'root call runtime winner unresolved'},
        'blockers' => ['root call lookup winner is not independently resolved'],
        'query_report' => nil}
    end

    def snapshot_digest
      Digest::SHA256.hexdigest(Marshal.dump(@snapshot))
    end

    def run_query(input_contract)
      query = DemandReceiverQuery.new(@snapshot, entry: @entry,
        root_object_id: @root_object_id, step_budget: @step_budget,
        max_depth: @max_depth, input_contract: input_contract)
      report = query.analyze
      contexts = query.instance_variable_get(:@contexts)
      context_rows = contexts.to_a.map do |context_id, context|
        outcomes = context.is_a?(Hash) ? context['outcomes'] : nil
        rows = outcomes.is_a?(Array) ? outcomes : []
        closed = !rows.empty? && rows.all? { |outcome| closed_context_outcome?(outcome) }
        {'context_id' => context_id, 'outcome_count' => rows.length,
          'outcome_families' => rows.filter_map { |outcome| outcome['family'] if outcome.is_a?(Hash) }.uniq.sort,
          'closed' => closed}
      end
      audit = {'context_count' => contexts.is_a?(Hash) ? contexts.length : -1,
        'contexts' => context_rows,
        'all_context_outcomes_closed' => contexts.is_a?(Hash) && !context_rows.empty? && context_rows.all? { |row| row['closed'] }}
      report.merge('adapter_context_outcome_audit' => audit)
    end

    def closed_context_outcome?(outcome)
      return false unless outcome.is_a?(Hash) && %w[NORMAL RAISE].include?(outcome['family'])
      value = outcome['value']; world = outcome['world']; heap = outcome['heap']
      value.is_a?(Hash) && value['unknowns'].is_a?(Array) && value['unknowns'].empty? &&
        world.is_a?(Hash) && world['unknowns'].is_a?(Array) && world['unknowns'].empty? &&
        heap.is_a?(Hash) && heap['unknown'] != true
    end

    def additional_roots
      objects = @snapshot.fetch('objects', [])
      closure_count = objects.count { |row| row['kind'] == 'Closure' }
      method_value_count = objects.count do |row|
        descriptor = row['method_value']
        descriptor.is_a?(Hash) && descriptor['irep'].is_a?(Integer) && descriptor['irep'] >= 0
      end
      fixed_helper_count = @snapshot.fetch('core_fixed_definitions', {}).length
      native_enum_helper_count = @snapshot.fetch('native_enum_step_definitions', {}).length
      {
        'query_seed_policy' => 'single app entry with root receiver',
        'saved_closure_count' => closure_count,
        'saved_method_value_count' => method_value_count,
        'fixed_helper_count' => fixed_helper_count,
        'native_enum_helper_count' => native_enum_helper_count,
        'raw_query_scope' => 'normalized root app_call entry only; saved closures/method values/helpers require separate retained roots',
        'all_execution_roots_covered' => [closure_count, method_value_count, fixed_helper_count,
          native_enum_helper_count].all?(&:zero?)
      }
    end

    def validate_report(report)
      errors = []
      errors << 'report is not a Hash' unless report.is_a?(Hash)
      return {'valid' => false, 'candidate_graph_complete' => false,
        'errors' => errors, 'candidate_target_mappings' => []} unless report.is_a?(Hash)

      metrics = report['metrics']
      sites = report['sites']
      unknowns = report['unknowns']
      conversion_contracts = report['conversion_return_contracts']
      context_audit = report['adapter_context_outcome_audit']
      errors << 'query version differs from loaded analyzer' unless report['version'] == DemandReceiverQuery::VERSION
      errors << 'metrics are malformed' unless metrics.is_a?(Hash) &&
        %w[contexts queried_sites unknown_sites steps_used step_budget].all? { |key| metrics[key].is_a?(Integer) }
      errors << 'site list is malformed' unless sites.is_a?(Array)
      errors << 'unknown ledger is malformed' unless unknowns.is_a?(Array)
      conversion_ledger_valid = conversion_contracts.is_a?(Array) && conversion_contracts.all? do |row|
        row.is_a?(Hash) && row['selector'].is_a?(String) &&
          RubyConversionReturnContract::CONTRACTS.key?(row['selector']) &&
          %w[applied not_applicable contract_violation].include?(row['status'])
      end
      errors << 'conversion return contract ledger is malformed' unless conversion_ledger_valid
      conversion_violations_empty = conversion_ledger_valid && conversion_contracts.none? do |row|
        row['status'] == 'contract_violation'
      end
      errors << 'a conversion NORMAL return violates an authorized type contract' unless conversion_violations_empty
      errors << 'in-process context outcome audit is malformed' unless context_audit.is_a?(Hash) &&
        context_audit['context_count'].is_a?(Integer) && context_audit['contexts'].is_a?(Array)

      dispatch = @snapshot.fetch('core_methods', {}).merge(@snapshot.fetch('methods', {}))
      mappings = []
      if sites.is_a?(Array)
        sites.each_with_index do |site, index|
          unless site.is_a?(Hash) && site['candidate_target_mappings'].is_a?(Array) &&
              site['receiver_unknowns'].is_a?(Array) && site['dispatch_unknowns'].is_a?(Array)
            errors << "site #{index} has an incomplete structural record"
            next
          end
          mappings.concat(site['candidate_target_mappings'])
          site['candidate_target_mappings'].each do |key|
            target = dispatch[key] if key.is_a?(String)
            unless key.is_a?(String) && target.is_a?(Integer) && target >= 0 &&
                @snapshot.fetch('ireps', []).any? { |record| record['id'] == target }
              errors << "site #{index} contains an unresolved candidate mapping"
            end
          end
        end
      end
      mappings.uniq!

      if metrics.is_a?(Hash) && sites.is_a?(Array)
        errors << 'queried-site metric does not match site ledger' unless metrics['queried_sites'] == sites.length
        errors << 'unknown-site metric is inconsistent' unless metrics['unknown_sites'] == sites.count do |site|
          !site.is_a?(Hash) || !site['receiver_unknowns'].is_a?(Array) || !site['dispatch_unknowns'].is_a?(Array) ||
            !site['receiver_unknowns'].empty? || !site['dispatch_unknowns'].empty?
        end
      end

      contexts_complete = context_audit.is_a?(Hash) && metrics.is_a?(Hash) &&
        context_audit['context_count'] == metrics['contexts'] &&
        context_audit['all_context_outcomes_closed'] == true &&
        context_audit['contexts'].is_a?(Array) && !context_audit['contexts'].empty? &&
        context_audit['contexts'].all? do |context|
          context.is_a?(Hash) && !context['context_id'].nil? &&
            context['outcome_count'].is_a?(Integer) && context['outcome_count'].positive? &&
            context['closed'] == true && context['outcome_families'].is_a?(Array) &&
            !context['outcome_families'].empty? && (context['outcome_families'] - %w[NORMAL RAISE]).empty?
        end
      errors << 'one or more in-process context outcomes are not closed' unless contexts_complete

      candidate_graph_complete = report['query_finished'] == true && report['fallback'].nil? &&
        unknowns == [] && conversion_violations_empty && contexts_complete && metrics.is_a?(Hash) && metrics['unknown_sites'] == 0 &&
        sites.is_a?(Array) && sites.all? do |site|
          site.is_a?(Hash) && site['receiver_unknowns'] == [] && site['dispatch_unknowns'] == []
        end
      {
        'valid' => errors.empty?,
        'candidate_graph_complete' => candidate_graph_complete && errors.empty?,
        'query_completion_and_context_outcomes' => report['query_finished'] == true && report['fallback'].nil?,
        'all_in_process_context_outcomes_closed' => contexts_complete,
        'all_reported_sites_have_closed_receiver_and_dispatch' => sites.is_a?(Array) && sites.all? do |site|
          site.is_a?(Hash) && site['receiver_unknowns'] == [] && site['dispatch_unknowns'] == []
        end,
        'unknown_ledger_empty' => unknowns == [],
        'conversion_return_contract_ledger_valid' => conversion_ledger_valid,
        'conversion_return_contract_violations_empty' => conversion_violations_empty,
        'candidate_target_mappings_resolve_in_snapshot' => errors.none? { |row| row.include?('unresolved candidate mapping') },
        'errors' => errors,
        'candidate_target_mappings' => mappings.sort
      }
    end
  end
end
