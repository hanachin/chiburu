require_relative 'core_capture'
# frozen_string_literal: true
require_relative 'program'
require_relative '../chiburu/lib/core_semantic_upgrade'
module ChiburuPrototype
  module RubyIR
    # Preserve the original authentication policy; publish only changed IR.
    module CoreUpdate
    def self.apply(program, mrbc: ENV['MRBC'])
      raise ArgumentError, 'RubyIR::Program required' unless program.instance_of?(Program)
      snapshot = program.snapshot
      unless snapshot.fetch('ireps').each_with_index.all? { |record,index| record.fetch('id') == index }
        raise Invalid, 'core update requires contiguous IREP IDs'
      end
      return program unless snapshot['core_records_roots'] && snapshot['core_methods']
      raise Unsupported, 'core semantic upgrade requires executable MRBC' unless mrbc && File.executable?(mrbc)

      original = snapshot
      current = CoreCapture.current_program(mrbc).snapshot
      registry = CoreSemanticUpgrade.load_registry
      current_generation = CoreSemanticUpgrade.generation(current, mrbc: mrbc)
      trusted = registry.fetch('generations', [])
      trusted = trusted.select { |entry| CoreSemanticUpgrade.compatible_generation?(entry, current_generation) } + [current_generation]

      core_ids = CoreSemanticUpgrade.core_record_closure(original)
      CoreSemanticUpgrade.validate_fixed_targets!(original, core_ids)
      changed_methods = {}
      authenticated_records = {}
      original.fetch('core_methods').each do |key, old_id|
        next unless current.fetch('core_methods').key?(key)
        CoreSemanticUpgrade.validate_saved_mapping!(original, core_ids, key, old_id)
        next unless CoreSemanticUpgrade.effective_core_mapping?(original, key, old_id)
        next if CoreSemanticUpgrade.protected_mapping?(original, key, old_id)

        old_fingerprint = CoreSemanticUpgrade.fingerprint(original, old_id)
        current_id = current.fetch('core_methods').fetch(key)
        current_fingerprint = CoreSemanticUpgrade.fingerprint(current, current_id)
        generations = trusted.select { |entry| entry.fetch('methods').key?(key) }
        old_metadata = CoreSemanticUpgrade.metadata_fingerprint(original, old_id)
        current_metadata = CoreSemanticUpgrade.metadata_fingerprint(current, current_id)
        old_definition_name = CoreSemanticUpgrade.snapshot_definition_name(original, key)
        current_definition_name = CoreSemanticUpgrade.snapshot_definition_name(current, key)
        authenticated = old_definition_name == current_definition_name &&
          ((old_fingerprint == current_fingerprint && old_metadata == current_metadata) ||
            generations.any? do |entry|
              entry.fetch('methods')[key] == old_fingerprint && entry.fetch('method_metadata')[key] == old_metadata &&
                entry.fetch('method_definition_names')[key] == old_definition_name
            end)
        next unless authenticated
        authenticated_records.merge!(CoreSemanticUpgrade.record_subtree_ids(original, old_id))
        changed_methods[key] = current_id if old_fingerprint != current_fingerprint
      end

      changed_fixed = {}
      original.fetch('core_fixed_definitions', {}).each do |selector, definition|
        owner = definition['owner']; old_id = definition['id']
        next unless owner && old_id && current.fetch('core_fixed_definitions', {}).key?(selector)
        key = "#{owner}##{selector}"
        CoreSemanticUpgrade.validate_fixed_definition!(original, core_ids, selector, definition)
        next if CoreSemanticUpgrade.protected_mapping?(original, key, old_id)

        old_fingerprint = CoreSemanticUpgrade.fingerprint(original, old_id)
        current_definition = current.fetch('core_fixed_definitions').fetch(selector)
        current_fingerprint = CoreSemanticUpgrade.fingerprint(current, current_definition.fetch('id'))
        generations = trusted.select { |entry| entry.fetch('fixed').key?(selector) }
        old_metadata = CoreSemanticUpgrade.metadata_fingerprint(original, old_id)
        current_metadata = CoreSemanticUpgrade.metadata_fingerprint(current, current_definition.fetch('id'))
        authenticated = (old_fingerprint == current_fingerprint && old_metadata == current_metadata) ||
          generations.any? { |entry| entry.fetch('fixed')[selector] == old_fingerprint && entry.fetch('fixed_metadata')[selector] == old_metadata }
        next unless authenticated
        authenticated_records.merge!(CoreSemanticUpgrade.record_subtree_ids(original, old_id))
        changed_fixed[selector] = {'current' => current_definition, 'old' => definition} if old_fingerprint != current_fingerprint
      end

      # Existing authenticated helper definitions keep their old IDs. New
      # records must point back to those definitions unless the helper itself
      # is being refreshed; otherwise the appended IREPs would refer to IDs
      # absent from the preserved definition table.
      fixed_target_ids = {}
      original.fetch('core_fixed_definitions', {}).each do |selector, definition|
        next unless current.fetch('core_fixed_definitions').key?(selector)
        key = "#{definition['owner']}##{selector}"
        next if CoreSemanticUpgrade.protected_mapping?(original, key, definition['id'])
        next unless trusted.any? do |entry|
          entry.fetch('fixed').key?(selector) && entry.fetch('fixed')[selector] == CoreSemanticUpgrade.fingerprint(original, definition['id']) &&
            entry.fetch('fixed_metadata')[selector] == CoreSemanticUpgrade.metadata_fingerprint(original, definition['id'])
        end
        fixed_target_ids[selector] = changed_fixed.key?(selector) ? nil : definition['id']
      end

      return program if changed_methods.empty? && changed_fixed.empty?
      original = snapshot.merge('ireps'=>snapshot.fetch('ireps').dup)
      %w[methods core_methods core_fixed_definitions irep_owners irep_nesting irep_ruby2_keywords].each do |field|
        original[field] = snapshot[field].dup if snapshot[field].is_a?(Hash)
      end
      edits = {}

      offset = original.fetch('ireps').length
      graft_roots = changed_methods.values + changed_fixed.values.map { |entry| entry.fetch('current').fetch('id') }
      current_ids = CoreSemanticUpgrade.graft_record_closure(current, graft_roots, changed_fixed, fixed_target_ids)
      remap = current_ids.keys.sort.each_with_index.to_h { |id, index| [id, offset + index] }
      remapped_records = current_ids.keys.sort.map do |id|
        record = current.fetch('ireps').fetch(id)
        record = Marshal.load(Marshal.dump(record))
        record['id'] = remap.fetch(record.fetch('id'))
        record['children'] = record.fetch('children', []).map { |child| remap.fetch(child) }
        record.fetch('instructions', []).each do |instruction|
          target = instruction['core_fixed']
          next unless target
          selector = target.fetch('name')
          if fixed_target_ids.key?(selector) && fixed_target_ids[selector]
            target['id'] = fixed_target_ids[selector]
          else
            target['id'] = remap.fetch(target.fetch('id'))
          end
        end
        record
      end
      original.fetch('ireps').concat(remapped_records)

      changed_methods.each do |key, id|
        replacement = remap.fetch(id)
        original.fetch('core_methods')[key] = replacement
        original.fetch('methods')[key] = replacement if original.fetch('methods', {})[key] == snapshot.fetch('core_methods').fetch(key)
      end
      changed_fixed.each do |selector, definition|
        current_definition = definition.fetch('current')
        replacement = Marshal.load(Marshal.dump(current_definition))
        replacement['id'] = remap.fetch(current_definition.fetch('id'))
        original.fetch('core_fixed_definitions')[selector] = replacement
      end

      changed_fixed.each do |selector, definition|
        old_definition = definition.fetch('old')
        current_definition = definition.fetch('current')
        authenticated_records.each_key do |id|
          record = original.fetch('ireps').fetch(id)
          matches = record.fetch('instructions', []).any? { |instruction| target=instruction['core_fixed']; target && target['name']==selector && target['owner']==old_definition['owner'] && target['id']==old_definition['id'] }
          next unless matches
          unless edits.key?(id)
            record = Marshal.load(Marshal.dump(record))
            original.fetch('ireps')[id] = edits[id] = record
          end
          record.fetch('instructions', []).each do |instruction|
            target = instruction['core_fixed']
            next unless target && target['name'] == selector && target['owner'] == old_definition['owner'] && target['id'] == old_definition['id']
            target['id'] = remap.fetch(current_definition.fetch('id'))
          end
        end
      end

      current_roots = Array(current['core_records_roots'])
      raise Unsupported, 'current core root missing during semantic graft' if current_roots.empty?
      root_ids = graft_roots.uniq.map { |id| remap.fetch(id) }
      root = edits[0] ||= Marshal.load(Marshal.dump(original.fetch('ireps').first))
      original.fetch('ireps')[0] = root
      root.fetch('children').concat(root_ids)
      original['core_records_roots'] = (Array(original['core_records_roots']) + root_ids).uniq
      CoreSemanticUpgrade.graft_irep_metadata!(original, current, remap)
      changes = original.reject { |key,value| key == 'ireps' || snapshot[key] == value }
      program.revise(replace_functions: [*edits.values, *remapped_records], snapshot_changes: changes)
    end

    end
  end
end
