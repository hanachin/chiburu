# frozen_string_literal: true
require 'digest'
require 'json'
require 'open3'
require 'tmpdir'
require_relative 'guest_vm'
require_relative 'core_library_source'

module ChiburuPrototype
  # Refreshes only snapshot core bodies that match a separately pinned Core ABI
  # generation. It deliberately never replays the captured application's RITE.
  module CoreSemanticUpgrade
    REGISTRY_PATH = File.join(__dir__, 'core_semantic_abi.json').freeze
    BOOTSTRAP_SOURCE = "Chiburu.run(Object.new)\n".freeze
    FIXED_PREFIX = CoreFixedBindings::PREFIX

    def self.apply(snapshot, mrbc: ENV['MRBC'])
      return snapshot unless snapshot['core_records_roots'] && snapshot['core_methods']
      raise Unsupported, 'core semantic upgrade requires executable MRBC' unless mrbc && File.executable?(mrbc)

      original = JSON.parse(JSON.generate(snapshot))
      current = current_core_snapshot(mrbc)
      registry = load_registry
      current_generation = generation(current, mrbc: mrbc)
      trusted = registry.fetch('generations', [])
      trusted = trusted.select { |entry| compatible_generation?(entry, current_generation) } + [current_generation]

      core_ids = core_record_closure(original)
      validate_fixed_targets!(original, core_ids)
      changed_methods = {}
      authenticated_records = {}
      original.fetch('core_methods').each do |key, old_id|
        next unless current.fetch('core_methods').key?(key)
        validate_saved_mapping!(original, core_ids, key, old_id)
        next unless effective_core_mapping?(original, key, old_id)
        next if protected_mapping?(original, key, old_id)

        old_fingerprint = fingerprint(original, old_id)
        current_id = current.fetch('core_methods').fetch(key)
        current_fingerprint = fingerprint(current, current_id)
        generations = trusted.select { |entry| entry.fetch('methods').key?(key) }
        old_metadata = metadata_fingerprint(original, old_id)
        current_metadata = metadata_fingerprint(current, current_id)
        old_definition_name = snapshot_definition_name(original, key)
        current_definition_name = snapshot_definition_name(current, key)
        authenticated = old_definition_name == current_definition_name &&
          ((old_fingerprint == current_fingerprint && old_metadata == current_metadata) ||
            generations.any? do |entry|
              entry.fetch('methods')[key] == old_fingerprint && entry.fetch('method_metadata')[key] == old_metadata &&
                entry.fetch('method_definition_names')[key] == old_definition_name
            end)
        next unless authenticated
        authenticated_records.merge!(record_subtree_ids(original, old_id))
        changed_methods[key] = current_id if old_fingerprint != current_fingerprint
      end

      changed_fixed = {}
      original.fetch('core_fixed_definitions', {}).each do |selector, definition|
        owner = definition['owner']; old_id = definition['id']
        next unless owner && old_id && current.fetch('core_fixed_definitions', {}).key?(selector)
        key = "#{owner}##{selector}"
        validate_fixed_definition!(original, core_ids, selector, definition)
        next if protected_mapping?(original, key, old_id)

        old_fingerprint = fingerprint(original, old_id)
        current_definition = current.fetch('core_fixed_definitions').fetch(selector)
        current_fingerprint = fingerprint(current, current_definition.fetch('id'))
        generations = trusted.select { |entry| entry.fetch('fixed').key?(selector) }
        old_metadata = metadata_fingerprint(original, old_id)
        current_metadata = metadata_fingerprint(current, current_definition.fetch('id'))
        authenticated = (old_fingerprint == current_fingerprint && old_metadata == current_metadata) ||
          generations.any? { |entry| entry.fetch('fixed')[selector] == old_fingerprint && entry.fetch('fixed_metadata')[selector] == old_metadata }
        next unless authenticated
        authenticated_records.merge!(record_subtree_ids(original, old_id))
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
        next if protected_mapping?(original, key, definition['id'])
        next unless trusted.any? do |entry|
          entry.fetch('fixed').key?(selector) && entry.fetch('fixed')[selector] == fingerprint(original, definition['id']) &&
            entry.fetch('fixed_metadata')[selector] == metadata_fingerprint(original, definition['id'])
        end
        fixed_target_ids[selector] = changed_fixed.key?(selector) ? nil : definition['id']
      end

      return original if changed_methods.empty? && changed_fixed.empty?

      offset = original.fetch('ireps').length
      graft_roots = changed_methods.values + changed_fixed.values.map { |entry| entry.fetch('current').fetch('id') }
      current_ids = graft_record_closure(current, graft_roots, changed_fixed, fixed_target_ids)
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
          original.fetch('ireps').fetch(id).fetch('instructions', []).each do |instruction|
            target = instruction['core_fixed']
            next unless target && target['name'] == selector && target['owner'] == old_definition['owner'] && target['id'] == old_definition['id']
            target['id'] = remap.fetch(current_definition.fetch('id'))
          end
        end
      end

      current_roots = Array(current['core_records_roots'])
      raise Unsupported, 'current core root missing during semantic graft' if current_roots.empty?
      root_ids = graft_roots.uniq.map { |id| remap.fetch(id) }
      original.fetch('ireps').first.fetch('children').concat(root_ids)
      original['core_records_roots'] = (Array(original['core_records_roots']) + root_ids).uniq
      graft_irep_metadata!(original, current, remap)
      original
    end

    # Used by the registry builder and fixtures. The output is a stable body
    # fingerprint keyed by the compiler's actual installed selector tables.
    def self.generation_for_source(source, mrbc: ENV['MRBC'])
      raise Unsupported, 'core semantic registry requires executable MRBC' unless mrbc && File.executable?(mrbc)
      generation(capture_source(source, mrbc), source: source, mrbc: mrbc)
    end

    def self.generation(snapshot, source: CoreLibrarySource.source, mrbc: ENV['MRBC'])
      validate_fixed_targets!(snapshot, core_record_closure(snapshot))
      {
        'source_sha256' => Digest::SHA256.hexdigest(source),
        'mrbc_format' => snapshot.fetch('mrbc_format', 'RITE0400'),
        'compiler_sha256' => (Digest::SHA256.file(File.realpath(mrbc)).hexdigest if mrbc && File.file?(mrbc)),
        'core_operations' => CoreOperations::VERSION,
        'methods' => snapshot.fetch('core_methods').sort.to_h { |key, id| [key, fingerprint(snapshot, id)] },
        'method_metadata' => snapshot.fetch('core_methods').sort.to_h { |key, id| [key, metadata_fingerprint(snapshot, id)] },
        'method_definition_names' => snapshot.fetch('core_methods').sort.to_h { |key, _id| [key, snapshot_definition_name(snapshot, key)] },
        'fixed' => snapshot.fetch('core_fixed_definitions', {}).sort.to_h { |key, definition| [key, fingerprint(snapshot, definition.fetch('id'))] },
        'fixed_metadata' => snapshot.fetch('core_fixed_definitions', {}).sort.to_h { |key, definition| [key, metadata_fingerprint(snapshot, definition.fetch('id'))] }
      }
    end

    def self.current_core_snapshot(mrbc)
      @current_cache ||= {}
      compiler_sha = Digest::SHA256.file(File.realpath(mrbc)).hexdigest
      key = [File.expand_path(mrbc), compiler_sha, Digest::SHA256.hexdigest(CoreLibrarySource.source), CoreOperations::VERSION,
        CoreIntrinsicLinker.source_digest]
      @current_cache[key] ||= capture_source(CoreLibrarySource.source, mrbc)
    end

    def self.capture_source(source, mrbc)
      snapshot = nil
      Dir.mktmpdir('chiburu-core-semantic') do |directory|
        core_source = File.join(directory, 'core.rb')
        core_binary = File.join(directory, 'core.mrb')
        app_source = File.join(directory, 'bootstrap.rb')
        app_binary = File.join(directory, 'bootstrap.mrb')
        File.write(core_source, source)
        File.write(app_source, BOOTSTRAP_SOURCE)
        [ [core_source, core_binary], [app_source, app_binary] ].each do |input, output|
          result, status = Open3.capture2e(mrbc, '-o', output, input)
          raise Unsupported, "core semantic RITE compile failed: #{result}" unless status.success?
        end
        vm = GuestVM.new(File.binread(app_binary))
        vm.install_core(File.binread(core_binary))
        # This is the synthetic bootstrap above, not a captured app initializer.
        vm.run_initialization
        snapshot = JSON.parse(JSON.generate(vm.snapshot))
      end
      snapshot
    end

    def self.load_registry
      return {'generations' => []} unless File.file?(REGISTRY_PATH)
      registry = JSON.parse(File.read(REGISTRY_PATH))
      unless registry['version'] == 1 && registry['generations'].is_a?(Array) && !registry['generations'].empty?
        raise Unsupported, 'unsupported core semantic ABI registry'
      end
      registry['generations'].each do |entry|
        raise Unsupported, 'invalid core semantic ABI generation' unless valid_generation?(entry)
        unless valid_source_provenance?(entry['source_provenance'])
          raise Unsupported, 'invalid core semantic ABI source provenance'
        end
      end
      registry
    rescue JSON::ParserError => error
      raise Unsupported, "invalid core semantic ABI registry: #{error.message}"
    end

    def self.core_record_closure(snapshot)
      keep = {}; pending = Array(snapshot['core_records_roots']).dup
      until pending.empty?
        id = pending.pop
        next if keep[id]
        record = snapshot.fetch('ireps').fetch(id) { raise Unsupported, "missing core IREP #{id}" }
        keep[id] = true
        pending.concat(record.fetch('children', []))
      end
      keep
    end

    def self.record_subtree_ids(snapshot, root_id)
      records = {}; pending = [root_id]
      until pending.empty?
        id = pending.pop
        next if records[id]
        record = snapshot.fetch('ireps').fetch(id) { raise Unsupported, "missing authenticated IREP #{id}" }
        records[id] = true
        pending.concat(record.fetch('children', []))
      end
      records
    end

    # Retain only changed entry bodies and their semantic closure. Lexical
    # children are required for blocks/closures; fixed calls are either bound
    # to an authenticated unchanged saved definition or pull in a changed
    # authenticated helper body. Unknown fixed targets refuse the graft.
    def self.graft_record_closure(snapshot, roots, changed_fixed, fixed_target_ids)
      records = {}; pending = roots.dup
      until pending.empty?
        id = pending.pop
        next if records[id]
        record = snapshot.fetch('ireps').fetch(id) { raise Unsupported, "missing current graft IREP #{id}" }
        records[id] = true
        pending.concat(record.fetch('children', []))
        record.fetch('instructions', []).each do |instruction|
          target = instruction['core_fixed']
          next unless target
          selector = target.fetch('name')
          next if fixed_target_ids.key?(selector) && fixed_target_ids[selector]
          changed = changed_fixed[selector]
          unless changed
            raise Unsupported, "unverified fixed dependency in graft: #{selector}"
          end
          pending << changed.fetch('current').fetch('id')
        end
      end
      records
    end

    def self.validate_saved_mapping!(snapshot, core_ids, key, id)
      unless id.is_a?(Integer) && core_ids[id]
        raise Unsupported, "saved core mapping is outside core RITE: #{key}"
      end
      raise Unsupported, "saved core mapping body missing: #{key}" unless snapshot.fetch('ireps')[id]
    end

    def self.validate_fixed_definition!(snapshot, core_ids, selector, definition)
      unless selector.start_with?(FIXED_PREFIX) && definition['name'] == selector &&
             definition['owner'].is_a?(String) && definition['id'].is_a?(Integer) && core_ids[definition['id']]
        raise Unsupported, "invalid saved fixed core mapping: #{selector}"
      end
      true
    end

    def self.validate_fixed_targets!(snapshot, core_ids)
      definitions = snapshot.fetch('core_fixed_definitions', {})
      raise Unsupported, 'saved fixed core definitions must be a mapping' unless definitions.is_a?(Hash)
      definitions.each do |selector, definition|
        validate_fixed_definition!(snapshot, core_ids, selector, definition)
      end
      core_ids.each_key do |id|
        snapshot.fetch('ireps').fetch(id).fetch('instructions', []).each do |instruction|
          target = instruction['core_fixed']
          next unless target
          raise Unsupported, "malformed saved core_fixed target in IREP #{id}" unless target.is_a?(Hash)
          selector = target['name']
          definition = definitions[selector]
          unless target.is_a?(Hash) && definition && target['owner'] == definition['owner'] &&
                 target['name'] == definition['name'] && target['id'] == definition['id'] &&
                 core_ids[target['id']]
            raise Unsupported, "invalid saved core_fixed target in IREP #{id}"
          end
        end
      end
      true
    end

    def self.compatible_generation?(entry, current)
      entry['mrbc_format'] == current['mrbc_format'] &&
        entry['compiler_sha256'] == current['compiler_sha256'] &&
        entry['core_operations'] == current['core_operations']
    end

    def self.valid_source_provenance?(provenance)
      provenance.is_a?(Hash) && provenance['archive'].is_a?(String) && !provenance['archive'].empty? &&
        provenance['composer'].is_a?(String) && !provenance['composer'].empty? &&
        valid_digest?(provenance['archive_sha256'])
    end

    def self.valid_digest?(value)
      value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
    end

    def self.valid_generation?(entry)
      entry.is_a?(Hash) && valid_digest?(entry['source_sha256']) &&
        valid_digest?(entry['compiler_sha256']) && entry['mrbc_format'].is_a?(String) &&
        entry['core_operations'].is_a?(String) &&
        %w[methods fixed method_metadata method_definition_names fixed_metadata].all? do |field|
          table = entry[field]
          table.is_a?(Hash) && table.all? do |key, value|
            key.is_a?(String) && (field == 'method_definition_names' ? value.is_a?(String) : valid_digest?(value))
          end
        end
    end

    def self.effective_core_mapping?(snapshot, key, old_id)
      !snapshot.fetch('methods', {}).key?(key) || snapshot['methods'][key] == old_id
    end

    def self.protected_mapping?(snapshot, key, old_id)
      return true if snapshot.fetch('method_closures', {}).key?(key)
      return true if snapshot.fetch('method_native_aliases', {}).key?(key)
      return true if snapshot.fetch('method_ruby2_keywords', {}).key?(key)
      return true if snapshot.fetch('objects', []).any? do |object|
        (object['kind'] == 'Closure' && object['irep'] == old_id) ||
          (object['method_value'].is_a?(Hash) && object['method_value']['irep'] == old_id)
      end
      return true if snapshot.fetch('method_native_aliases', {}).any? do |alias_key, target|
        alias_key == key || references_mapping?(target, key, old_id)
      end
      return true if snapshot.fetch('methods', {}).any? do |alias_key, target_id|
        next false if alias_key == key || target_id != old_id
        # Multiple core selectors sharing one compiler IREP are authenticated
        # together. An extra method-table selector is an alias reference that
        # must keep the saved body alive.
        snapshot.fetch('core_methods', {})[alias_key] != old_id
      end
      owner, selector = key.split('#', 2)
      klass = snapshot.fetch('classes', {})[owner]
      return true if klass && %w[removed_methods undefined_methods undef_methods].any? do |name|
        value = klass[name]
        value.is_a?(Array) ? value.include?(selector) : value.is_a?(Hash) && value.key?(selector)
      end
      false
    end

    def self.references_mapping?(value, key, id)
      case value
      when Hash
        value.any? { |field, child| %w[irep id body].include?(field.to_s) && child == id || references_mapping?(child, key, id) }
      when Array
        value.any? { |child| references_mapping?(child, key, id) }
      when String
        value == key
      else
        false
      end
    end

    def self.fingerprint(snapshot, id, memo = {})
      return memo[id] if memo.key?(id)
      record = snapshot.fetch('ireps').fetch(id) { raise Unsupported, "missing core fingerprint IREP #{id}" }
      normalized = record.to_h do |key, value|
        case key
        when 'id', 'position'
          [key, nil]
        when 'children'
          [key, value.map { |child| fingerprint(snapshot, child, memo) }]
        when 'instructions'
          [key, value.map { |instruction| normalize_instruction(instruction) }]
        else
          [key, value]
        end
      end
      normalized.delete('id')
      memo[id] = Digest::SHA256.hexdigest(JSON.generate(canonical(normalized)))
    end

    def self.metadata_fingerprint(snapshot, id)
      owners = snapshot.fetch('irep_owners', {})
      nesting = snapshot.fetch('irep_nesting', {})
      keywords = snapshot.fetch('irep_ruby2_keywords', {})
      rows = []; pending = [[id, []]]; seen = {}
      until pending.empty?
        current_id, path = pending.pop
        next if seen[current_id]
        seen[current_id] = true
        owner = owners.fetch(current_id.to_s, owners[current_id])
        names = nesting.fetch(current_id.to_s, nesting[current_id])
        flagged = keywords.fetch(current_id.to_s, keywords.fetch(current_id, false))
        rows << [path, owner, names, flagged]
        snapshot.fetch('ireps').fetch(current_id).fetch('children', []).each_with_index do |child, index|
          pending << [child, path + [index]]
        end
      end
      Digest::SHA256.hexdigest(JSON.generate(rows.sort_by(&:first)))
    end

    def self.snapshot_definition_name(snapshot, key)
      snapshot.fetch('method_definition_names', {}).fetch(key, key.split('#', 2).last)
    end

    def self.normalize_instruction(instruction)
      copy = Marshal.load(Marshal.dump(instruction))
      if (target = copy['core_fixed'])
        copy['core_fixed'] = {'owner' => target['owner'], 'name' => target['name']}
      end
      copy
    end

    def self.canonical(value)
      case value
      when Hash then value.keys.sort.to_h { |key| [key, canonical(value[key])] }
      when Array then value.map { |item| canonical(item) }
      else value
      end
    end

    def self.graft_irep_metadata!(target, current, remap)
      %w[irep_owners irep_nesting irep_ruby2_keywords].each do |field|
        next unless current[field].is_a?(Hash)
        target[field] ||= {}
        current[field].each do |id, value|
          source_id = Integer(id)
          next unless remap.key?(source_id)
          mapped = remap.fetch(source_id)
          target[field][mapped.to_s] = value unless target[field].key?(mapped.to_s)
        end
      end
    end
  end
end
