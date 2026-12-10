# frozen_string_literal: true

require_relative 'selector_execution_closure'
require_relative 'execution_reachability_proof'
require_relative 'runtime_source_loader_boundary'

module ChiburuPrototype
  # Recompute the proof inside the source-bound compiler context. A serialized
  # selector report is deliberately not an input to this compiler operation.
  module SelectorBodyRelease
    VERSION = 'selector-body-release-v140'

    def self.apply(generator:, runtime_edge_audit:)
      snapshot = generator.instance_variable_get(:@snapshot)
      report = {'version'=>VERSION, 'applied'=>false, 'selection_authorized'=>false,
        'removed_irep_bodies'=>[], 'removed_irep_body_count'=>0,
        'removed_method_mappings'=>[], 'removed_method_mapping_count'=>0,
        'class_metadata_retained'=>true, 'heap_metadata_retained'=>true,
        'reflection_metadata_retained'=>true, 'descriptor_metadata_retained'=>true,
        'autoload_policy'=>'all_pending','autoload_boundary_proof_used'=>false,
        'emission_reaudit_required'=>false}
      unless generator.instance_of?(GenericGenerator) &&
          generator.instance_variable_get(:@full_direct) == true &&
          generator.instance_variable_get(:@retention_mode) == 'all_saved' &&
          generator.instance_variable_get(:@full_retention) == 'all_saved' &&
          runtime_edge_audit.instance_of?(NativeRuntimeEdgeAudit::Result) &&
          runtime_edge_audit.entry_contract == 'host_call_json_env' &&
          runtime_edge_audit.validate_for_compiler_context(generator: generator,
            snapshot: snapshot, emitted_wat: runtime_edge_audit.emitted_wat)
        report['reason'] = 'requires exact authenticated HostCodec all_saved full-direct compiler context'
        return immutable(report)
      end

      closure = SelectorExecutionClosure.new(snapshot,
        runtime_edge_audit: runtime_edge_audit, compiler_context: generator).analyze
      report['selector_execution_closure'] = closure
      all_ids = snapshot.fetch('ireps').map { |row| row.fetch('id') }.sort
      selected = closure['retained_ireps']
      removed = closure['candidate_removed_ireps']
      precise = closure['complete'] == true &&
          closure['execution_selector_closure_complete'] == true &&
          closure.fetch('widen_events', []).empty? &&
          closure.dig('native_producer_closure', 'complete') == true &&
          closure.dig('native_callback_coverage', 'complete') == true &&
          closure.dig('native_runtime_reentry_coverage', 'complete') == true
      unless precise
        conservative = conservative_candidate(snapshot, closure, runtime_edge_audit, generator: generator)
        report['conservative_body_closure'] = conservative
        report['runtime_source_loader_boundary'] = conservative['runtime_source_loader_boundary'] if
          conservative.key?('runtime_source_loader_boundary')
        report['autoload_policy'] = conservative.fetch('autoload_policy', 'all_pending')
        report['autoload_boundary_proof_used'] = conservative['autoload_boundary_proof_used'] == true
        if conservative['complete'] == true
          selected = conservative.fetch('retained_ireps')
          removed = conservative.fetch('candidate_removed_ireps')
        end
      end
      unless (precise || conservative && conservative['complete'] == true) &&
          CallableScopeSemanticPins.verify(generator: generator)['supported'] == true &&
          selected.is_a?(Array) && removed.is_a?(Array) &&
          selected.all? { |id| id.is_a?(Integer) } && removed.all? { |id| id.is_a?(Integer) } &&
          selected == selected.uniq.sort && removed == removed.uniq.sort &&
          (selected & removed).empty? && (selected + removed).sort == all_ids &&
          generator.instance_variable_get(:@active_ids).to_a.sort == all_ids &&
          generator.instance_variable_get(:@compiled).keys.sort == all_ids &&
          runtime_edge_audit.validate_for_compiler_context(generator: generator,
            snapshot: snapshot, emitted_wat: runtime_edge_audit.emitted_wat)
        report['reason'] = 'selector/native producer closure is incomplete or baseline context changed; retain every body'
        return immutable(report)
      end

      # Keep the original static method table, full RITE descriptors, symbols,
      # visibility, aliases, and heap. Reflection and executable lookup share
      # the static table; removing its rows would alter observable metadata.
      selected_ids = selected.to_set
      generator.instance_variable_set(:@active_ids, selected_ids)
      generator.instance_variable_set(:@active_ireps,
        snapshot.fetch('ireps').select { |row| selected_ids.include?(row.fetch('id')) })
      generator.instance_variable_set(:@compiled,
        generator.instance_variable_get(:@compiled).select { |id, _| selected_ids.include?(id) })
      manifest = generator.manifest
      manifest['rite_records'] = selected.length
      manifest['specialized_ireps'] = selected.dup
      manifest['analysis_required'] = true
      manifest['analysis_basis'] = precise ? 'authenticated HostCodec execution selector and native producer closure' :
        'authenticated HostCodec conservative all-mapping structural body closure'
      manifest['retention'] = 'complete snapshot metadata retained; only unreachable executable IREP bodies removed'
      manifest.fetch('all_saved_retention').merge!(
        'source_snapshot_ireps_removed'=>[],
        'source_snapshot_ireps_retained'=>generator.instance_variable_get(:@saved_snapshot_irep_ids).length,
        'post_core_ireps_retained'=>all_ids.length,
        'post_core_executable_bodies_retained'=>selected.length,
        'executable_bodies_removed'=>removed.dup,
        'executable_body_count_removed'=>removed.length,
        'metadata_record_count'=>all_ids.length,
        'record_count_semantics'=>'IREP metadata records are preserved; executable body retention is counted separately')
      report.merge!('applied'=>true, 'selection_authorized'=>true,
        'removed_irep_bodies'=>removed, 'removed_irep_body_count'=>removed.length,
        'retained_irep_bodies'=>selected, 'actual_deletion_applied'=>!removed.empty?,
        'baseline_wat_sha256'=>runtime_edge_audit.wat_sha256,
        'emission_reaudit_required'=>true,
        'selection_precision'=>precise ? 'finite_selector_closure' : 'all_mappings_structural_closure',
        'new_selector_precision_deletion_applied'=>precise && !removed.empty?,
        'reason'=>'compiler applied freshly recomputed source-bound body closure')
      immutable(report)
    end

    def self.conservative_candidate(snapshot, closure, audit, generator: nil)
      refusal = {'complete'=>false,
        'reason'=>'requires complete audited native syntax and bounded direct roots; selector domains may remain unknown'}
      return refusal unless audit.coverage_complete? &&
        audit.report.fetch('unsupported_call_syntax_sites', []).empty? &&
        audit.report.fetch('native_indirect_edges', []).none? { |row| row['classification'] == 'unclassified_all_irep_retention' } &&
        closure.dig('native_runtime_reentry_coverage', 'root_obligations', 'complete') == true &&
        closure.dig('root_entry_lookup', 'valid') == true

      records = snapshot.fetch('ireps').to_h { |row| [row.fetch('id'), row] }
      objects = snapshot.fetch('objects', []).to_h { |row| [row.fetch('id'), row] }
      extra_roots = snapshot.fetch('native_enum_step_definitions', {}).values.dup
      snapshot.fetch('method_closures', {}).each_value do |row|
        extra_roots << if row.is_a?(Hash)
          row.key?('ref') ? objects.dig(row['ref'], 'irep') : row['irep']
        else
          row
        end
      end
      return refusal unless extra_roots.all? { |id| id.is_a?(Integer) && records.key?(id) }
      boundary = if generator
        RuntimeSourceLoaderBoundary.prove(generator: generator, runtime_edge_audit: audit)
      else
        {'version'=>RuntimeSourceLoaderBoundary::VERSION,'certified_source_loader_boundary'=>false,
          'status'=>'REFUSED','failures'=>['exact in-process generator was not supplied']}.freeze
      end
      policy = boundary['certified_source_loader_boundary'] == true ? 'runtime_loader_absent' : 'all_pending'
      proof = ExecutionReachabilityProof.new(snapshot).structural_candidate(
        autoload_policy: policy, additional_roots: extra_roots.uniq,
        runtime_loader_boundary: policy == 'runtime_loader_absent' ? boundary : nil)
      if proof['complete'] != true && policy == 'runtime_loader_absent'
        proof = ExecutionReachabilityProof.new(snapshot).structural_candidate(
          autoload_policy: 'all_pending', additional_roots: extra_roots.uniq)
        policy = 'all_pending'
      end
      unless proof['complete'] == true
        return refusal.merge('structural_proof'=>proof,'runtime_source_loader_boundary'=>boundary,
          'autoload_policy'=>'all_pending','autoload_boundary_proof_used'=>false)
      end
      if policy == 'runtime_loader_absent' && proof.dig('autoload_root_ledger','complete') != true
        fallback_proof = ExecutionReachabilityProof.new(snapshot).structural_candidate(
          autoload_policy: 'all_pending', additional_roots: extra_roots.uniq)
        return refusal.merge('structural_proof'=>fallback_proof,
          'runtime_loader_absent_proof'=>proof,
          'runtime_source_loader_boundary'=>boundary,
          'autoload_policy'=>'all_pending','autoload_boundary_proof_used'=>false) unless fallback_proof['complete'] == true
        proof = fallback_proof
        policy = 'all_pending'
      end
      {'complete'=>true, 'retained_ireps'=>proof.fetch('retained_ireps'),
        'candidate_removed_ireps'=>proof.fetch('candidate_removed_ireps'),
        'extra_native_and_method_closure_roots'=>extra_roots.uniq.sort,
        'existing_structural_candidate_removed_ireps'=>proof.fetch('candidate_removed_ireps'),
        'autoload_policy'=>policy,
        'autoload_boundary_proof_used'=>policy == 'runtime_loader_absent',
        'autoload_root_ledger'=>proof['autoload_root_ledger'],
        'runtime_source_loader_boundary'=>boundary,
        'structural_proof'=>proof,
        'basis'=>policy == 'runtime_loader_absent' ?
          'all mappings, saved callables, native enumerator and method closure roots, fixed roots, and nested children; only artificial pending autoload roots omitted under the fresh certified loader boundary' :
          'all mappings, saved callables, native enumerator and method closure roots, pending autoload roots, fixed roots, and nested children',
        'new_selector_precision'=>false}
    rescue StandardError
      refusal
    end

    def self.immutable(value)
      case value
      when Hash
        value.each { |key, item| immutable(key); immutable(item) }
      when Array
        value.each { |item| immutable(item) }
      end
      value.freeze
    end
    private_class_method :immutable, :conservative_candidate
  end
end
