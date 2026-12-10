# frozen_string_literal: true
require 'set'
require_relative 'generic_reachability'
require_relative 'opcodes'
require_relative 'core_operations'
require_relative 'native_equality'
require_relative 'demand_receiver_retention_adapter'

module ChiburuPrototype
  # Owner-level conservative closure. Class/heap identity stays in the image;
  # only dispatch mappings and execution bodies are candidates for exclusion.
  class ClassScopedRetentionProof
    VERSION = 'class-scoped-retention-v3-query-diagnostic-gated'
    BARRIERS = (%w[eval class_eval module_eval instance_eval instance_exec class_exec module_exec
      const_get const_set remove_const autoload require load require_relative
      define_method define_singleton_method alias_method remove_method undef_method
      include prepend extend attr_reader attr_writer attr_accessor module_function
      class_variable_get class_variable_set remove_class_variable subclasses
      each_object _id2ref attached_object] + GenericReachability::DYNAMIC_SENDS).freeze
    WORLD_MUTATIONS = %w[CLASS MODULE EXEC TCLASS SCLASS DEF TDEF SDEF ALIAS UNDEF SETCONST SETMCNST SETCV].freeze

    def initialize(snapshot)
      @snapshot = snapshot
      @classes = snapshot.fetch('classes', {})
      @by_id = @classes.to_h { |name, row| [row['id'], name] }
      @objects = snapshot.fetch('objects', []).to_h { |row| [row['id'], row] }
      @ireps = snapshot.fetch('ireps', []).to_h { |row| [row['id'], row] }
      @app_methods = snapshot.fetch('methods', {})
      @core_methods = snapshot.fetch('core_methods', {})
      @maps = [@app_methods, @core_methods]
      @all_methods = @maps.flat_map(&:to_a).uniq
      @all_method_keys = @all_methods.map(&:first).to_set
      @by_owner = @all_methods.group_by { |selector, _| selector.split('#', 2).first }
      @by_selector = @all_methods.map(&:first).uniq.group_by { |selector| selector.split('#', 2).last }
      @all_mapping_sources = @maps.each_with_index.flat_map do |map, index|
        source = index.zero? ? 'app_methods' : 'core_methods'
        map.map { |selector, target| {'source' => source, 'mapping' => selector, 'target_irep' => target} }
      end.sort_by { |row| [row['source'], row['mapping'], row['target_irep'].to_s] }
      @mapping_source_by_pair = @all_mapping_sources.to_h do |row|
        [[row['source'], row['mapping']], row]
      end
      @mapping_sources_by_owner = @all_mapping_sources.group_by do |row|
        row['mapping'].split('#', 2).first
      end
      @supported = (Chiburu::OPCODES.map(&:first) + %w[CORECALL CORESELF FIXEDCALL FIXEDSELF FIXEDCALLB FIXEDSELFB]).to_set
    end

    def analyze
      @class_queue = []; @object_queue = []; @record_queue = []; @body_queue = []
      @class_names = Set.new; @object_ids = Set.new; @record_ids = Set.new
      @execution_ids = Set.new
      @class_reasons = Hash.new { |h, k| h[k] = [] }
      @barriers = []; @anchors = Set.new
      # Keep every edge/reason event (including duplicates). The proof is
      # diagnostic today; provenance must not alter its closure or its gates.
      @record_provenance = Hash.new { |h, k| h[k] = [] }
      @mapping_provenance = Hash.new { |h, k| h[k] = [] }
      @selector_scope_evidence = []
      @native_callback_contract = native_callback_contract_status
      unless @native_callback_contract['verified']
        problem('native callback catalog contract is unverified', nil, nil)
      end
      @native_callback_source_audit = native_callback_source_audit_status
      unless @native_callback_source_audit['complete']
        problem('native callback source callsite correspondence audit is incomplete', nil, nil)
      end
      root = @objects[@snapshot['root_app_id']]
      return failed('root app object missing') unless root
      @root_entry_lookup = DemandReceiverRetentionAdapter.audit_entry_lookup(@snapshot,
        root['id'])
      unless @root_entry_lookup['valid']
        problem("root call runtime lookup winner is unresolved: #{@root_entry_lookup.fetch('errors', []).join('; ')}", nil, nil)
      end
      entry = @root_entry_lookup['valid'] ? @root_entry_lookup['resolved_entry'] : nil
      @demand_receiver_query = DemandReceiverRetentionAdapter.new(@snapshot, entry: entry,
        root_object_id: root['id']).analyze
      unless @demand_receiver_query['validation']&.fetch('valid', false)
        problem('demand receiver query evidence failed in-process validation', nil, nil)
      end
      unless @demand_receiver_query['candidate_graph_complete']
        problem("demand receiver query is incomplete: #{@demand_receiver_query['query_fallback'] || 'unknown frontier'}", nil, nil)
      end
      unless @demand_receiver_query['raw_app_call_covered']
        problem('raw app_call export has no host codec authority certificate', nil, nil)
      end
      unless @demand_receiver_query.dig('additional_roots', 'all_execution_roots_covered')
        problem('demand receiver query does not cover all closure/method-value/fixed/helper roots', nil, nil)
      end
      @receiver_dispatch_sites = entry ? receiver_dispatch_sites(entry) : []
      add_object(root['id'], 'root app')
      add_record(entry, 'root call', anchor: true, execute: true, provenance: 'root_entry') if entry
      @classes.each { |name, row| add_class(name, 'builtin/native value class') if row['builtin'] }
      # Global slots are available to native runtime as well as GETGV.
      walk_refs(@snapshot.fetch('global_variables', {}), 'saved globals')
      # These fixed helpers may be called by native runtime with no Ruby SEND.
      @snapshot.fetch('core_fixed_definitions', {}).each_value do |row|
        add_record(row['id'], 'fixed core runtime anchor', anchor: true, execute: true, provenance: 'fixed_helper_anchor')
      end
      @snapshot.fetch('native_enum_step_definitions', {}).each_value do |id|
        add_record(id, 'native enumerator runtime anchor', anchor: true, execute: true, provenance: 'native_enum_helper_anchor')
      end
      @snapshot.fetch('method_native_aliases', {}).each do |selector, row|
        # A native alias is consumed only when its owning class is retained;
        # its target owner is processed in scan_class below.
        problem('malformed native alias', nil, nil) unless row.is_a?(Hash) && selector.include?('#')
      end
      until @class_queue.empty? && @object_queue.empty? && @record_queue.empty? && @body_queue.empty?
        scan_object(*@object_queue.shift) unless @object_queue.empty?
        scan_class(@class_queue.shift) unless @class_queue.empty?
        unless @body_queue.empty?
          body = @ireps.fetch(@body_queue.shift)
          body.fetch('children', []).each { |child| add_record(child, "retained child of #{body['id']}", anchor: true, provenance: 'child_irep') }
          body.fetch('instructions', []).each do |ins|
            fixed = ins.dig('core_fixed', 'id'); add_record(fixed, "retained fixed target from #{body['id']}", anchor: true, provenance: 'fixed_helper_anchor') if fixed
          end
        end
        scan_record(@record_queue.shift) unless @record_queue.empty?
      end
      owner_mappings = @all_methods.select { |selector, _| @class_names.include?(selector.split('#', 2).first) }
      candidate_mappings = all_selected_mapping_entries.select { |_selector, target| @execution_ids.include?(target) }
      all_mapping_keys = @all_methods.map(&:first).uniq
      mapping_events = all_mapping_keys.flat_map do |key|
        @mapping_provenance[key].map { |event| event.merge('mapping' => key) }
      end
      record_events = @record_provenance.flat_map do |id, events|
        events.map { |event| event.merge('irep' => id) }
      end
      owner_keys = owner_mappings.map(&:first).uniq.to_set
      candidate_keys = candidate_mappings.map(&:first).uniq.to_set
      effective_fallback = !@barriers.empty?
      reason_catalog = []
      reason_ids = {}
      intern_reason = lambda do |event|
        key = [event['category'], event['reason']]
        reason_ids[key] ||= begin
          reason_catalog << {'id' => reason_catalog.length, 'category' => key[0], 'reason' => key[1]}
          reason_catalog.length - 1
        end
      end
      mapping_links = Hash.new(0)
      source_mapping_links = Hash.new(0)
      source_catalog_index = @all_mapping_sources.each_with_index.to_h do |row, index|
        [[row['source'], row['mapping'], row['target_irep']], index]
      end
      mapping_events.each do |event|
        mapping_links[[event['mapping'], event['target_irep'], intern_reason.call(event)]] += 1
        source_index = source_catalog_index[[event['source'], event['mapping'], event['target_irep']]]
        source_mapping_links[[source_index, intern_reason.call(event)]] += 1 if source_index
      end
      mapping_catalog = all_mapping_keys.sort
      mapping_ids = mapping_catalog.each_with_index.to_h
      mapping_conflicts = all_mapping_keys.filter_map do |key|
        app_target = @app_methods[key]
        core_target = @core_methods[key]
        next unless app_target && core_target && app_target != core_target
        {'mapping' => key, 'selected_source' => 'app_methods', 'selected_target_irep' => app_target,
          'shadowed_source' => 'core_methods', 'shadowed_target_irep' => core_target,
          'policy' => 'app mapping presence wins lookup; source mappings and targets remain separately cataloged'}
      end
      irep_links = Hash.new(0)
      detail_categories = %w[class_owner_method_body direct_dispatch native_callback method_missing_callback unknown_frontier_dispatch]
      record_events.each do |event|
        reason_event = if detail_categories.include?(event['category'])
          event.merge('reason' => event['category'])
        else
          event
        end
        irep_links[[event['irep'], intern_reason.call(reason_event)]] += 1
      end
      result = {
        'version' => VERSION, 'complete' => @barriers.empty?, 'compiler_connected' => false,
        'retained_class_owners' => @class_names.to_a.sort,
        'retained_method_mappings' => owner_mappings.map(&:first).uniq.sort,
        # Advisory pair-level closure. The compiler is not connected and the
        # global completeness gate still controls authorization; this field
        # never changes emitted mappings.
        'candidate_retained_method_mappings' => candidate_mappings.map(&:first).uniq.sort,
        'retained_ireps' => @record_ids.to_a.sort, 'body_anchors' => @anchors.to_a.sort,
        'class_reasons' => @class_reasons.transform_values(&:uniq),
        'candidate_removed_class_method_mappings' => @all_methods.map(&:first).uniq - owner_mappings.map(&:first).uniq,
        'barriers' => @barriers.uniq,
        'reachable_heap_object_count' => @object_ids.length,
        'potential_execution_ireps' => @execution_ids.to_a.sort,
        'selector_scope_evidence' => @selector_scope_evidence.uniq,
        'retention_provenance' => {
          'schema_version' => 2,
          # Intern exact reason text once and retain duplicate paths as a
          # multiplicity. Mapping rows refer to target IREPs; repeated dispatch
          # reasons are category-counted on IREPs because their exact callsite
          # and selector are already represented by mapping edges. Structural
          # child/fixed/object-anchor reasons keep their exact source IDs.
          'reason_catalog' => reason_catalog,
          'mapping_catalog' => mapping_catalog,
          'mapping_events' => mapping_links.map { |(mapping, target, reason_id), count| [mapping_ids.fetch(mapping), target, reason_id, count] },
          'mapping_source_catalog' => @all_mapping_sources,
          'mapping_source_events' => source_mapping_links.map { |(source_id, reason_id), count| [source_id, reason_id, count] },
          'mapping_conflicts' => mapping_conflicts,
          'irep_events' => irep_links.map { |(id, reason_id), count| [id, reason_id, count] },
          'unknown_frontier_events' => @barriers.dup,
          'reason_summary' => {
            'mapping_events_by_reason' => mapping_events.group_by { |event| event['category'] }.transform_values(&:length).sort.to_h,
            'irep_events_by_reason' => record_events.group_by { |event| event['category'] }.transform_values(&:length).sort.to_h,
            'unknown_frontiers_by_reason' => @barriers.group_by { |event| event['reason'] }.transform_values(&:length).sort.to_h
          },
          'mapping_status' => {
            'proof_owner_retained_mapping_count' => owner_keys.length,
            'proof_execution_target_mapping_count' => candidate_keys.length,
            'proof_candidate_mapping_count' => (owner_keys | candidate_keys).length,
            'proof_all_unique_mapping_count' => all_mapping_keys.length,
          },
          'proof_state' => effective_fallback ? 'blocked_by_unknown_frontiers' : 'complete_candidate_requires_generator_subset_gate',
          'expected_on_barrier_fallback' => effective_fallback ? {
            'selection' => 'structural_baseline_full_retention',
            'reason' => 'an incomplete class proof makes GenericGenerator keep its structural baseline',
            'actual_counts_source' => 'separate ExecutionCompiler runner manifest; not inferred by this proof'
          } : nil,
          'proof_behavior_changed' => false,
          'proof_behavior_changed_scope' => 'retention_provenance encoding only; demand-query gates and the separate primitive compiler-selection scope affect full compiler behavior',
          'lookup_priority' => 'app_methods before core_methods; core_methods are fallback inventory',
          'provenance_attribution_changed' => true
        },
        'receiver_dispatch_analysis' => @receiver_dispatch_analysis,
        'native_callback_contract' => @native_callback_contract,
        'native_callback_source_audit' => @native_callback_source_audit,
        'root_entry_lookup' => @root_entry_lookup,
        'demand_receiver_query' => @demand_receiver_query,
        'compiler_analysis_connected' => true,
        'compiler_selection_applied' => false,
        'execution_policy' => 'root call and callable values; static selector includes all owners and native callbacks; dynamic and reflection barriers refuse',
        'metadata_policy' => 'class and heap identities retained; unreachable owners have no executable method mapping'
      }
      result['fallback'] = "class closure blocked by #{@barriers.uniq.length} unsupported/dynamic sites" unless @barriers.empty?
      result
    end

    private

    def failed(reason)
      {'version' => VERSION, 'complete' => false, 'compiler_connected' => false,
       'fallback' => reason, 'retained_class_owners' => @classes.keys.sort,
       'retained_ireps' => @ireps.keys.sort, 'barriers' => [{'reason' => reason}]}
    end

    def problem(reason, record, instruction)
      @barriers << {'reason' => reason, 'irep' => record && record['id'],
        'pc' => instruction && instruction['pc'], 'source_path' => record && record['source_location']&.first}
    end

    def selected_mapping_entry(key)
      if @app_methods.key?(key)
        {'source' => 'app_methods', 'mapping' => key, 'target_irep' => @app_methods[key]}
      elsif @core_methods.key?(key)
        {'source' => 'core_methods', 'mapping' => key, 'target_irep' => @core_methods[key]}
      end
    end

    def all_selected_mapping_entries
      @all_method_keys.filter_map do |key|
        entry = selected_mapping_entry(key)
        [key, entry['target_irep']] if entry
      end
    end

    def add_mapping_provenance(key, source:, category:, reason:)
      entry = @mapping_source_by_pair[[source, key]] if source
      unless entry
        problem("method mapping provenance source is unresolved for #{key.inspect}", nil, nil)
        return
      end
      @mapping_provenance[key] << {'category' => category, 'reason' => reason,
        'source' => entry['source'], 'target_irep' => entry['target_irep']}
    end

    def provenance_category(why)
      return 'fixed_helper_anchor' if why.include?('fixed target') || why.include?('fixed core runtime')
      return 'native_enum_helper_anchor' if why.include?('native enumerator runtime')
      return 'root_entry' if why == 'root call'
      return 'closure_anchor' if why.include?('saved closure')
      return 'method_value_anchor' if why.include?('method value')
      return 'child_irep' if why.include?('child of IREP')
      return 'unknown_frontier_dispatch' if why.include?('execution candidate') || why.include?('static execution candidate')

      'retained_reference_or_owner'
    end

    # Pruning depends on a complete native-to-Ruby callback catalog. The
    # existing sealed reachability contract is the authority for that catalog;
    # never silently treat a stale or partial catalog as complete.
    def native_callback_contract_status
      path = File.join(__dir__, 'generic_reachability_contract.json')
      contract = JSON.parse(File.read(path))
      callbacks = contract['native_callbacks'] || {}
      runtime = GenericReachability::NATIVE_CALLBACKS
      missing = (runtime.keys - callbacks.keys).sort
      extra = (callbacks.keys - runtime.keys).sort
      source_matches = contract['source_sha256'] == GenericReachability.runtime_digest(__dir__)
      verified = contract['version'] == 1 && source_matches && missing.empty? && extra.empty? && callbacks == runtime
      {
        'verified' => verified,
        'contract_path' => path,
        'contract_version' => contract['version'],
        'source_sha256_matches' => source_matches,
        'contract_source_sha256' => contract['source_sha256'],
        'runtime_source_sha256' => GenericReachability.runtime_digest(__dir__),
        'contract_callback_count' => callbacks.length,
        'runtime_callback_count' => runtime.length,
        'runtime_only_callbacks' => missing,
        'contract_only_callbacks' => extra,
        'callbacks_missing_from_contract' => missing,
        'callbacks_extra_in_contract' => extra,
        'callback_values_match' => callbacks == runtime
      }
    rescue StandardError => error
      {'verified' => false, 'contract_path' => path, 'error' => "#{error.class}: #{error.message}"}
    end

    # The runtime selector catalog describes edges, but it is not yet a
    # selector-to-source-callsite proof. Dynamic vm_send sites, helper codegen,
    # fixed wrappers, implicit operators, constants/autoload, and Method or
    # Closure re-entry still need a complete source-level crosswalk.
    def native_callback_source_audit_status
      wat_paths = Dir[File.join(__dir__, '**/*.wat')].sort
      dynamic_sites = wat_paths.sum do |path|
        File.read(path).scan(/\(call\s+\$vm_send\b/).length
      end
      {
        'complete' => false,
        'runtime_selector_count' => GenericReachability::NATIVE_CALLBACKS.length,
        'runtime_selectors' => GenericReachability::NATIVE_CALLBACKS.keys.sort,
        'source_domain' => 'runtime edge declaration in GenericReachability::NATIVE_CALLBACKS; static vm_send occurrence scan in lib/**/*.wat',
        'wat_vm_send_callsite_count' => dynamic_sites,
        'wat_files_with_vm_send' => wat_paths.select { |path| File.read(path).include?('$vm_send') }.map { |path| path.delete_prefix(File.expand_path('..', __dir__) + '/') },
        'selector_to_source_callsite_crosswalk_complete' => false,
        'unresolved_source_categories' => [
          'sid/to_proc code-generation callsites',
          'native aliases and fixed-wrapper callbacks',
          'implicit operator and indexing dispatch',
          'GETCONST/GETMCNST/autoload constant-triggered execution',
          'Method and Closure re-entry',
          'dynamic vm_send selectors and callback arguments',
          'complete NORMAL/RAISE/UNKNOWN effects for every native selector'
        ],
        'status' => 'incomplete; no source digest or selector catalog equality is treated as callsite coverage'
      }
    rescue StandardError => error
      {'complete' => false, 'runtime_selector_count' => GenericReachability::NATIVE_CALLBACKS.length,
        'selector_to_source_callsite_crosswalk_complete' => false,
        'error' => "#{error.class}: #{error.message}"}
    end

    def add_class(name, why)
      return unless name
      unless name.is_a?(String) && @classes.key?(name)
        problem("missing referenced class #{name.inspect}", nil, nil); return
      end
      @class_reasons[name] << why
      return if @class_names.include?(name)
      @class_names << name; @class_queue << name
      # Lexical parent namespaces can be exposed by Module.nesting/owner.
      if name.include?('::') && !name.start_with?('SingletonClass:')
        parts = name.split('::'); parts.pop
        until parts.empty?
          parent = parts.join('::'); add_class(parent, "lexical namespace of #{name}") if @classes.key?(parent)
          parts.pop
        end
      end
    end

    def add_object(id, why)
      unless id.is_a?(Integer) && @objects.key?(id)
        problem("missing referenced heap object #{id.inspect}", nil, nil); return
      end
      return if @object_ids.include?(id)
      @object_ids << id; @object_queue << [id, why]
    end

    def add_record(id, why, anchor: false, execute: false, provenance: nil)
      unless id.is_a?(Integer) && id >= 0 && @ireps.key?(id)
        problem("missing referenced IREP #{id.inspect}: #{why}", nil, nil); return
      end
      category = provenance || provenance_category(why)
      @record_provenance[id] << {'category' => category, 'reason' => why, 'anchor' => anchor, 'execute' => execute}
      @anchors << id if anchor
      unless @record_ids.include?(id)
        @record_ids << id; @body_queue << id
      end
      if execute && !@execution_ids.include?(id)
        @execution_ids << id; @record_queue << id
        all_selected_mapping_entries.each do |selector, target|
          next unless target == id
          mapping = selected_mapping_entry(selector)
          add_class(selector.split('#', 2).first, "execution candidate #{selector}")
          add_mapping_provenance(selector, source: mapping.fetch('source'), category: 'execution_irep_method_target',
            reason: "IREP #{id} is mapped by #{selector}")
          walk_refs(@snapshot.fetch('method_closures', {})[selector], "executed method closure #{selector}")
        end
      end
    end

    def walk_refs(value, why)
      case value
      when Hash
        if value.keys == ['ref']
          add_object(value['ref'], why)
        else
          value.each { |key, child| walk_refs(child, "#{why}.#{key}") }
        end
      when Array
        value.each_with_index { |child, index| walk_refs(child, "#{why}[#{index}]") }
      end
    end

    def scan_object(id, why)
      object = @objects.fetch(id)
      add_class(object['class'], "#{why}: object class") if object['class']
      add_class(object['name'], "#{why}: ClassRef") if object['kind'] == 'ClassRef'
      add_class(object['owner'], "#{why}: visibility owner") if object['kind'] == 'VisibilityScope' && object['owner']
      add_record(object['irep'], "#{why}: saved closure", anchor: true, execute: true, provenance: 'closure_anchor') if object['kind'] == 'Closure'
      descriptor = object['method_value']
      if descriptor.is_a?(Hash)
        add_record(descriptor['irep'], "#{why}: method value", anchor: true, execute: true, provenance: 'method_value_anchor') if descriptor['irep'].is_a?(Integer) && descriptor['irep'] >= 0
        add_class(descriptor['owner'], "#{why}: method owner") if descriptor['owner']
      end
      object.each { |key, value| walk_refs(value, "#{why}.#{key}") unless key == 'id' }
    end

    def scan_class(name)
      row = @classes.fetch(name)
      if row['super']
        parent = row['super'].is_a?(Integer) ? @by_id[row['super']] : row['super']
        parent ? add_class(parent, "superclass of #{name}") : problem("missing superclass of #{name}", nil, nil)
      end
      (Array(row['includes']) + Array(row['prepends']) + [row['singleton_class']]).compact.each do |ancestor|
        add_class(ancestor, "ancestor/singleton of #{name}")
      end
      # Namespace constants and class variables are entered by named reads,
      # not merely because Object is an ancestor.
      row.each { |key, value| walk_refs(value, "class #{name}.#{key}") unless %w[constants class_variables].include?(key) }
      Array(@mapping_sources_by_owner[name]).each do |mapping|
        selector = mapping['mapping']; id = mapping['target_irep']
        if id.is_a?(Integer) && id >= 0
          add_mapping_provenance(selector, source: mapping['source'], category: 'class_owner_retention',
            reason: "owner #{name} is retained; scan_class retains all mappings for this owner")
          add_record(id, "method #{selector}", provenance: 'class_owner_method_body')
        end
      end
      @snapshot.fetch('method_native_aliases', {}).each do |selector, native_alias|
        next unless selector.split('#', 2).first == name
        add_class(native_alias['owner'], "native alias #{selector}") if native_alias.is_a?(Hash) && native_alias['owner']
      end
    end

    def scan_record(id)
      record = @ireps.fetch(id)
      Array(@snapshot.fetch('irep_nesting', {})[id.to_s]).each { |name| add_class(name, "lexical nesting of IREP #{id}") }
      record.fetch('children', []).each { |child| add_record(child, "potentially executed child of IREP #{id}", anchor: true, execute: true, provenance: 'child_irep') }
      record.fetch('instructions', []).each do |ins|
        op = ins['op']; args = ins.fetch('args', []); symbols = record.fetch('symbols', [])
        unless @supported.include?(op)
          problem("unsupported instruction #{op}", record, ins); next
        end
        fixed = ins.dig('core_fixed', 'id'); add_record(fixed, "fixed target from #{id}", anchor: true, execute: true, provenance: 'fixed_helper_anchor') if fixed
        if WORLD_MUTATIONS.include?(op)
          problem("mutable class/method world #{op}", record, ins)
        end
        selector = GenericReachability::SENDS.include?(op) ? symbols[args[1]] : GenericReachability::IMPLICIT[op]
        if selector && BARRIERS.include?(selector)
          problem("dynamic class/reference barrier #{selector}", record, ins)
        end
        if selector && GenericReachability::REFLECTION.include?(selector)
          problem("unmodeled reflective execution #{selector}", record, ins)
        end
        if %w[GETCONST GETMCNST GETCV].include?(op)
          named_read(symbols[args[1]], op == 'GETCV' ? 'class_variables' : 'constants', record, ins)
        end
        if (op == 'HASH' && args[1].to_i.positive?) || %w[HASHADD HASHCAT].include?(op)
          problem("unmodeled Hash key callback effects #{op}", record, ins)
        end
        if selector
          if (scope = exact_integer_equality_scope(record, ins))
            @selector_scope_evidence << scope
            add_class('Integer', "proven exact receiver for #{selector} at IREP #{id} PC #{ins['pc']}")
            # Exact operand classes do not prove that Integer#== is native:
            # saved redefinitions and prepended owners still execute Ruby.
            key=Array(local_lookup('Integer','==')).first
            if key
              add_class(key.split('#',2).first,"exact Integer equality lookup #{key}")
              target=@snapshot.fetch('methods',{}).fetch(key){@snapshot.fetch('core_methods',{})[key]}
              add_record(target,"exact Integer equality override #{key}",execute:true) if target.is_a?(Integer)&&target>=0
            end
            next
          end
          exact = @receiver_dispatch_sites[[id, ins['pc']]]
          if exact
            direct, callbacks = exact
            direct.each do |key|
              target_entry = selected_mapping_entry(key)
              target = target_entry && target_entry['target_irep']
              next unless target.is_a?(Integer) && target >= 0
              add_class(key.split('#', 2).first, "receiver-dispatched execution candidate #{key} from #{id}")
              add_mapping_provenance(key, source: target_entry['source'], category: 'direct_dispatch',
                reason: "exact receiver lookup at IREP #{id} PC #{ins['pc']}")
              add_record(target, "receiver-dispatched execution candidate #{key}", execute: true, provenance: 'direct_dispatch')
            end
            # Direct targets and callback selector catalogs are kept as
            # separate categories because native callbacks use other values.
            callback_candidates = ['method_missing'] + callbacks
            callback_candidates << 'to_proc' if %w[SENDB SSENDB].include?(op)
            callback_candidates.uniq.each do |candidate|
              Array(@by_selector[candidate]).each do |key|
                mapping = selected_mapping_entry(key)
                next unless mapping
                target = mapping['target_irep']
                add_class(key.split('#', 2).first, "callback execution candidate #{candidate} from #{id}")
                add_mapping_provenance(key, source: mapping['source'], category: 'native_callback',
                  reason: "callback selector #{candidate} at IREP #{id} PC #{ins['pc']}")
                add_record(target, "callback execution candidate #{key}", execute: true, provenance: 'native_callback') if target.is_a?(Integer) && target >= 0
              end
            end
            @selector_scope_evidence << {'irep'=>id, 'pc'=>ins['pc'], 'selector'=>selector,
              'receiver_dispatch_mappings'=>direct.sort, 'callback_selectors_retained'=>callbacks.sort,
              'evidence'=>'local finite receiver fact with snapshot lookup targets; callbacks retain all owners'}
          else
            selectors = [selector, 'method_missing'] + Array(GenericReachability::NATIVE_CALLBACKS[selector])
            selectors << 'to_proc' if %w[SENDB SSENDB].include?(op)
            selectors.uniq.each do |candidate|
              Array(@by_selector[candidate]).each do |key|
                mapping = selected_mapping_entry(key)
                next unless mapping
                target = mapping['target_irep']
                add_class(key.split('#', 2).first, "static execution candidate #{candidate} from #{id}")
                category = if candidate == selector
                  'unknown_frontier_dispatch'
                elsif candidate == 'method_missing'
                  'method_missing_callback'
                else
                  'native_callback'
                end
                add_mapping_provenance(key, source: mapping['source'], category: category,
                  reason: "unrefined selector #{candidate} at IREP #{id} PC #{ins['pc']} expands to all owners")
                add_record(target, "static execution candidate #{key}", execute: true, provenance: category) if target.is_a?(Integer) && target >= 0
              end
            end
          end
        end
        if op == 'SUPER'
          problem('super dispatch requires owner/caller context', record, ins)
        end
      end
    end

    # A cheap straight-line pass tracks only fresh local allocations and
    # immediate scalar values. It deliberately skips CFG/exception records
    # and never infers constants, ordinary method self, aliases, or values
    # crossing calls.
    def receiver_dispatch_sites(_entry)
      result = Hash.new { |hash, key| hash[key] = [Set.new, Set.new] }
      branch_ops=%w[JMP JMPUW JMPIF JMPNOT JMPNIL]
      inspected=0; narrowed=0; literal_sites=0; skipped_control_ireps=0
      @ireps.each do |id, record|
        facts={}
        if record.fetch('instructions',[]).any? { |ins| branch_ops.include?(ins['op']) } ||
            !Array(record['catch_handlers']).empty?
          skipped_control_ireps+=1
          inspected+=record.fetch('instructions',[]).length
          next
        end
        record.fetch('instructions', []).each do |ins|
          inspected+=1
          op=ins['op']; args=ins.fetch('args',[]); symbols=record.fetch('symbols',[])
          selector=GenericReachability::SENDS.include?(op) ? symbols[args[1]] : GenericReachability::IMPLICIT[op]
          receiver_register=selector && !op.start_with?('SSEND') ? args[0] : nil
          receiver_class=receiver_register && facts[receiver_register]
          if selector && receiver_class && !BARRIERS.include?(selector) && !GenericReachability::REFLECTION.include?(selector)
            keys=local_lookup(receiver_class,selector)
            unless !keys || keys.empty?
              result[[id,ins['pc']]][0].merge(keys)
              result[[id,ins['pc']]][1].merge(Array(GenericReachability::NATIVE_CALLBACKS[selector]))
              narrowed+=1; literal_sites+=1 if facts[receiver_register]
            end
          end
          # Calls are analyzed at their instruction, then invalidate every
          # fresh-object fact so user code cannot attach singleton behavior or
          # otherwise let a previously local receiver escape and change.
          if selector
            facts.clear
            next
          end
          case op
          when 'ENTER' then facts.clear
          when 'NOP' then next
          when 'MOVE'
            dest,source=args
            facts[dest]=facts[source] if facts.key?(source)
            facts.delete(dest) unless facts.key?(source)
          when 'STRING'
            facts[args[0]]='String'
          when 'ARRAY','ARRAY2'
            facts.delete(args[0])
            facts[args[0]]='Array' unless ins['app_collection_site']
          when 'HASH'
            facts.clear
            facts[args[0]]='Hash'
          when 'LOADI__1','LOADI_0','LOADI_1','LOADI_2','LOADI_3','LOADI_4','LOADI_5','LOADI_6','LOADI_7','LOADI8','LOADINEG','LOADI16','LOADI32'
            facts[args[0]]='Integer'
          when 'LOADNIL' then facts[args[0]]='NilClass'
          when 'LOADTRUE' then facts[args[0]]='TrueClass'
          when 'LOADFALSE' then facts[args[0]]='FalseClass'
          else
            # Any control flow, unknown write, or operation that can change
            # object identity ends this local straight-line proof region.
            facts.clear
          end
        end
      end
      @receiver_dispatch_analysis={'local_analysis_complete'=>true,'mode'=>'local-literal-only',
        'fallback'=>'unknown, escaped, or control-flow values retain all-owner expansion',
        'irep_count'=>@ireps.length,'instruction_count'=>inspected,'narrowed_sites'=>narrowed,
        'literal_receiver_sites'=>literal_sites,
        'control_ireps_skipped'=>skipped_control_ireps,
        'whole_program_cfg_refinement'=>false,
        'constant_policy'=>'unknown','native_callback_policy'=>'all class owners'}
      result.transform_values { |direct, callbacks| [direct.to_a, callbacks.to_a] }
    end

    # Conservative Ruby method lookup for a known owner. Returning nil is safe:
    # scan_record then keeps the complete selector catalog.
    def local_lookup(owner, method, seen=[])
      return [] unless owner && !seen.include?(owner)
      seen=seen+[owner]
      row=@classes[owner] || {}
      Array(row['prepends']).each do |name|
        found=local_lookup(name,method,seen); return found unless found == []
      end
      key="#{owner}##{method}"
      return [key] if @all_method_keys.include?(key)
      # A native implementation at this class is a lookup terminus. Do not
      # fall through to includes/ancestors when the snapshot omits a body.
      return nil if NativeEquality::OWNERS.fetch(method, []).include?(owner)
      Array(row['includes']).each do |name|
        found=local_lookup(name,method,seen); return found unless found == []
      end
      parent_id=row['super']
      parent=@classes.find { |_name,candidate| candidate['id']==parent_id }&.first
      local_lookup(parent,method,seen)
    end

    # A deliberately narrow straight-line fact transfer. It only accepts the
    # compiler-owned Array#length core operation (whose guest implementation
    # returns the host Array#length Integer) plus an immediate integer load.
    # Every other instruction invalidates the proof. This is candidate
    # selection evidence only; the separate callback-contract gate still
    # controls whether pruning may be authorized.
    def exact_integer_equality_scope(record, instruction)
      return unless instruction['op'] == 'EQ'
      return unless Array(record['catch_handlers']).empty?
      return if record.fetch('instructions',[]).any? { |ins| %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op']) }
      index = record.fetch('instructions').index(instruction)
      return unless index
      facts = {}
      record['instructions'][0...index].each do |ins|
        op = ins['op']; args = ins.fetch('args', [])
        case op
        when 'ENTER'
          facts.clear
        when 'NOP'
          next
        when 'LOADI__1', 'LOADI_0', 'LOADI_1', 'LOADI_2', 'LOADI_3', 'LOADI_4', 'LOADI_5', 'LOADI_6', 'LOADI_7', 'LOADI8', 'LOADINEG', 'LOADI16', 'LOADI32'
          facts[args[0]] = 'Integer'
        when 'MOVE'
          facts[args[0]] = facts[args[1]]
        when 'SEND', 'SEND0', 'SSEND', 'SSEND0'
          operation = ins['core_operation']
          catalog_entry = operation && CoreOperations::CATALOG[operation]
          symbol = record.fetch('symbols', [])[args[1]]
          trusted_length = operation == '__core_array_length' &&
            catalog_entry == ['Array', 'length', 0, 'read', []] && symbol == 'length' &&
            @snapshot.fetch('irep_owners', {})[record['id'].to_s] == 'Array' &&
            @snapshot.fetch('core_methods', {}).values.include?(record['id']) &&
            op.end_with?('0')
          facts[args[0]] = trusted_length ? 'Integer' : nil
        else
          # Unknown writes, control flow, block entry, or side effects break
          # this tiny proof instead of attempting a partial CFG analysis.
          return
        end
      end
      left, right = instruction.fetch('args').first, instruction.fetch('args').first + 1
      return unless facts[left] == 'Integer' && facts[right] == 'Integer'
      return unless NativeEquality::OWNERS.fetch('==', []).include?('Integer')
      {
        'irep' => record['id'], 'pc' => instruction['pc'],
        'selector' => '==', 'receiver_class' => 'Integer',
        'operand_classes' => ['Integer', 'Integer'],
        'evidence' => 'compiler-owned __core_array_length result + LOADI immediate; native Integer#== owner'
      }
    end

    def named_read(name, field, record, ins)
      unless name.is_a?(String)
        problem('non-static constant/class-variable name', record, ins); return
      end
      found = false
      @classes.each_value do |metadata|
        values = metadata.fetch(field, {})
        next unless values.key?(name)
        found = true; walk_refs(values[name], "#{field} #{name} from IREP #{record['id']}")
      end
      if field == 'constants'
        # The runtime constant resolver also exposes the qualified class
        # catalog, including builtin error classes added by the generator.
        @classes.each_key do |class_name|
          next unless class_name == name || class_name.split('::').last == name
          next if class_name.start_with?('SingletonClass:')
          found = true; add_class(class_name, "class catalog constant #{name} from IREP #{record['id']}")
        end
        Array(@snapshot.dig('source_loader', 'autoloads')).each do |descriptor|
          next unless descriptor['name'] == name
          found = true
          target = @snapshot.dig('source_loader', 'source_roots', descriptor['path'])
          if target.is_a?(Integer)
            problem("autoload target execution semantics unverified for #{name}", record, ins)
            add_record(target, "autoload #{name}", anchor: true, execute: true)
          else
            problem("unresolved autoload #{name}", record, ins)
          end
        end
      end
      problem("unresolved named #{field} #{name}", record, ins) unless found
    end
  end
end
