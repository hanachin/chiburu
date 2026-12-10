require_relative 'rbs_dispatch_interface_scope'
require_relative 'core_implementation_rbs'
require_relative 'auxiliary_execution_dependencies'
# frozen_string_literal: true
require_relative 'entry_receiver_seed'
require_relative 'self_receiver_alias'
require_relative 'finite_interpolation_flow'
require_relative 'array_block_self_relation'
require_relative 'field_block_self_relation'
require_relative 'native_send_receiver_projection'
require 'digest'
require 'json'
require 'set'
require_relative 'analysis_demand_sites'
require_relative 'lexical_super_context'
require_relative 'generic_reachability'
require_relative 'opcodes'
require_relative 'demand_receiver_retention_adapter'
require_relative 'native_runtime_edge_audit'
require_relative 'native_selector_role_partition_v122'
require_relative 'runtime_source_loader_boundary'
require_relative 'ruby_reentry_contracts'
require_relative 'callable_body_closure'
require_relative 'callable_scope_semantic_pins'
require_relative 'closure_values'
require_relative 'native_values'
require_relative 'receiver_dispatch_context'
require_relative 'constructor_receiver_flow'
require_relative 'native_self_class_result'
require_relative 'native_block_conversion'
require_relative 'native_callback_receivers'
require_relative 'native_proc_composition'
require_relative 'native_callback_catalog'
require_relative 'native_ruby_lookup_success'
require_relative 'absent_constant_prefix'
require_relative 'current_method_block_query'
require_relative 'strict_method_arity_prefix'
require_relative 'captured_method_context_union'
require_relative 'live_captured_symbol_flow'
require_relative 'private_rest_symbol_flow'
require_relative 'private_rest_prefix_flow'
require_relative 'private_rest_array_scope'
require_relative 'private_keyword_forwarding_flow'
require_relative 'method_value_flow'
require_relative 'receiver_argument_context_union'
require_relative 'saved_native_method_dispatch'
require_relative 'block_argument_flow'
require_relative 'classref_dispatch_context'
require_relative 'native_lifecycle_activation_contracts'
require_relative 'method_entry_name_flow'
require_relative 'argument_prefix_relations'
require_relative 'fixed_required_symbol_flow'
require_relative 'rbs_analysis_cache'
require_relative 'native_empty_send_target'
require_relative 'ordinary_first_argument_flow'
require_relative 'packed_positional_first_argument_flow'
require_relative 'fact_effects'
require_relative 'native_method_missing_contracts'
require_relative 'native_eval_wrapper_effects'
require_relative 'native_constant_mutation_effects'
require_relative 'native_typed_enumerator_flow'
require_relative 'native_opcode_symbol_effects'
require_relative 'metadata_enumeration_effects'
require_relative 'native_clone_receiver_flow'
require_relative 'rescue_receiver_flow'
require_relative 'rbs_field_receiver_flow'
require_relative 'native_instance_type_result'
require_relative 'opcode_register_effects'
require_relative 'method_implementation_root_scope'
require_relative 'fresh_array_hashcat_name_flow'
require_relative 'typed_call_relations'
require_relative 'native_class_equality_guard'
require_relative 'frozen_symbol_block_relation'
require_relative 'native_copy_activation_contracts'
require_relative 'native_method_metadata_use'
require_relative 'rbs_block_body_flow'
require_relative 'entry_predicate_scope'

module ChiburuPrototype
  # A dispatch-only may-call closure. It deliberately does not depend on
  # receiver type/effect inference and is not compiler authorization. Its
  # output is a conservative candidate set; source-bound native callback
  # coverage is a separate input so an unreviewed callback catalog can never
  # silently authorize body removal.
  class SelectorExecutionClosure
    VERSION = 'selector-execution-closure-v3'
    TOP = Object.new.freeze
    # STOP is a no-op in the full-direct interpreter and falls through like
    # NOP. Treating it as a terminator would omit later dispatches/producers.
    TERMINATORS = %w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK].freeze
    BRANCHES = %w[JMP JMPIF JMPNOT JMPNIL JMPUW].freeze
    SENDS = GenericReachability::SENDS
    DYNAMIC_SENDS = GenericReachability::DYNAMIC_SENDS
    REFLECTION_ALL = %w[methods singleton_methods instance_methods public_methods private_methods
      protected_methods public_instance_methods private_instance_methods protected_instance_methods
      constants global_variables class_variables instance_variables all_symbols].freeze
    REFLECTION_NAMED = %w[method instance_method singleton_method public_method].freeze
    WORLD_MUTATIONS = GenericReachability::MUTABLE_WORLD
    CONSTANT_WORLD_MUTATIONS = %w[const_set remove_const autoload].freeze
    NATIVE_WIDEN_CATEGORIES = %w[native_callback_coverage native_reentry native_runtime_reentry
      native_runtime_audit native_runtime_selector native_extension].freeze
    PRESERVE = %w[NOP JMP JMPIF JMPNOT JMPNIL JMPUW ENTER KEYEND RAISEIF
      MATCHERR DEBUG RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK STOP].freeze
    SEND_LIKE = %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    MAX_FINITE_NAMES = 16
    MAX_NAME_CONTEXTS_PER_IREP = 256
    # These facts deliberately separate an Array's immutable physical kind
    # from its mutable contents. Callback boundaries may invalidate the
    # selector prefix while retaining the fact that the same value remains
    # an Array.
    ArrayKindFact = Struct.new(:token, keyword_init: true)
    ArrayNamePrefix = Struct.new(:token, :has_first, :first_names, :second_present, :second_names, :exact_length, keyword_init: true)
    NIL_NAME_FACT = Object.new.freeze

    def initialize(snapshot, runtime_edge_audit: nil, compiler_context: nil,
                   runtime_edge_inventory: nil, ruby_reentry_authority: nil,
                   max_steps: 1_000_000, rbs_paths: RbsNormalReturnContracts.configured_paths,
                   inline_rbs_paths: RbsTypeContracts::BUILTIN_INLINE_PATHS,
                   rbs_cache_dir: ENV['CHIBURU_RBS_ANALYSIS_CACHE'])
      @rbs_analysis_cache = RbsAnalysisCache.new(directory: rbs_cache_dir) if rbs_cache_dir && !rbs_cache_dir.empty?
      @ruby_reentry_authority = ruby_reentry_authority ||
        RubyReentryContracts.authenticate_current_core_snapshot(snapshot)
      @core_implementation_type_selection=CoreImplementationRbs.selection(snapshot,
        base:inline_rbs_paths,authority:@ruby_reentry_authority)
      inline_rbs_paths=@core_implementation_type_selection.paths
      @core_implementation_types_bound=!@core_implementation_type_selection.bindings.empty?
      @rbs_normal_returns = RbsNormalReturnContracts.new(paths:rbs_paths,inline_paths:inline_rbs_paths)
      @rbs_type_contracts = @rbs_normal_returns.type_contracts
      @core_implementation_type_source=@core_implementation_type_selection.bindings.first
      @snapshot = snapshot
      @records = snapshot.fetch('ireps').to_h { |row| [row.fetch('id'), row] }
      @app_methods = snapshot.fetch('methods', {})
      @core_methods = snapshot.fetch('core_methods', {})
      @objects_by_id = snapshot.fetch('objects', []).filter_map do |row|
        [row['id'], row] if row.is_a?(Hash) && row['id'].is_a?(Integer)
      end.to_h
      @method_closures = snapshot.fetch('method_closures', {})
      @symbol_names = snapshot.fetch('symbols', []).each_with_object({}) do |row, names|
        names[row['id']] = row['name'] if row.is_a?(Hash) && row['id'].is_a?(Integer) && row['name'].is_a?(String)
      end
      @lexical_parent = {}
      @records.each_value do |record|
        record.fetch('children', []).each do |child_id|
          next unless child_id.is_a?(Integer)
          if @lexical_parent.key?(child_id) && @lexical_parent[child_id] != record['id']
            @lexical_parent[child_id] = TOP
          else
            @lexical_parent[child_id] = record['id']
          end
        end
      end
      @cell_lexical_slots = Hash.new { |hash, key| hash[key] = Set.new }
      @objects_by_id.each_value do |object|
        next unless object['kind'] == 'Env' && object['scope_irep'].is_a?(Integer)
        object.fetch('cells', []).each do |slot, cell_ref|
          next unless slot.is_a?(Integer) && cell_ref.is_a?(Hash) && cell_ref['ref'].is_a?(Integer)
          @cell_lexical_slots[cell_ref['ref']] << [object['scope_irep'], slot]
        end
      end
      @setupvar_targets = []
      @setupvar_targets_complete = true
      @records.each_value do |record|
        record.fetch('instructions', []).each do |instruction|
          next unless instruction['op'] == 'SETUPVAR'
          args = instruction.fetch('args', [])
          index = args[1]
          level = args[2]
          target_scope = @lexical_parent[record['id']]
          if !index.is_a?(Integer) || !level.is_a?(Integer) || level.negative? || target_scope == TOP || target_scope.nil?
            @setupvar_targets_complete = false
            next
          end
          level.times do
            target_scope = target_scope == TOP ? TOP : @lexical_parent[target_scope]
          end
          if target_scope == TOP || target_scope.nil?
            @setupvar_targets_complete = false
          else
            @setupvar_targets << [[target_scope, index], record['id'], instruction['pc']]
          end
        end
      end
      @cell_stability_cache = {}
      @maps = [['app_methods', @app_methods], ['core_methods', @core_methods]]
      @entries = @maps.flat_map do |source, methods|
        methods.map { |mapping, target| {'source'=>source,'mapping'=>mapping,'target_irep'=>target} }
      end
      @entries_by_selector = @entries.group_by { |row| row['mapping'].split('#', 2).last }
      @all_target_ids = @entries.filter_map { |row| valid_irep_id(row['target_irep']) }.uniq.sort
      @receiver_dispatch_context = ReceiverDispatchContext.new(snapshot)
      @classref_dispatch_context = ClassRefDispatchContext.new(snapshot)
      @runtime_edge_audit_input_present = !runtime_edge_audit.nil? || !runtime_edge_inventory.nil?
      @compiler_context = compiler_context
      @runtime_edge_audit = nil
      @runtime_edge_audit_validation = {'attempted'=>@runtime_edge_audit_input_present,
        'validated_for_compiler_context'=>false,'reason'=>'no in-process audit Result or compiler context supplied'}
      if runtime_edge_audit && compiler_context &&
          defined?(ChiburuPrototype::NativeRuntimeEdgeAudit::Result) &&
          runtime_edge_audit.instance_of?(ChiburuPrototype::NativeRuntimeEdgeAudit::Result) &&
          compiler_context.instance_variable_get(:@snapshot).equal?(snapshot)
        begin
          valid = runtime_edge_audit.validate_for_compiler_context(
            generator: compiler_context, snapshot: snapshot,
            emitted_wat: runtime_edge_audit.emitted_wat)
          if valid == true
            @runtime_edge_audit = runtime_edge_audit
            @runtime_edge_audit_validation = {'attempted'=>true,
              'validated_for_compiler_context'=>true,
              'reason'=>'actual immutable NativeRuntimeEdgeAudit::Result is bound to this compiler context'}
          else
            @runtime_edge_audit_validation = {'attempted'=>true,
              'validated_for_compiler_context'=>false,
              'reason'=>'NativeRuntimeEdgeAudit Result did not validate against exact generator, snapshot, source, environment, and WAT'}
          end
        rescue StandardError, SystemStackError => error
          @runtime_edge_audit_validation = {'attempted'=>true,
            'validated_for_compiler_context'=>false,
            'reason'=>"NativeRuntimeEdgeAudit validation failed closed: #{error.class}"}
        end
      elsif @runtime_edge_audit_input_present
        @runtime_edge_audit_validation = {'attempted'=>true,
          'validated_for_compiler_context'=>false,
          'reason'=>'serialized, wrong-class, missing-context, or mismatched-snapshot inventory rejected'}
      end
      @max_steps = max_steps
      @callable_body_closure = CallableBodyClosure.new(@snapshot)
      @callable_semantic_source_pins = CallableScopeSemanticPins.verify(generator: compiler_context)
      @callable_instruction_scope_enabled = @runtime_edge_audit_validation['validated_for_compiler_context'] == true &&
        @runtime_edge_audit&.entry_contract == 'host_call_json_env' &&
        @callable_semantic_source_pins['supported'] == true
      @callable_instruction_scopes = {}
      @fact_effect_source_profile = nil
      @fact_effect_runtime_bound = false
      @fact_effect_loss_counts = Hash.new(0)
      @fact_effect_loss_samples = []
      @fact_effect_loss_total = 0
      @fact_effect_unknown_count = 0
      @fact_effect_normal_count = 0
      @fact_effect_exception_count = 0
      @fact_effect_runtime_conditions = {}
    end

    def analyze
      validate_core_implementation_types!
      # A prior run's reachable rows are only valid for its exact snapshot and
      # source-bound entry contract. Recompute them for every analysis call.
      @callable_instruction_scopes = {}
      @typed_call_relations_for_analysis = nil
      @rbs_interface_callback_keys = Set.new
      @rbs_interface_callback_events = []
      @typed_call_relation_forward_events = []
      @native_empty_send_gate=nil
      @native_empty_send_events=[]
      @typed_call_relation_forward_keys = Set.new
      @typed_call_relation_forward_event_overflow_count = 0
      @fact_invalidation_receipts = []
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @queue = []
      @queued = Set.new
      @processed_contexts = Set.new
      @processed_owner_contexts = []
      @processed_work_contexts = []
      @context_counts = Hash.new(0)
      @receiver_argument_groups = {}
      @observed_entry_contexts = Hash.new { |hash, id| hash[id] = Set.new }
      @receiver_argument_union_stats = Hash.new(0)
      @shared_context_ireps = Set.new
      if ReceiverArgumentContextUnion.reviewed?
        @entries.group_by { |row| row['target_irep'] }.each do |id, rows|
          @shared_context_ireps << id if rows.map { |r| r['mapping'] }.uniq.length >=
            ReceiverArgumentContextUnion.declaration.fetch('minimum_shared_mapping_count')
        end
      end
      @world_epoch = 0
      @world_facts_invalidated = false
      @constant_facts_invalidated = false
      @constant_mutation_effect_gate = nil
      @typed_enumerator_flow_gate = nil
      @opcode_symbol_effect_gate = nil
      @call_frame_effect_gate = nil
      @native_block_conversion_gate = nil
      @native_block_conversion_events = []
      @method_mapping_context_cache = nil
      @captured_method_context_groups = []
      @self_class_result_gate = nil
      @self_class_result_disabled = false
      @native_proc_composition_activated = false
      @native_proc_composition_events = []
      @native_proc_composition_pending = Set.new
      @native_callback_root_replayed = false
      @native_untyped_selector_roots = Set.new
      @native_callback_catalog_events = []
      @opcode_symbol_effect_events = []
      @constant_mutation_events = []
      @constant_mutation_event_keys = Set.new
      @retained = Set.new
      @mapping_events = []
      @dispatch_events = []
      @world_mutation_events = []
      @native_eval_wrapper_effect_gate = nil
      @native_eval_wrapper_effect_events = []
      @native_eval_wrapper_effect_event_keys = Set.new
      @metadata_enumeration_effect_assessment = nil
      @metadata_enumeration_effect_events = []
      @metadata_enumeration_effect_event_keys = Set.new
      @native_clone_receiver_flow = nil
      @native_clone_receiver_flow_profile = nil
      @native_clone_receiver_flow_gate = nil
      @native_class_equality_guard = NativeClassEqualityGuard.new(@snapshot)
      @frozen_symbol_block_relation = FrozenSymbolBlockRelation.new(@snapshot, type_contracts: @rbs_type_contracts)
      @typed_block_relation_events = []
      @native_copy_inventory = {'enabled'=>false}
      @native_copy_deferred = []
      @native_copy_activations = []
      @native_clone_receiver_flow_results = {}
      @native_clone_receiver_flow_events = []
      @native_clone_receiver_flow_event_keys = Set.new
      @native_clone_receiver_flow_site_proofs = []
      @widen_events = []
      @widen_keys = Set.new
      @edge_parent = {}
      @active_work_context = nil
      @lexical_super_mapping_cache = {}
      @lexical_super_alias_pairs = LexicalSuperContext.alias_pairs(@snapshot)
      @first_widen = nil
      @first_non_native_widen = nil
      @first_dynamic_widen = nil
      @catalog_mappings_retained = false
      @visited_sites = 0
      @step_count = 0
      @analysis_failed = false
      @owner_refinement_disabled = false
      @native_producer_contracts_bound = nil
      @fact_effect_loss_counts = Hash.new(0)
      @fact_effect_loss_samples = []
      @fact_effect_loss_total = 0
      @fact_effect_unknown_count = 0
      @fact_effect_normal_count = 0
      @fact_effect_exception_count = 0
      @fact_effect_runtime_conditions = {}
      @native_lifecycle_events = []
      @native_lifecycle_deferred = []
      @native_lifecycle_inventory = nil
      @native_lifecycle_activation_enabled = false
      @native_lifecycle_activation_gate = {}
      @constructor_owner_proof_events = []
      @constructor_owner_proof_event_keys = Set.new
      @rbs_symbol_return_events = []
      @rbs_block_return_events = []
      @array_block_self_events = []
      @array_block_self_relation = nil
      @field_block_self_events = []
      @rbs_class_field_results = {}
      @rbs_class_field_flow = nil
      @field_block_self_relation = nil
      @rbs_keyword_yield_events = []
      @rbs_keyword_yield_relation = nil
      @finite_interpolation_flow = nil
      @keyword_protocol_runtime_bound = nil
      @entry_predicate_events = []
      @entry_predicate_scope = nil
      @rbs_symbol_return_event_keys = Set.new
      @fixed_block_argument_events = []
      @fixed_block_argument_event_keys = Set.new
      @private_keyword_forwarding_results = {}
      @native_method_missing_inventory = nil
      @native_method_missing_root_skipped = false
      @native_method_missing_seed_events = []
      @native_method_missing_seed_event_keys = Set.new
      @native_method_missing_activation_gate = {}
      @native_selector_role_partition_v122 = nil
      @constructor_receiver_flow = nil
      @constructor_receiver_flow_results = {}
      @block_argument_flow = BlockArgumentFlow.new(@snapshot)
      @block_presence_scope_results = {}
      @block_presence_events = []
      @block_presence_dispatch_cache = {}
      @classref_block_operand_proofs = {}
      @method_implementation_root_scope = nil
      @method_implementation_root_omissions = {'saved_closure'=>[], 'method_descriptor'=>[]}
      @fresh_array_hashcat_profile = nil
      @fresh_array_hashcat_events = []
      @fresh_array_hashcat_event_keys = Set.new
      @callback_array_kind_events = []
      @callback_array_kind_event_keys = Set.new
      refresh_runtime_edge_audit_validation!
      refresh_runtime_source_loader_boundary!
      @fact_effect_source_profile = FactEffects.source_profile
      @fact_effect_runtime_bound = fact_effect_runtime_bound?
      # The snapshot is mutable during staged diagnostics. Rebuild the graph
      # for each run so a previous analysis cannot reuse ancestry caches after
      # class/include/prepend metadata has changed.
      @receiver_dispatch_context = ReceiverDispatchContext.new(@snapshot)
      @classref_dispatch_context = ClassRefDispatchContext.new(@snapshot)
      @constructor_receiver_flow = ConstructorReceiverFlow.new(@snapshot,
        source_profile: @fact_effect_source_profile,
        runtime_bound: @fact_effect_runtime_bound == true,
        setupvar_targets: @setupvar_targets,
        setupvar_targets_complete: @setupvar_targets_complete,
        rbs_normal_returns: @rbs_normal_returns)
      @ruby_reentry_events = []
      @root_lookup = nil
      @root_native_methods = []
      unless catalog_valid?
        @analysis_failed = true
        @widen_events << {'site'=>{},'category'=>'catalog_validation',
          'reason'=>'method map or IREP catalog is malformed; retain all records and mappings'}
      end
      initialize_native_producer_closure
      initialize_native_method_missing_activation
      initialize_native_lifecycle_activation
      @native_copy_inventory = NativeCopyActivationContracts.project(audit:@runtime_edge_audit,
        generator:@compiler_context,snapshot:@snapshot,lifecycle_inventory:@native_lifecycle_inventory)
      @auxiliary_execution_dependencies=AuxiliaryExecutionDependencies.assess(snapshot:@snapshot,
        audit:@runtime_edge_audit,generator:@compiler_context,authority:@ruby_reentry_authority)
      if AuxiliaryExecutionDependencies.closed?(@auxiliary_execution_dependencies)
        @retained.merge(@auxiliary_execution_dependencies['fixed_retention_ids'])
        @retained.merge(@auxiliary_execution_dependencies['enum_retention_ids'])
      end
      roots = execution_roots
      seed_audited_native_selector_edges
      if native_producer_contracts_bound?
        @native_producer_families.each_value do |family|
          family['retained_selectors'].to_a.each do |name|
            native_only = @saved_native_method_gate['enabled'] == true &&
              SavedNativeMethodDispatch.exclusively_native?(name, family['producers'])
            add_native_selector_root(name, native_only: native_only)
          end
        end
        implicit_native_enumerator_selectors.each do |name|
          next if AuxiliaryExecutionDependencies.closed?(@auxiliary_execution_dependencies)
          context = typed_enumerator_flow_gate['enabled'] == true ?
            @receiver_dispatch_context.for_mapping("Hash##{name}") : nil
          add_native_selector_root(name, receiver_context: context)
        end
      end
      roots.each do |id, reason, name_context, self_context, lexical_super_names|
        enqueue(id, nil, reason, root: true, name_context: name_context,
          self_context: self_context, lexical_super_names: lexical_super_names ||
            (reason == 'root application call entry' ? lexical_super_mapping_names(id) : nil))
        if reason == 'root application call entry'
          winner = @root_lookup && @root_lookup['winner']
          @entries.each do |row|
            next unless winner && row['source'] == winner['source'] && row['mapping'] == winner['mapping'] && row['target_irep'] == id
            @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], id],
              'selector'=>'call','site'=>nil,'reason'=>'root application call entry'}
          end
        end
      end
      if roots.empty?
        widen(nil, nil, 'no execution roots were found; retain all mappings', category: 'root')
      end
      @root_native_methods.uniq.each do |root_method|
        selector = root_method['selector']
        if selector == 'method_missing'
          record_method_missing_seed_event(nil, nil, nil,
            'saved native Method/UnboundMethod target explicitly invokes method_missing with caller argv',
            status:'top_explicit_native_method_missing_entry')
        end
        native_alias_producer_origins(selector)
        activate_native_proc_composition(selector, reason:'saved native Method root')
        if selector == 'new'
          activate_native_lifecycle_for_new(nil, nil,
            'saved native Method/UnboundMethod value targets new',
            producer_kind: 'saved_native_method_new')
        elsif selector == 'exception'
          activate_native_exception_lifecycle(nil, nil,
            'saved native Method/UnboundMethod value targets exception',
            producer_kind: 'saved_native_method_exception')
        end
        if NativeConstantMutationEffects::SELECTORS.include?(selector) && constant_mutation_classification_enabled?
          record_constant_mutation(selector, route: 'saved_native_method_root')
        elsif world_mutation_selector?(selector)
          widen(nil, nil, "saved native Method target #{selector} may mutate the method world",
            category: 'world_mutation')
        elsif NativeEvalWrapperEffects.wrapper?(selector)
          record_native_eval_wrapper_effect_event(selector, site: nil,
            route: 'saved_native_method_or_unbound_method_root')
        end
        saved_native_method_ruby_targets(root_method).each do |row|
          id = valid_irep_id(row['target_irep'])
          @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], row['target_irep']],
            'selector'=>selector,'site'=>nil,'reason'=>'saved native Method value target'}
          name_context = method_mapping_name_context(row)
          enqueue_method_entry(id, nil, "saved native Method value selector #{selector}", root: true,
            name_context: name_context, self_context: nil) if id
        end
        callbacks = GenericReachability::NATIVE_CALLBACKS[selector] || []
        callbacks.each do |callback|
          if (coverage=native_callback_catalog_coverage_reason(callback))
            record_native_callback_catalog_coverage(selector,callback,coverage)
            next
          end
          (@entries_by_selector[callback] || []).each do |row|
            id = valid_irep_id(row['target_irep'])
            @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], row['target_irep']],
              'selector'=>callback,'site'=>nil,'reason'=>"declared callback superset for saved native Method #{selector}"}
            name_context = method_mapping_name_context(row)
            enqueue_method_entry(id, nil, "saved native Method callback #{callback}", root: true,
              name_context: name_context, self_context: nil) if id
          end
          add_native_failed_selector_root(callback,
            "saved native Method callback for #{selector}")
        end
        if callbacks.any? && !callback_coverage_authorized?
          causal_root = root_method.merge('reason'=>'saved native Method value')
          widen(nil, nil, "saved native Method #{selector} has unbounded callback source coverage",
            category: 'native_callback_coverage', causal_root: causal_root)
        end
      end

      until @queue.empty? || @analysis_failed
        work = @queue.shift
        @active_work_context = work
        id = work['id']
        name_context = work['name_context']
        first_argument_context = work['first_argument_context']
        block_presence_context = work['block_presence_context']
        self_context = work['self_context']
        work_epoch = work.fetch('world_epoch', @world_epoch)
        context_key = work_context_key(id, name_context, self_context, work_epoch,
          first_argument_context, block_presence_context, work['lexical_super_names'],work['ordinary_method_entry'])
        @queued.delete(context_key)
        if work['union_group'] && @receiver_argument_groups[work['union_group']][:key] != context_key
          @receiver_argument_union_stats['superseded_pending_contexts'] += 1
          next
        end
        next if @processed_contexts.include?(context_key)
        @processed_contexts << context_key
        @processed_work_contexts << {'id'=>id, 'name_context'=>name_context&.dup,
          'first_argument_context'=>duplicate_first_argument_context(first_argument_context),
          'self_context'=>self_context, 'world_epoch'=>work_epoch,
          'block_presence_context'=>block_presence_context,
          'lexical_super_names'=>work['lexical_super_names'],'ordinary_method_entry'=>work['ordinary_method_entry']}
        @context_counts[id] += 1
        if @context_counts[id] > MAX_NAME_CONTEXTS_PER_IREP
          widen(id, nil, 'per-IREP captured-name/self context budget exceeded', category: 'context_budget')
          @analysis_failed = true
          break
        end
        @step_count += 1
        if @step_count > @max_steps
          widen(id, nil, 'execution-closure work budget exceeded', category: 'budget')
          @analysis_failed = true
          break
        end
        record = @records[id]
        unless record
          widen(id, nil, "missing IREP #{id}", category: 'missing_record')
          next
        end
        @retained << id
        if self_context.is_a?(ReceiverDispatchContext::Bound)
          @processed_owner_contexts << {'id'=>id, 'name_context'=>name_context&.dup,
            'first_argument_context'=>duplicate_first_argument_context(first_argument_context),
            'self_context'=>self_context}
        end
        scan_record(record, name_context, self_context, world_epoch: work_epoch,
          first_argument_context: first_argument_context, block_presence_context: block_presence_context)
      end

      @active_work_context = nil
      AuxiliaryExecutionDependencies.validate!(@auxiliary_execution_dependencies,@snapshot,
        audit:@runtime_edge_audit,generator:@compiler_context)
      validate_core_implementation_types!

      unless FactEffects.verify_source_profile(@fact_effect_source_profile)
        @analysis_failed = true
        widen(nil, nil, 'FactEffects source profile changed during selector analysis; retain all catalogs',
          category: 'fact_effect_source_binding')
      end
      hashcat_source_profile = @fresh_array_hashcat_profile&.fetch('local_source_profile', nil)
      if FreshArrayHashcatNameFlow.valid_source_profile?(hashcat_source_profile) &&
          FreshArrayHashcatNameFlow.source_profile != hashcat_source_profile
        @analysis_failed = true
        widen(nil, nil, 'callback Array-kind source profile changed during selector analysis; retain all catalogs',
          category: 'fact_effect_source_binding')
      end

      finalize_native_producer_closure
      finalize_native_clone_receiver_flow!

      if @analysis_failed
        @retained = Set.new(@records.keys)
        @entries.each do |row|
          @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], row['target_irep']],
            'selector'=>row['mapping'].split('#', 2).last,'site'=>nil,'reason'=>'analysis failure retains complete catalog'}
        end
      end

      all_ids = @records.keys.sort
      retained_ids = @retained.to_a.sort
      retained_mappings = @mapping_events.map { |event| event['mapping_entry'] }.uniq
      all_mappings = @entries.map { |row| [row['source'], row['mapping'], row['target_irep']] }.uniq
      candidate_removed_mappings = all_mappings - retained_mappings
      barriers = @widen_events.map { |row| row['reason'] }.uniq
      @manifest = {
        'version'=>VERSION,
        'complete'=>@widen_events.empty? && callback_coverage_authorized? && native_reentry_coverage_authorized?,
        'execution_selector_closure_complete'=>@widen_events.empty?,
        'compiler_connected'=>false,
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'proof_scope'=>'execution may-call closure only; no type, heap, world, effect, or callback-body proof',
        'roots'=>roots.map { |id, reason, name_context, self_context| {'irep'=>id,'reason'=>reason,
          'captured_name_context'=>name_context_manifest(name_context),
          'first_argument_context'=>first_argument_context_manifest(nil),
          'self_context'=>self_context_manifest(self_context)} },
        'retained_ireps'=>retained_ids,
        'auxiliary_execution_dependencies'=>@auxiliary_execution_dependencies,
        'candidate_removed_ireps'=>all_ids-retained_ids,
        'retained_method_mappings'=>retained_mappings.sort,
        'candidate_removed_method_mappings'=>candidate_removed_mappings.sort,
        'metadata_policy'=>'all classes, method descriptors, aliases, visibility, source locations, and map metadata remain intact; these are body-only candidates',
        'dispatch_edges'=>@dispatch_events,
        'world_mutation_events'=>@world_mutation_events,
        'constant_mutation_effects'=>constant_mutation_effects_summary,
        'fact_invalidation_receipts'=>@fact_invalidation_receipts || [],
        'native_copy_activation'=>{'inventory'=>@native_copy_inventory,
          'enabled'=>native_copy_activation_enabled?, 'deferred'=>@native_copy_deferred,
          'activated'=>@native_copy_activations},
        'native_send_arity'=>{'gate'=>@native_empty_send_gate,'events'=>@native_empty_send_events || []},
        'typed_block_relations'=>@typed_block_relation_events,
        'typed_call_relation_candidates'=>typed_call_relations_for_analysis.inventory.merge(
          'forward_events'=>@typed_call_relation_forward_events || [],
          'forward_event_overflow_count'=>@typed_call_relation_forward_event_overflow_count || 0),
        'call_frame_effects'=>@call_frame_effect_gate,
        'saved_native_method_dispatch'=>@saved_native_method_gate,
        'receiver_argument_context_union'=>{'declaration'=>ReceiverArgumentContextUnion.declaration,
          'reviewed'=>ReceiverArgumentContextUnion.reviewed?,
          'eligible_ireps'=>@shared_context_ireps.to_a.sort,
          'group_count'=>@receiver_argument_groups.length,
          'statistics'=>@receiver_argument_union_stats,
          'processed_context_counts'=>@context_counts.sort.to_h},
        'captured_method_context_union'=>{'declaration'=>CapturedMethodContextUnion.declaration,
          'reviewed'=>CapturedMethodContextUnion.reviewed?, 'groups'=>@captured_method_context_groups},
        'native_block_conversion'=>{'gate'=>@native_block_conversion_gate,'sites'=>@native_block_conversion_events},
        'self_class_result'=>{'gate'=>@self_class_result_gate,
          'disabled_by_possible_class_allocation'=>@self_class_result_disabled},
        'opcode_symbol_effects'=>{'gate'=>@opcode_symbol_effect_gate, 'events'=>@opcode_symbol_effect_events},
        'widen_events'=>@widen_events,
        'first_widen'=>@first_widen,
        'first_non_native_widen'=>@first_non_native_widen,
        'first_dynamic_widen'=>@first_dynamic_widen,
        'root_entry_lookup'=>@root_lookup,
        'execution_root_roles'=>method_implementation_root_scope_summary,
        'fresh_array_hashcat_name_flow'=>fresh_array_hashcat_name_flow_summary,
        'fact_effects'=>fact_effects_summary,
        'native_runtime_reentry_coverage'=>native_runtime_reentry_coverage_summary,
        'native_selector_role_partition_v122'=>native_selector_role_partition_v122_summary,
        'native_lifecycle_activation'=>native_lifecycle_activation_summary,
        'native_method_missing_activation'=>native_method_missing_activation_summary,
        'native_eval_wrapper_effects'=>native_eval_wrapper_effects_summary,
        'metadata_enumeration_effects'=>metadata_enumeration_effects_summary,
        'metadata_enumeration_effect_events'=>@metadata_enumeration_effect_events,
        'receiver_value_flow'=>native_clone_receiver_flow_summary,
        'native_producer_closure'=>native_producer_closure_summary,
        'ruby_reentry_contracts'=>ruby_reentry_contract_summary,
        'blockers'=>closure_blockers,
        'native_callback_coverage'=>callback_coverage_summary,
        'runtime_edge_inventory'=>runtime_edge_inventory_summary,
        'runtime_source_loader_boundary'=>@runtime_source_loader_boundary_report,
        'callable_instruction_scope'=>callable_instruction_scope_summary,
        'block_presence_flow'=>block_presence_flow_summary,
        'receiver_dispatch_context'=>receiver_dispatch_context_summary,
        'classref_dispatch_context'=>classref_dispatch_context_summary,
        'rbs_normal_returns'=>@rbs_normal_returns.manifest,
        'rbs_symbol_normal_returns'=>@rbs_symbol_return_events,
        'rbs_block_normal_returns'=>@rbs_block_return_events,
        'array_block_self_relations'=>@array_block_self_events,
        'field_block_self_relations'=>@field_block_self_events,
        'rbs_keyword_yields'=>@rbs_keyword_yield_events,
        'entry_predicate_scopes'=>@entry_predicate_events,
        'fixed_block_argument_events'=>@fixed_block_argument_events,
        'private_keyword_forwarding'=>@private_keyword_forwarding_results&.values,
        'rbs_type_contracts'=>@rbs_type_contracts.manifest,
        'core_implementation_types'=>{'bound'=>@core_implementation_types_bound,'source'=>@core_implementation_type_source,'bindings'=>@core_implementation_type_selection.bindings,'scope'=>'current canonical bodies; application replacements cannot borrow these signatures'},
        'rbs_analysis_cache'=>rbs_analysis_cache_summary,
        'rbs_interface_callbacks'=>@rbs_interface_callback_events,
        'constructor_receiver_owner_proofs'=>@constructor_owner_proof_events,
        'barriers'=>barriers,
        'statistics'=>{
          'irep_count'=>all_ids.length,'retained_irep_count'=>retained_ids.length,
          'candidate_removed_irep_count'=>all_ids.length-retained_ids.length,
          'mapping_entry_count'=>all_mappings.length,
          'retained_mapping_entry_count'=>retained_mappings.length,
          'candidate_removed_mapping_entry_count'=>candidate_removed_mappings.length,
          'processed_irep_context_count'=>@processed_contexts.length,
          'self_context_dispatch_count'=>@dispatch_events.count { |edge| edge.key?('implicit_self_context') },
          'self_context_refinement_count'=>@dispatch_events.count { |edge| edge.dig('receiver_owner_refinement','applied') },
          'instruction_count'=>@visited_sites,'processed_records'=>@step_count,
          'elapsed_seconds'=>Process.clock_gettime(Process::CLOCK_MONOTONIC)-started
        }
      }
    rescue StandardError => error
      @manifest = {
        'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
        'selection_authorized'=>false,'retention_authorized'=>false,
        'fallback'=>"selector closure refused: #{error.class}: #{error.message}",
        'retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[],
        'retained_method_mappings'=>@entries.map { |row| [row['source'], row['mapping'], row['target_irep']] }.uniq.sort,
        'candidate_removed_method_mappings'=>[],
        'runtime_source_loader_boundary'=>@runtime_source_loader_boundary_report,
        'metadata_policy'=>'all metadata and executable mappings retained on analysis failure'
      }
    end

    attr_reader :manifest

    def rbs_analysis_cache_summary
      @rbs_analysis_cache ? @rbs_analysis_cache.summary : {'enabled'=>false}
    end

    private

    def validate_core_implementation_types!
      CoreImplementationRbs.validate!(@snapshot,selection:@core_implementation_type_selection,
        authority:@ruby_reentry_authority)
    end

    def refresh_runtime_edge_audit_validation!
      return unless @runtime_edge_audit

      valid = @compiler_context &&
        @runtime_edge_audit.instance_of?(ChiburuPrototype::NativeRuntimeEdgeAudit::Result) &&
        @runtime_edge_audit.validate_for_compiler_context(
          generator: @compiler_context, snapshot: @snapshot,
          emitted_wat: @runtime_edge_audit.emitted_wat)
      if valid
        @runtime_edge_audit_validation = {'attempted'=>true,
          'validated_for_compiler_context'=>true,
          'reason'=>'actual immutable NativeRuntimeEdgeAudit::Result is bound to this compiler context'}
        @callable_semantic_source_pins = CallableScopeSemanticPins.verify(generator: @compiler_context)
        @callable_instruction_scope_enabled = @runtime_edge_audit.entry_contract == 'host_call_json_env' &&
          @callable_semantic_source_pins['supported'] == true
      else
        @runtime_edge_audit = nil
        @runtime_edge_audit_validation = {'attempted'=>true,
          'validated_for_compiler_context'=>false,
          'reason'=>'NativeRuntimeEdgeAudit Result no longer validates against the exact generator, snapshot, source, environment, and WAT'}
        @callable_instruction_scope_enabled = false
        @analysis_failed = true
        widen(nil, nil, 'source-bound runtime audit Result became stale; retain the complete IREP and method catalogs',
          category: 'runtime_audit_binding')
      end
    end

    def refresh_runtime_source_loader_boundary!
      @runtime_source_loader_boundary_report = if @callable_instruction_scope_enabled == true &&
          @runtime_edge_audit && @compiler_context
        RuntimeSourceLoaderBoundary.prove(generator: @compiler_context,
          runtime_edge_audit: @runtime_edge_audit)
      else
        reason = 'current source-bound host_call_json_env audit and semantic source pins are required'
        {'version'=>RuntimeSourceLoaderBoundary::VERSION,
          'certified_source_loader_boundary'=>false,
          'status'=>'NOT_RUN_SOURCE_BOUND_CONTEXT_UNAVAILABLE',
          'failures'=>[reason.freeze].freeze,
          'selection_authorized'=>false,'retention_authorized'=>false,
          'deletion_authorized'=>false}.freeze
      end
      @runtime_source_loader_boundary_certified =
        @runtime_source_loader_boundary_report['certified_source_loader_boundary'] == true
    rescue StandardError => error
      reason = "source-loader boundary proof failed closed: #{error.class}"
      @runtime_source_loader_boundary_report = {
        'version'=>RuntimeSourceLoaderBoundary::VERSION,
        'certified_source_loader_boundary'=>false,
        'status'=>'REFUSED_SOURCE_LOADER_BOUNDARY',
        'failures'=>[reason.freeze].freeze,
        'selection_authorized'=>false,'retention_authorized'=>false,
        'deletion_authorized'=>false
      }.freeze
      @runtime_source_loader_boundary_certified = false
    end

    def source_loader_boundary_certified?
      @runtime_source_loader_boundary_certified == true
    end

    def callable_instruction_scope(record)
      @callable_instruction_scopes[record.fetch('id')] ||= if @callable_instruction_scope_enabled
        @callable_body_closure.analyze_record(record)
      else
        @callable_body_closure.full_record(record,
          reason: 'full-record scope required without a current source-bound host_call_json_env entry contract')
      end
    end

    # Physical nil/Proc block kinds depend on the current entry ABI and
    # callback/captured-slot barriers, not on constant or method lookup tables.
    # World replay loses receiver ancestry but retains this independent fact.
    # Equivalent finite entry states share work; TOP remains a distinct item.
    def block_presence_gate_current?(world_epoch)
      @callable_instruction_scope_enabled == true && strict_host_owner_gate_current? &&
        world_epoch.is_a?(Integer) && world_epoch.between?(0, @world_epoch) &&
        @fact_effect_runtime_bound == true && fact_effect_runtime_bound?
    end

    def dispatch_block_presence(record, instruction, entry_presence, world_epoch:)
      return nil unless block_presence_gate_current?(world_epoch) && SENDS.include?(instruction['op'])
      key = [record['id'], instruction['pc'], entry_presence, world_epoch]
      unless @block_presence_dispatch_cache.key?(key)
        @block_presence_dispatch_cache[key] = @block_argument_flow.dispatch_presence(
        record: record, instruction: instruction, source_bound_entry: true,
        entry_block_presence: entry_presence,
        preserve_callback_locals: call_frame_effect_gate['enabled'] == true)
      end
      presence=@block_presence_dispatch_cache[key]
      return presence if presence
      # The keyword proof depends on this invocation's argument context.
      # Never put it in the context-independent block-flow cache above.
      forwarding=private_keyword_forwarding_for(record)
      forwarding.fetch('block_presence_by_index',{})[record['instructions'].index(instruction)]
    rescue StandardError
      nil
    end

    def block_presence_instruction_indices(record, scope, presence, world_epoch:)
      return nil unless %w[known_nil known_non_nil].include?(presence) && scope.complete? &&
        block_presence_gate_current?(world_epoch)
      query_bound=CurrentMethodBlockQuery.supported?(snapshot:@snapshot,record_id:record['id'],
        ordinary_method_entry:@active_work_context&.dig('id')==record['id'] && @active_work_context['ordinary_method_entry']==true,
        runtime_bound:!@world_facts_invalidated && !@owner_refinement_disabled && !@constant_facts_invalidated &&
          world_epoch==@world_epoch && source_loader_boundary_certified?)
      key = [record['id'], presence, world_epoch,query_bound]
      result = @block_presence_scope_results[key] ||= @block_argument_flow.entry_reachability(
        record: record, block_presence: presence, source_bound_entry: true,
        current_block_query_bound:query_bound, preserve_callback_locals: call_frame_effect_gate['enabled'] == true)
      return nil unless result.supported?
      indices = scope.reachable_indices & result.reachable_indices
      @block_presence_events << {'irep'=>record['id'], 'presence'=>presence,
        'world_epoch'=>world_epoch, 'instruction_count_before'=>scope.reachable_indices.length,
        'instruction_count_after'=>indices.length,'current_method_block_query'=>query_bound, 'candidate_only'=>true}
      indices
    rescue StandardError
      nil
    end

    def block_presence_flow_summary
      events = @block_presence_events || []
      {'version'=>'block-presence-v123', 'candidate_only'=>true,
        'selection_authorized'=>false, 'retention_authorized'=>false,
        'context_policy'=>'equivalent finite entry states merge; unknown/root/callback/replay stays a distinct TOP',
        'analyzed_contexts'=>events.length,
        'refined_contexts'=>events.count { |row| row['instruction_count_after'] < row['instruction_count_before'] },
        'events'=>events,
        'dependencies'=>['fresh Host entry/source ABI', 'register writes', 'captured-slot writes', 'callback barriers'],
        'independent_of'=>['constant-table world', 'method-lookup world'],
        'proof_scope'=>'ordinary mapped-call block slot and handler-free intraprocedural may-reachability only'}
    end

    def callable_instruction_scope_summary
      rows = @callable_instruction_scopes.values
      total_instructions = rows.sum(&:instruction_count)
      reachable_instructions = rows.sum { |row| row.reachable_indices.length }
      records = rows.length
      complete_records = rows.count(&:complete?)
      total_producer_sites = 0
      reachable_producer_sites = 0
      rows.each do |scope|
        record = @records[scope.irep_id]
        next unless record
        sites = record.fetch('instructions', []).count do |instruction|
          CallableBodyClosure::CHILD_OPERANDS.key?(instruction['op'])
        end
        total_producer_sites += sites
        reachable_producer_sites += scope.complete? ? scope.child_edges.length : sites
      end
      actual_entry_contract = @runtime_edge_audit&.entry_contract
      {
        'mode'=>@callable_instruction_scope_enabled ? 'source_bound_host_call_json_env_cfg' : 'full_record',
        'scope_enabled'=>@callable_instruction_scope_enabled == true,
        'entry_contract'=>actual_entry_contract || 'unvalidated_or_absent',
        'scope_basis'=>if @callable_instruction_scope_enabled
          'current in-process NativeRuntimeEdgeAudit::Result validates exact compiler context, source, environment, snapshot, and WAT; the separately pinned HostCodec entry reconstructs VM state and cannot submit an arbitrary instruction-offset frame; continuation PCs originate in runtime-created frames'
        else
          'full-record fallback; no instruction or child scope is narrowed'
        end,
        'semantic_source_pins'=>@callable_semantic_source_pins,
        'raw_entry_policy'=>'all instructions and all children remain in scope',
        'saved_continuation_policy'=>'runtime-created continuation resumes are covered by the host entry contract; if that source-bound contract is absent or stale, all instructions remain in scope',
        'handler_policy'=>'any record with catch handlers remains whole because exception, ensure, and nonlocal unwind resume targets are not locally closed',
        'unknown_policy'=>'unknown opcodes, malformed operands, PCs, branches, ENTER jump tables, handlers, or child catalogs fall back to all instructions and all children',
        'child_edge_semantics'=>'reachable static producer sites are may-execute candidate edges; they do not prove that a closure is called',
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'statistics'=>{
          'scanned_record_count'=>records,
          'complete_cfg_record_count'=>complete_records,
          'full_record_fallback_count'=>records-complete_records,
          'instruction_count'=>total_instructions,
          'reachable_instruction_count'=>reachable_instructions,
          'skipped_instruction_candidate_count'=>total_instructions-reachable_instructions,
          'static_child_producer_site_count'=>total_producer_sites,
          'reachable_child_producer_site_count'=>reachable_producer_sites,
          'skipped_child_producer_site_candidate_count'=>total_producer_sites-reachable_producer_sites,
          'candidate_child_reference_edge_count'=>rows.sum { |row| row.child_edges.length }
        },
        'fallback_reasons'=>rows.reject(&:complete?).map(&:fallback_reason).compact.tally.sort.to_h
      }
    end

    def valid_irep_id(value)
      value if value.is_a?(Integer) && value >= 0 && @records.key?(value)
    end

    def catalog_valid?
      @records.length == @snapshot.fetch('ireps').length &&
        @entries.all? do |row|
          row['mapping'].is_a?(String) && row['mapping'].include?('#') &&
            row['target_irep'].is_a?(Integer) && row['target_irep'] >= 0 && @records.key?(row['target_irep'])
        end
    end

    # A fixed native descriptor bypasses Ruby lookup, but its native effects
    # and declared callbacks are still processed by the caller.
    def saved_native_method_ruby_targets(root_method)
      selector = root_method['selector']
      object = @objects_by_id[root_method['object_id']]
      if @saved_native_method_gate['enabled'] == true && SavedNativeMethodDispatch.native_only?(object)
        (@saved_native_method_gate['root_omissions'] ||= []) << root_method.merge(
          'reason'=>'source-bound fixed native descriptor bypasses Ruby lookup')
        []
      else
        @entries_by_selector[selector] || []
      end
    end

    def execution_roots
      roots = []
      root = @snapshot.fetch('objects', []).find { |object| object['id'] == @snapshot['root_app_id'] }
      if root
        @root_lookup = DemandReceiverRetentionAdapter.audit_entry_lookup(@snapshot, root['id'])
        unless @root_lookup['valid'] && valid_irep_id(@root_lookup['resolved_entry'])
          @analysis_failed = true
          return []
        end
        entry_context=EntryReceiverSeed.context(@snapshot,lookup:@root_lookup,
          runtime_bound:strict_host_owner_gate_current? && receiver_owner_refinement_enabled? &&
            @fact_effect_runtime_bound==true && fact_effect_runtime_bound? &&
            !@world_facts_invalidated && !@owner_refinement_disabled)
        roots << [@root_lookup['resolved_entry'], 'root application call entry', nil, entry_context]
      else
        @analysis_failed = true
        return []
      end
      @method_implementation_root_scope = MethodImplementationRootScope.assess(
        snapshot: @snapshot, closure_context: self)
      source = @snapshot['source_loader'] || {}
      @snapshot.fetch('objects', []).each do |object|
        if object['kind'] == 'Closure' && valid_irep_id(object['irep'])
          if @method_implementation_root_scope.suppress?(object)
            @method_implementation_root_omissions['saved_closure'] << object['id']
          else
            roots << [object['irep'], 'saved Closure value', closure_name_context(object), nil, lexical_super_saved_names(object)]
          end
        end
        descriptor = object['method_value']
        if descriptor.is_a?(Hash) && valid_irep_id(descriptor['irep'])
          roots << [descriptor['irep'], 'saved Method/UnboundMethod value', nil, nil]
        elsif descriptor.is_a?(Hash) && descriptor['native_target'].is_a?(String)
          @root_native_methods << {'object_id'=>object['id'],'selector'=>descriptor['native_target']}
        end
      end
      @snapshot.fetch('method_closures', {}).each_value do |row|
        if row.is_a?(Hash) && row['ref'].is_a?(Integer)
          closure = @objects_by_id[row['ref']]
          id = closure && closure['irep']
          if closure && valid_irep_id(id)
            if @method_implementation_root_scope.suppress?(closure)
              @method_implementation_root_omissions['method_descriptor'] << closure['id']
            else
              roots << [id, 'saved method closure descriptor', closure_name_context(closure), nil]
            end
          end
        else
          id = row.is_a?(Hash) ? row['irep'] : row
          roots << [id, 'saved method closure descriptor', nil, nil] if valid_irep_id(id)
        end
      end
      @snapshot.fetch('core_fixed_definitions', {}).each do |name, row|
        next if AuxiliaryExecutionDependencies.closed?(@auxiliary_execution_dependencies)
        id = row.is_a?(Hash) ? row['id'] : row
        roots << [id, "fixed runtime helper #{name}", nil, nil] if valid_irep_id(id)
      end
      @snapshot.fetch('native_enum_step_definitions', {}).each do |name, id|
        next if AuxiliaryExecutionDependencies.closed?(@auxiliary_execution_dependencies)
        roots << [id, "native enumerator helper #{name}", nil, nil] if valid_irep_id(id)
      end
      # Pending autoload bodies can be entered by reachable constant lookup.
      # Core record roots and eval units describe initialization that has
      # already happened and remain metadata rather than new runtime roots.
      source_roots = source['source_roots'] || {}
      unless source_loader_boundary_certified?
        Array(source['autoloads']).each do |descriptor|
          id = source_roots[descriptor['path']]
          id = id.to_i if id.respond_to?(:to_i)
          roots << [id, 'pending autoload body', nil, nil] if valid_irep_id(id)
        end
      end
      roots.uniq { |id, _reason, name_context, self_context|
        [id, name_context_signature(name_context), self_context_signature(self_context)] }
        .sort_by { |id, _reason, name_context, self_context|
          [id, name_context_signature(name_context).inspect, self_context_signature(self_context).inspect] }
    end

    def method_implementation_root_scope_summary
      report = @method_implementation_root_scope&.to_h || {
        'root_scope_authorized'=>false, 'status'=>'NOT_ASSESSED',
        'authority'=>{'selection_authorized'=>false, 'retention_authorized'=>false, 'body_release'=>false}}
      omissions = @method_implementation_root_omissions || {'saved_closure'=>[], 'method_descriptor'=>[]}
      report.merge('omitted_independent_root_contributions'=>omissions.transform_values(&:length),
        'omitted_closure_object_ids'=>omissions.values.flatten.uniq.sort,
        'method_mappings_and_objects_retained'=>true)
    end

    def method_implementation_root_coverage_complete?
      omissions = @method_implementation_root_omissions || {}
      omitted_ids = omissions.values.flatten.uniq
      return true if omitted_ids.empty?
      scope = @method_implementation_root_scope
      scope.instance_of?(MethodImplementationRootScope::Result) &&
        scope.to_h['root_scope_authorized'] == true && omitted_ids.all? do |id|
          scope.suppress?(@objects_by_id[id])
        end
    end

    def name_context_signature(context)
      return [] unless context.is_a?(Hash)
      context.map do |(level, index), name|
        [level, index, name.is_a?(MethodEntryNameFlow::SymbolNameSet) ? ['symbols',name.names.to_a.sort] : name.is_a?(Set) ? name.to_a.sort : name]
      end.sort_by { |level, index, name| [level, index, name] }
    end

    def self_context_signature(context)
      return [] unless context.is_a?(ReceiverDispatchContext::Bound)
      context.signature
    end

    def self_context_manifest(context)
      return {'state'=>'top','reason'=>'no complete mapped receiver ancestry is available'} unless
        context.is_a?(ReceiverDispatchContext::Bound)
      context.to_h
    end

    def receiver_owner_refinement(all_rows, selected_rows, context, applied:, reason: nil,
                                 context_role: 'self_context')
      all_owners = all_rows.map { |row| row['mapping'].split('#', 2).first }.uniq.sort
      selected_owners = selected_rows.map { |row| row['mapping'].split('#', 2).first }.uniq.sort
      result = {'applied'=>applied, context_role=>self_context_manifest(context),
        'candidate_mapping_count_before'=>all_rows.length,
        'candidate_mapping_count_after'=>selected_rows.length,
        'candidate_owners_before'=>all_owners,
        'candidate_owners_after'=>selected_owners,
        'excluded_candidate_owners'=>all_owners-selected_owners,
        'lookup_policy'=>'owner-ancestry candidate superset; no lookup winner, visibility, or app/core precedence selected'}
      result['reason'] = reason if reason
      result
    end

    def receiver_owner_refinement_enabled?
      # Reuse the complete gate for instruction-level scoping: it is refreshed
      # against the exact compiler context at analyze time and requires both
      # the source-bound Host entry audit and current semantic source pins.
      @callable_instruction_scope_enabled == true
    end

    def native_clone_receiver_flow_for(record, self_context, world_epoch: @world_epoch)
      return unless record.is_a?(Hash) && record['instructions'].is_a?(Array)
      clone_sites = record['instructions'].select do |instruction|
        selector_for(record, instruction) == 'clone' && SENDS.include?(instruction['op'])
      end
      # The same source-bound pass already tracks LOADSELF/MOVE before any
      # clone. Use that ordinary provenance even in bodies without clone;
      # unknown formal arguments and ordinary call results still remain TOP.
      if clone_sites.empty?
        return unless self_context.is_a?(ReceiverDispatchContext::Bound) &&
          record['instructions'].any? { |instruction| %w[SEND SEND0].include?(instruction['op']) }
      end

      key = [record['id'], self_context_signature(self_context), world_epoch]
      return @native_clone_receiver_flow_results[key] if @native_clone_receiver_flow_results.key?(key)

      flow = native_clone_receiver_flow_analyzer
      unless flow
        record_native_clone_receiver_flow_event(key, {
          'irep_id'=>record['id'], 'self_context'=>self_context_manifest(self_context),
          'world_epoch'=>world_epoch, 'complete'=>false,
          'fallback_reason'=>'native clone flow analyzer could not be initialized',
          'send_sites'=>[], 'site_proofs'=>[]})
        return nil
      end

      mapping, witness = mapped_owner_ancestry_witness_for(record, self_context)
      proofs, proof_events = native_clone_site_proofs_for(flow, record, mapping,
        self_context, witness, world_epoch)
      result = flow.analyze_irep(record['id'], mapping: mapping,
        self_context: self_context, mapped_owner_ancestry_witness: witness,
        native_clone_site_proofs: proofs, current_world_epoch: world_epoch)
      @native_clone_receiver_flow_results[key] = result
      record_native_clone_receiver_flow_event(key, {
        'irep_id'=>record['id'], 'self_context'=>self_context_manifest(self_context),
        'mapping_witness'=>mapping, 'world_epoch'=>world_epoch,
        'complete'=>result.complete?, 'fallback_reason'=>result.fallback_reason,
        'send_sites'=>result.to_h.fetch('send_sites'), 'site_proofs'=>proof_events,
        'callbacks_preserved'=>result.callbacks_preserved == true,
        'normal_edge_only'=>result.normal_edge_only == true})
      result
    rescue StandardError, SystemStackError => error
      record_native_clone_receiver_flow_event(key || [record&.dig('id'), :error], {
        'irep_id'=>record && record['id'], 'self_context'=>self_context_manifest(self_context),
        'world_epoch'=>world_epoch, 'complete'=>false,
        'fallback_reason'=>"receiver value flow failed closed: #{error.class}",
        'send_sites'=>[], 'site_proofs'=>[]})
      nil
    end

    def native_clone_receiver_flow_analyzer
      return @native_clone_receiver_flow if @native_clone_receiver_flow

      root = File.expand_path('..', __dir__)
      @native_clone_receiver_flow_profile ||= NativeCloneReceiverFlow.source_contract_profile(
        root: root, compiler_context: @compiler_context)
      audit = @runtime_edge_audit
      report = audit&.report
      obligations = report&.dig('direct_irep_reentry_obligations') || {}
      root_status = native_root_obligation_status(obligations)
      callbacks = GenericReachability::NATIVE_CALLBACKS['clone']
      callbacks = callbacks.is_a?(Array) ? callbacks : []
      callback_rows_complete = callbacks == NativeCloneReceiverFlow::CLONE_CALLBACKS &&
        callbacks.all? do |selector|
          rows = @entries_by_selector[selector] || []
          rows.all? { |row| valid_irep_id(row['target_irep']) }
        end
      current_epoch = @world_epoch.is_a?(Integer) &&
        @processed_work_contexts.all? { |work| work['world_epoch'] == @world_epoch } &&
        @queue.all? { |work| work['world_epoch'] == @world_epoch }
      current_lookup_world = current_epoch && !@world_facts_invalidated && !@owner_refinement_disabled
      generator_context = @compiler_context
      generator_full_direct = defined?(GenericGenerator) && generator_context.is_a?(GenericGenerator) &&
        generator_context.instance_variable_get(:@full_direct) == true
      generator_untrimmed = generator_full_direct &&
        generator_context.instance_variable_get(:@trim) == false
      generator_all_saved = generator_full_direct &&
        generator_context.instance_variable_get(:@retention_mode) == 'all_saved' &&
        generator_context.instance_variable_get(:@full_retention) == 'all_saved'
      audit_bound = strict_host_owner_gate_current? && audit&.coverage_complete? == true
      pins_supported = @callable_semantic_source_pins.is_a?(Hash) &&
        @callable_semantic_source_pins['supported'] == true &&
        @native_clone_receiver_flow_profile['supported'] == true &&
        @native_clone_receiver_flow_profile['source_pin_set_sha256'] ==
          @callable_semantic_source_pins['pin_set_sha256']
      full_roots = @callable_instruction_scope_enabled == true &&
        catalog_valid? && root_status['complete'] == true
      callback_roots = callback_rows_complete && callback_coverage_authorized? &&
        root_status['complete'] == true
      receiver_graph_complete = @receiver_dispatch_context&.metadata_complete? == true
      classref_graph_complete = @classref_dispatch_context&.metadata_complete? == true
      audit_wat_sha = report&.dig('coverage', 'wat_sha256')

      gate = {
        'snapshot'=>@snapshot,
        'authorized_for_candidate_classification'=>false,
        'native_runtime_audit_validated'=>audit_bound,
        'native_callsite_coverage_complete'=>audit&.coverage_complete? == true,
        'host_call_json_env_entry_contract'=>audit&.entry_contract == 'host_call_json_env',
        'compiler_full_direct'=>generator_full_direct,
        'compiler_untrimmed'=>generator_untrimmed,
        'compiler_all_saved_retention'=>generator_all_saved,
        'active_generator_emission_chain_supported'=>
          @native_clone_receiver_flow_profile['active_emission_chain_supported'] == true,
        'semantic_source_pins_supported'=>pins_supported,
        'full_saved_callable_and_child_roots'=>full_roots,
        'receiver_lookup_graph_complete'=>receiver_graph_complete,
        'classref_lookup_graph_complete'=>classref_graph_complete,
        'clone_callback_roots_preserved'=>callback_roots,
        'world_refinement_enabled'=>receiver_owner_refinement_enabled? && current_lookup_world,
        'mapped_owner_ancestry_witnesses_complete'=>catalog_valid? && receiver_graph_complete,
        'world_mutation_replay_complete'=>current_lookup_world,
        'clone_callback_effects_preserved'=>callback_roots,
        'no_unreplayed_lookup_mutation'=>current_lookup_world,
        'world_epoch'=>@world_epoch,
        'source_profile_sha256'=>@native_clone_receiver_flow_profile['proof_fingerprint'],
        'native_runtime_audit_wat_sha256'=>audit_wat_sha,
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'evidence'=>{
          'compiler_context'=>{
            'class'=>generator_context&.class&.name,
            'full_direct'=>generator_context&.instance_variable_get(:@full_direct),
            'trim'=>generator_context&.instance_variable_get(:@trim),
            'retention_mode'=>generator_context&.instance_variable_get(:@retention_mode),
            'full_retention'=>generator_context&.instance_variable_get(:@full_retention)},
          'active_emission_chain'=>{
            'checked'=>@native_clone_receiver_flow_profile['active_emission_chain_checked'],
            'supported'=>@native_clone_receiver_flow_profile['active_emission_chain_supported'],
            'sha256'=>@native_clone_receiver_flow_profile['active_emission_chain_sha256'],
            'reason'=>@native_clone_receiver_flow_profile['active_emission_chain_reason']},
          'callback_selectors'=>callbacks,
          'callback_effect_policy'=>'all possible callback bodies are retained and scanned as arbitrary Ruby; none is assumed pure',
          'root_obligation_status'=>root_status,
          'replay_policy'=>'any lookup-world invalidation advances the epoch, replays old contexts with TOP, and disables this cached precision',
          'lookup_policy'=>'saved ordinary, mixin, and singleton-class owners are included in the possible lookup superset'}
      }
      gate['authorized_for_candidate_classification'] =
        NativeCloneReceiverFlow::REQUIRED_GATE_TRUE.reject do |field|
          field == 'authorized_for_candidate_classification'
        end.all? { |field| gate[field] == true } &&
          gate['compiler_full_direct'] == true && gate['compiler_untrimmed'] == true &&
          gate['compiler_all_saved_retention'] == true
      @native_clone_receiver_flow_gate = gate
      @native_clone_receiver_flow = NativeCloneReceiverFlow.new(@snapshot,
        source_gate: gate, source_profile: @native_clone_receiver_flow_profile, root: root)
    rescue StandardError, SystemStackError => error
      @native_clone_receiver_flow_profile ||= {'supported'=>false,
        'proof_fingerprint'=>nil, 'failure_reason'=>"source profile failed closed: #{error.class}"}
      @native_clone_receiver_flow_gate = {
        'authorized_for_candidate_classification'=>false,
        'selection_authorized'=>false,'retention_authorized'=>false,
        'unresolved'=>["native clone flow gate failed closed: #{error.class}"]}
      nil
    end

    def mapped_owner_ancestry_witness_for(record, self_context)
      return [nil, nil] unless self_context.is_a?(ReceiverDispatchContext::Bound) &&
        self_context.kind == 'owner_ancestor' && @receiver_dispatch_context&.metadata_complete?
      ancestors = @constructor_receiver_flow&.send(:constant_ancestors, self_context.anchor)
      return [nil, nil] unless ancestors.is_a?(Array)
      row = @entries.find do |candidate|
        next false unless candidate['target_irep'] == record['id']
        mapping = candidate['mapping']
        owner = mapping.is_a?(String) ? mapping.split('#', 2).first : nil
        classes = @snapshot['classes']
        owner && classes.is_a?(Hash) && classes.key?(owner) && ancestors.include?(owner)
      end
      return [nil, nil] unless row
      mapping = row['mapping']
      [mapping, {'kind'=>'mapped_owner_ancestry_witness', 'mapping'=>mapping,
        'irep_id'=>record['id'], 'self_context_signature'=>self_context.signature}]
    rescue StandardError
      [nil, nil]
    end

    def native_clone_site_proofs_for(flow, record, mapping, self_context, witness, world_epoch)
      rows = []
      observations = []
      record.fetch('instructions').each do |instruction|
        next unless selector_for(record, instruction) == 'clone'
        response = if flow.respond_to?(:native_clone_site_proof_for)
          flow.native_clone_site_proof_for(irep_id: record['id'], pc: instruction['pc'],
            mapping: mapping, self_context: self_context,
            mapped_owner_ancestry_witness: witness,
            current_world_epoch: world_epoch)
        else
          {'proof'=>nil, 'reason'=>'native clone flow helper has no authenticated site-proof issuer'}
        end
        proof = response.is_a?(Hash) ? response['proof'] : nil
        rows << proof if proof.is_a?(Hash)
        observations << {'site'=>site(record, instruction),
          'status'=>proof ? 'source_and_lookup_domain_proven_native_clone' : 'site_proof_denied',
          'reason'=>proof ? nil : response.is_a?(Hash) ? response['reason'] : 'site proof issuer returned malformed evidence',
          'proof'=>proof}
      end
      [rows, observations]
    rescue StandardError, SystemStackError => error
      [[], [{'irep_id'=>record && record['id'], 'status'=>'site_proof_denied',
        'reason'=>"site proof generation failed closed: #{error.class}"}]]
    end

    def record_native_clone_receiver_flow_event(key, row)
      return unless @native_clone_receiver_flow_event_keys.add?(key)
      @native_clone_receiver_flow_events << row
    rescue StandardError
      nil
    end

    def native_clone_receiver_flow_summary
      gate = @native_clone_receiver_flow_gate || {
        'authorized_for_candidate_classification'=>false,
        'unresolved'=>['no reachable eligible clone IREP was analyzed']}
      # The real snapshot is an identity-bound input to the in-process flow
      # object. Keep that proof relation out of the serialized manifest: the
      # snapshot contains the complete captured application heap.
      manifest_gate = gate.reject { |key, _value| key == 'snapshot' }
      manifest_gate['snapshot_object_identity_bound'] =
        @native_clone_receiver_flow && gate['snapshot'].equal?(@snapshot)
      applied = @dispatch_events.count do |event|
        event.dig('normal_receiver_value_flow', 'applied') == true
      end
      final_effective_count = @dispatch_events.count do |event|
        flow = event['normal_receiver_value_flow']
        flow.is_a?(Hash) && flow['applied'] == true && flow['final_effective'] == true
      end
      denied = @native_clone_receiver_flow_events.sum do |event|
        Array(event['site_proofs']).count { |proof| proof['proof'].nil? }
      end
      final_effective = gate['authorized_for_candidate_classification'] == true &&
        gate['world_epoch'] == @world_epoch && !@world_facts_invalidated &&
        !@owner_refinement_disabled
      manifest_gate['final_world_epoch'] = @world_epoch
      manifest_gate['world_facts_invalidated'] = @world_facts_invalidated == true
      manifest_gate['active_for_final_retention'] = final_effective
      {
        'version'=>NativeCloneReceiverFlow::VERSION,
        'status'=>if gate['authorized_for_candidate_classification'] != true
          'NATIVE_CLONE_RECEIVER_FLOW_DENIED'
        elsif final_effective
          'SOURCE_BOUND_NATIVE_CLONE_RECEIVER_FACT_CANDIDATE'
        else
          'SOURCE_BOUND_NATIVE_CLONE_RECEIVER_FACT_CANDIDATE_INVALIDATED'
        end,
        'authorized_for_candidate_classification'=>gate['authorized_for_candidate_classification'] == true,
        'source_profile'=>@native_clone_receiver_flow_profile,
        'source_gate'=>manifest_gate,
        'analyzed_work_contexts'=>@native_clone_receiver_flow_events,
        'normal_receiver_dispatch_applied_count'=>applied,
        'normal_receiver_dispatch_final_effective_count'=>final_effective_count,
        'clone_site_proof_denied_count'=>denied,
        'final_world_epoch'=>@world_epoch,
        'world_facts_invalidated'=>@world_facts_invalidated == true,
        'active_for_final_retention'=>final_effective,
        'final_effective_reason'=>final_effective ? nil :
          'source gate denied, world epoch changed, or a reachable lookup mutation invalidated this historical candidate flow',
        'callback_semantics'=>'callback bodies remain reachable and may mutate lookup; mutation advances the world epoch and suppresses this flow',
        'lookup_semantics'=>'possible owner superset includes saved class, mixin, and singleton-class lookup rows; unknown owners remain candidates',
        'selection_authorized'=>false,
        'retention_authorized'=>false
      }
    rescue StandardError, SystemStackError => error
      {'version'=>NativeCloneReceiverFlow::VERSION,
        'status'=>'NATIVE_CLONE_RECEIVER_FLOW_DENIED',
        'authorized_for_candidate_classification'=>false,
        'unresolved'=>["receiver value flow summary failed closed: #{error.class}"],
        'selection_authorized'=>false,'retention_authorized'=>false}
    end

    def normal_receiver_value_flow_at_site(flow_result, record, instruction, selector, world_epoch:)
      return unless flow_result && flow_result.respond_to?(:send_sites)
      row = flow_result.send_sites.find do |candidate|
        candidate.dig('site', 'pc') == instruction['pc'] &&
          candidate.dig('site', 'op') == instruction['op']
      end
      return unless row
      explicit_static = (%w[SEND SEND0].include?(instruction['op']) ||
        instruction['op']=='SENDB' && row['class_field_value'] && row['argument_shape']=='fixed_positional_with_block') &&
        row['static_receiver_send'] == true &&
        selector.to_s != 'new' &&
        !DYNAMIC_SENDS.include?(selector.to_s) &&
        !REFLECTION_ALL.include?(selector.to_s) &&
        !REFLECTION_NAMED.include?(selector.to_s)
      explicit_static ||= row['rbs_receiver_reference']==true && %w[SEND SEND0 SENDB].include?(instruction['op']) && selector.to_s!='new'
      fact = row['receiver_fact']
      current = flow_result.complete? && flow_result.world_epoch == world_epoch &&
        world_epoch == @world_epoch && !@world_facts_invalidated
      # Rescue types additionally depend on the saved constant lookup used by
      # GETCONST. A constant-table mutation can invalidate this premise even
      # when it has not invalidated ordinary physical receiver provenance.
      current &&= !@constant_facts_invalidated if row['fact_origin']
      bound = if explicit_static && current && fact.respond_to?(:owner?) && fact.owner? &&
          fact.bound.is_a?(ReceiverDispatchContext::Bound)
        fact.bound
      end
      reason = if !explicit_static
        'only fixed-shape explicit SEND/SEND0 sites consume receiver facts; dynamic/reflection/block sends remain unchanged'
      elsif !flow_result.complete?
        flow_result.fallback_reason || 'intraprocedural receiver flow is incomplete'
      elsif !current
        'world epoch changed or was invalidated; cached receiver precision is ignored'
      elsif !bound
        fact.respond_to?(:reason) ? fact.reason : 'receiver fact is TOP'
      end
      event = {'site'=>site(record, instruction),
        'world_epoch'=>flow_result.world_epoch,
        'flow_complete'=>flow_result.complete?,
        'static_receiver_send'=>row['static_receiver_send'] == true,
        'argument_shape'=>row['argument_shape'],
        'receiver_fact'=>fact.respond_to?(:to_h) ? fact.to_h : nil,
        'fact_origin'=>row['fact_origin'],
        'rbs_field_origin'=>row['rbs_field_origin'],
        'normal_call_reference_preservation'=>row['normal_call_reference_preservation'],
        'classification'=>'normal-edge receiver candidate only; no lookup winner or callback purity claim',
        'selection_authorized'=>false,'retention_authorized'=>false}
      event['reason'] = reason if reason
      {bound: bound, event: event}
    rescue StandardError
      nil
    end

    def rescue_receiver_flow_for(record, world_epoch:)
      return unless record.fetch('instructions', []).any? { |i| i['op'] == 'RESCUE' } ||
        (!record.fetch('catch_handlers', []).empty? &&
          record.fetch('instructions', []).any? { |i| %w[GETCONST GETMCNST].include?(i['op']) })
      source = native_clone_receiver_flow_analyzer
      enabled = source && source.receiver_context_current?(world_epoch: world_epoch) &&
        !@constant_facts_invalidated && !@world_facts_invalidated &&
        !@owner_refinement_disabled && world_epoch == @world_epoch
      @rescue_receiver_flow ||= RescueReceiverFlow.new(@snapshot)
      @rescue_receiver_flow_results ||= {}
      key = [record['id'], world_epoch, enabled == true]
      @rescue_receiver_flow_results[key] ||= @rescue_receiver_flow.analyze(record,
        runtime_bound: enabled == true, world_epoch: world_epoch, classref_receivers: true)
    end

    def handler_classref_owner_candidates(flow, record, instruction, world_epoch:)
      return unless flow.is_a?(RescueReceiverFlow::Result) && flow.complete? &&
        flow.world_epoch == world_epoch && world_epoch == @world_epoch &&
        flow.stability_breakers == [] && !@constant_facts_invalidated &&
        !@world_facts_invalidated && !@owner_refinement_disabled
      row = Array(flow.classref_sites).find { |s| s['site'] == site(record, instruction) }
      return unless row && row['selector'] == selector_for(record, instruction) && row['selector'] != 'new'
      @classref_dispatch_context&.possible_lookup_owners_for_static_send(row['receiver_fact'],
        instruction: instruction, strict_host_gate: strict_host_owner_gate_current?,
        semantic_pins_current: @callable_semantic_source_pins&.dig('supported') == true,
        world_epoch_current: true, owner_refinement_enabled: receiver_owner_refinement_enabled?)
    end

    def rbs_field_receiver_flow_for(record, self_context, world_epoch:)
      return unless self_context.is_a?(ReceiverDispatchContext::Bound) &&
        self_context.kind == 'owner_ancestor' && @rbs_type_contracts
      return unless record.fetch('instructions', []).any? do |i|
        index = i['args']&.[](1)
        index.is_a?(Integer) && index >= 0 &&
          (i['op']=='GETIV' && @rbs_type_contracts.field_type(self_context.anchor,record.fetch('symbols',[])[index]) ||
           %w[SSEND0 SEND0].include?(i['op']) && @rbs_type_contracts.methods.key?("#{self_context.anchor}##{record.fetch('symbols',[])[index]}"))
      end
      source = native_clone_receiver_flow_analyzer
      enabled = source && source.receiver_context_current?(world_epoch: world_epoch) &&
        !@world_facts_invalidated && !@owner_refinement_disabled && world_epoch == @world_epoch
      @rbs_field_receiver_flow ||= RbsFieldReceiverFlow.new(@snapshot, type_contracts: @rbs_type_contracts)
      @rbs_field_call_frame_gate ||= NativeCallFrameEffects.assess(audit: @runtime_edge_audit,
        compiler_context: @compiler_context, snapshot: @snapshot)
      @rbs_field_receiver_flow_results ||= {}
      key = [record['id'], self_context_signature(self_context), world_epoch, enabled == true]
      @rbs_field_receiver_flow_results[key] ||= @rbs_field_receiver_flow.analyze(record,
        self_context: self_context, runtime_bound: enabled == true, world_epoch: world_epoch,
        call_frames_bound: @rbs_field_call_frame_gate['enabled'] == true)
    end

    def finalize_native_clone_receiver_flow!
      @typed_block_relation_events.each do |event|
        event['final_world_epoch']=@world_epoch
        event['invalidated_by_constant_or_method_world']=event['world_epoch'] != @world_epoch ||
          @constant_facts_invalidated || @world_facts_invalidated || @owner_refinement_disabled
        event['final_effective']=!event['invalidated_by_constant_or_method_world']
      end
      final_epoch = @world_epoch
      invalidated = @world_facts_invalidated == true || @owner_refinement_disabled == true
      @native_clone_receiver_flow_events.each do |context|
        context_epoch = context['world_epoch']
        stale_epoch = context_epoch != final_epoch
        has_candidate_fact = Array(context['send_sites']).any? do |row|
          row['native_clone_proof_applied'] == true ||
            (%w[SEND SEND0].include?(row.dig('site', 'op')) &&
              row.dig('receiver_fact', 'state') == 'finite_lookup_ancestor')
        end
        context['final_world_epoch'] = final_epoch
        context['invalidated_by_world_epoch'] = stale_epoch || invalidated
        context['has_candidate_fact'] = has_candidate_fact
        context['active_for_final_retention'] = !stale_epoch && !invalidated &&
          context['complete'] == true && has_candidate_fact &&
          @native_clone_receiver_flow_gate&.dig('authorized_for_candidate_classification') == true
      end
      @dispatch_events.each do |edge|
        flow = edge['normal_receiver_value_flow']
        next unless flow.is_a?(Hash)
        stale_epoch = flow['world_epoch'] != final_epoch
        flow['invalidated_by_world_epoch'] = stale_epoch || invalidated
        flow['final_world_epoch'] = final_epoch
        flow_gate = if flow['flow_kind'] == 'physical_array_kind'
          flow['runtime_bound'] == true && array_receiver_gate_current?(final_epoch)
        elsif flow['flow_kind'] == 'native_class_equality_guard'
          flow['runtime_bound'] == true && @self_class_result_gate&.dig('enabled') == true &&
            !@self_class_result_disabled
        else
          @native_clone_receiver_flow_gate&.dig('authorized_for_candidate_classification') == true
        end
        flow['final_effective'] = !stale_epoch && !invalidated && flow['applied'] == true && flow_gate
      end
    rescue StandardError
      nil
    end

    def normal_receiver_value_flow_manifest(flow, applied:, reason: nil)
      result = flow.is_a?(Hash) ? flow.dup : {}
      result['applied'] = applied == true
      result['selection_authorized'] = false
      result['retention_authorized'] = false
      result['reason'] = reason if reason
      result
    end

    def normal_receiver_refinement_disabled_reason(flow)
      return @world_facts_invalidated ?
        'reachable lookup mutation invalidated cached receiver precision' :
        receiver_owner_refinement_disabled_reason unless flow.is_a?(Hash)
      return flow['reason'] if flow['reason']
      return 'reachable lookup mutation invalidated cached receiver precision' if @world_facts_invalidated
      receiver_owner_refinement_disabled_reason
    end

    def receiver_dispatch_context_summary
      {
        'owner_filter_enabled'=>receiver_owner_refinement_enabled? && !@owner_refinement_disabled,
        'source_bound_runtime_audit'=>@runtime_edge_audit_validation['validated_for_compiler_context'] == true,
        'entry_contract'=>@runtime_edge_audit&.entry_contract || 'unvalidated_or_absent',
        'semantic_source_pins'=>@callable_semantic_source_pins,
        'class_graph_complete'=>@receiver_dispatch_context.metadata_complete?,
        'disabled_by_reachable_world_mutation'=>@owner_refinement_disabled,
        'semantics'=>'candidate owner superset from mapped-owner ancestry; no lookup winner or app/core precedence is selected',
        'metadata_premise'=>'uses the current pinned normalized snapshot lookup graph; absent includes/prepends arrays follow the pinned emitter/runtime empty-array behavior; present malformed fields disable filtering',
        'raw_or_unbound_policy'=>'contexts remain diagnostic; every selector owner stays a candidate without a current source-bound host_call_json_env audit and semantic pins'
      }
    end

    def name_context_manifest(context)
      name_context_signature(context).map do |level, index, name|
        {'level'=>level,'slot'=>index}.merge(name.is_a?(Array) && name.length==2 && name.first=='symbols' && name[1].is_a?(Array) ? {'kind'=>'symbols','names'=>name[1]} : name.is_a?(Array) ? {'names'=>name} : {'name'=>name})
      end
    end

    # A child closure sees the current frame at level zero. Facts from the
    # parent's outer Env therefore move out by one level. Current-frame locals
    # are intentionally not inferred here.
    def child_name_context(context)
      return nil unless context.is_a?(Hash) && !context.empty?
      context.each_with_object({}) do |((level, index), name), shifted|
        shifted[[level + 1, index]] = name
      end
    end

    def method_mapping_name_context(row)
      unless @method_mapping_context_cache
        @method_mapping_context_cache = {}
        @captured_method_symbol_slots = {}.compare_by_identity
        @captured_method_context_groups ||= []
        @entries.group_by { |entry| entry['target_irep'] }.each do |id,entries|
          pairs=entries.map { |entry| [[entry['mapping'],id],raw_method_mapping_name_context(entry)] }.uniq
          projection=CapturedMethodContextUnion.project(pairs)
          projected = projection.fetch(:contexts)
          @method_mapping_context_cache.merge!(projected)
          projected.values.compact.uniq(&:object_id).each do |context|
            members = entries.select { |entry| projected[[entry['mapping'],id]].equal?(context) }
            slots = context.keys.select do |level, index|
              members.all? { |entry| captured_mapping_symbol_slot?(entry, level, index) }
            end
            @captured_method_symbol_slots[context] = slots.to_set.freeze
          end
          @captured_method_context_groups.concat(projection.fetch(:groups).map { |group| group.merge('irep'=>id) })
        end
      end
      @method_mapping_context_cache[[row['mapping'],row['target_irep']]]
    end

    # Keep the physical Symbol kind only for the exact projected context
    # built from saved method descriptors. Every member of a merged context
    # must have a stable Symbol cell at this slot; frozen Strings still decline.
    def captured_mapping_symbol_slot?(row, level, index)
      descriptor = @method_closures[row['mapping']]
      closure = descriptor.is_a?(Hash) && @objects_by_id[descriptor['ref']]
      return false unless closure && closure['kind']=='Closure' && closure['irep']==row['target_irep']
      env_ref=closure.dig('env','ref')
      (level+1).times do |depth|
        env=@objects_by_id[env_ref]
        return false unless env && env['kind']=='Env' && env['closed']==true
        if depth==level
          cells=env['cells']
          return false unless cells.is_a?(Array)
          matches=cells.select { |slot,_| slot==index }
          return false unless matches.length==1
          ref=matches.first[1]
          cell_id=ref.is_a?(Hash) && ref['ref']
          cell=@objects_by_id[cell_id]
          return cell && cell['kind']=='Cell' && captured_cell_stable?(cell_id) &&
            cell['value'].is_a?(Hash) && cell['value']['symbol'].is_a?(Integer) &&
            @symbol_names[cell['value']['symbol']].is_a?(String)
        end
        env_ref=env.dig('parent','ref')
      end
      false
    rescue StandardError
      false
    end

    def raw_method_mapping_name_context(row)
      descriptor = @method_closures[row['mapping']]
      return nil unless descriptor.is_a?(Hash) && descriptor['ref'].is_a?(Integer)
      closure = @objects_by_id[descriptor['ref']]
      return nil unless closure && closure['kind'] == 'Closure' && closure['irep'] == row['target_irep']
      closure_name_context(closure)
    end

    def closure_name_context(closure)
      return nil unless closure.is_a?(Hash) && closure['kind'] == 'Closure'
      return nil unless closure.dig('return_home', 'state') == 'inactive'
      env_ref = closure.dig('env', 'ref')
      return nil unless env_ref.is_a?(Integer)
      context = {}
      level = 0
      seen = Set.new
      while env_ref && !seen.include?(env_ref)
        seen << env_ref
        env = @objects_by_id[env_ref]
        return nil unless env && env['kind'] == 'Env' && env['closed'] == true && valid_irep_id(env['scope_irep'])
        env.fetch('cells', []).each do |slot, cell_ref|
          next unless slot.is_a?(Integer) && cell_ref.is_a?(Hash) && cell_ref['ref'].is_a?(Integer)
          cell_id = cell_ref['ref']
          next unless captured_cell_stable?(cell_id)
          name = captured_name_cell_value(cell_id)
          context[[level, slot]] = name if name
        end
        parent = env.dig('parent', 'ref')
        env_ref = parent if parent.is_a?(Integer)
        break unless parent.is_a?(Integer)
        level += 1
      end
      context.empty? ? nil : context
    rescue StandardError
      nil
    end

    def captured_cell_stable?(cell_id)
      return @cell_stability_cache[cell_id] if @cell_stability_cache.key?(cell_id)
      stable = @setupvar_targets_complete && @cell_lexical_slots.key?(cell_id) &&
        @setupvar_targets.none? { |target, _writer, _pc| @cell_lexical_slots[cell_id].include?(target) }
      @cell_stability_cache[cell_id] = stable
    end

    def captured_name_cell_value(cell_id)
      cell = @objects_by_id[cell_id]
      return nil unless cell && cell['kind'] == 'Cell'
      value = cell['value']
      if value.is_a?(Hash) && value['symbol'].is_a?(Integer)
        name = @symbol_names[value['symbol']]
        return name if name && name.valid_encoding?
      elsif value.is_a?(Hash) && value['ref'].is_a?(Integer)
        string = @objects_by_id[value['ref']]
        return nil unless string && string['kind'] == 'String' && string['frozen'] == true
        return nil if string['singleton_class'] || string.key?('singleton_methods')
        bytes = string['bytes']
        return nil unless bytes.is_a?(String) && bytes.match?(/\A(?:[0-9a-fA-F]{2})*\z/)
        decoded = [bytes].pack('H*').force_encoding(Encoding::UTF_8)
        return nil unless decoded.valid_encoding?
        return nil unless decoded.ascii_only? || %w[utf8 UTF-8 utf-8].include?(string['string_mode'])
        return decoded.freeze
      end
      nil
    end

    def scan_record(record, name_context, self_context = nil, world_epoch: @world_epoch,
                    first_argument_context: nil, block_presence_context: nil)
      return_names = rbs_symbol_return_sites_for(record, self_context, world_epoch: world_epoch)
      return_names = return_names.merge(rbs_block_return_sites_for(record, self_context,
        first_argument_context, block_presence_context, world_epoch: world_epoch))
      cfg = selector_name_flow(record, name_context, first_argument_context, normal_return_names: return_names)
      native_clone_flow = native_clone_receiver_flow_for(record, self_context,
        world_epoch: world_epoch)
      rescue_flow = rescue_receiver_flow_for(record, world_epoch: world_epoch)
      rbs_field_flow = rbs_field_receiver_flow_for(record, self_context, world_epoch: world_epoch)
      guarded_receiver_sites = if self_context.is_a?(ReceiverDispatchContext::Bound) &&
          world_epoch == @world_epoch && !@world_facts_invalidated && !@owner_refinement_disabled &&
          receiver_owner_refinement_enabled?
        self_classref_names(self_context) # Refresh the existing source-bound native-class gate.
        @native_class_equality_guard.sites(record:record,self_context:self_context,
          runtime_bound:@self_class_result_gate&.dig('enabled') == true && !@self_class_result_disabled,
          world_epoch:world_epoch)
      else
        {}
      end
      instructions = record.fetch('instructions')
      child_name_context = child_name_context(name_context)
      scope = callable_instruction_scope(record)
      scoped_indices = block_presence_instruction_indices(record, scope,
        block_presence_context, world_epoch: world_epoch)
      if source_loader_boundary_certified? && @fact_effect_runtime_bound == true &&
          fact_effect_runtime_bound? && !@constant_facts_invalidated && !@world_facts_invalidated &&
          !@owner_refinement_disabled && world_epoch==@world_epoch
        absent=(@absent_constant_prefix ||= AbsentConstantPrefix.new(@snapshot)).prove(record:record,runtime_bound:true)
        if absent
          scoped_indices=(scoped_indices || scope.reachable_indices) & absent['normal_reachable_indices']
          (@absent_constant_prefix_events ||= []) << absent.merge('world_epoch'=>world_epoch)
        end
      end
      if @callable_instruction_scope_enabled && strict_host_owner_gate_current? &&
          @fact_effect_runtime_bound == true && fact_effect_runtime_bound? &&
          world_epoch.is_a?(Integer) && world_epoch.between?(0,@world_epoch)
        arity=(@strict_method_arity_prefix ||= StrictMethodArityPrefix.new(@snapshot)).prove(
          record:record,argument_context:first_argument_context,
          ordinary_method_entry:@active_work_context&.dig('id')==record['id'] && @active_work_context['ordinary_method_entry']==true,
          runtime_bound:true)
        if arity
          scoped_indices=(scoped_indices || scope.reachable_indices) & arity['normal_reachable_indices']
          (@strict_method_arity_events ||= []) << arity.merge('world_epoch'=>world_epoch)
        end
      end
      scoped_pcs = scoped_indices && scoped_indices.to_set
      rest_scope = private_rest_array_scope_for(record, first_argument_context,
        scoped_indices || scope.reachable_indices, world_epoch: world_epoch)
      if rest_scope
        scoped_indices=(scoped_indices || scope.reachable_indices) & rest_scope['normal_reachable_indices']
        scoped_pcs=scoped_indices.to_set
      end
      entry_scope=entry_predicate_scope_for(record,first_argument_context,block_presence_context,
        scoped_indices || scope.reachable_indices,world_epoch:world_epoch)
      if entry_scope
        scoped_indices=(scoped_indices || scope.reachable_indices) & entry_scope['normal_reachable_indices']
        scoped_pcs=scoped_indices.to_set
      end
      constructor_flow = constructor_receiver_flow_for(record, name_context, self_context,
        world_epoch: world_epoch, first_argument_context: first_argument_context)
      # A body containing any reachable method/constant world mutation cannot
      # consume snapshot-derived GETCONST/GETMCNST receiver facts, even when
      # the mutator appears later in instruction order. Keep the current
      # mapped-self context until execution reaches that mutation; then the
      # world-epoch replay below re-analyzes this whole body with self at TOP.
      if constructor_flow&.stability_breakers&.any?
        constructor_flow = constructor_receiver_flow_for(record, name_context, self_context,
          world_epoch: world_epoch, constants_stable: false, first_argument_context: first_argument_context)
      end
      constructor_sites = constructor_flow&.new_sites || []
      constructor_sites_by_pc = constructor_sites.to_h do |row|
        [row.dig('site', 'pc'), row]
      end
      static_classref_sites = Array(constructor_flow&.dispatch_sites).to_h { |row| [row.dig('site','pc'),row] }
      class_field_flow=rbs_class_field_flow_for(record,self_context,
        static_classref_sites.merge(constructor_sites_by_pc),world_epoch:world_epoch)
      rbs_field_flow=class_field_flow if class_field_flow&.complete?
      @active_constructor_flow = constructor_flow
      @active_method_value_flow = method_value_flow_for(record,cfg,self_context,static_classref_sites,
        world_epoch:world_epoch)
      block_relation = if world_epoch == @world_epoch && !@world_facts_invalidated &&
          !@owner_refinement_disabled && receiver_owner_refinement_enabled? &&
          @typed_block_relation_events.length < 128
        @frozen_symbol_block_relation.prove(record:record,self_context:self_context,
          runtime_bound:@self_class_result_gate&.dig('enabled') == true && !@self_class_result_disabled,
          constants_stable:!@constant_facts_invalidated,world_epoch:world_epoch)
      end
      array_self_relations = array_block_self_relations_for(record,self_context,static_classref_sites,world_epoch:world_epoch)
      field_self_relations = field_block_self_relations_for(record,self_context,class_field_flow,world_epoch:world_epoch)
      keyword_relations = rbs_keyword_yield_relations_for(record,world_epoch:world_epoch)
      scope.child_edges.each do |edge|
        if scoped_pcs
          child_index = instructions.index { |row| row['pc'] == edge['pc'] }
          next unless child_index && scoped_pcs.include?(child_index)
        end
        child_id = edge['target_irep']
        unless valid_irep_id(child_id)
          widen(record['id'], {'pc'=>edge['pc'],'op'=>edge['op']},
            'callable child reference is malformed or missing; retain the complete catalogs',
            category: 'callable_catalog')
          @analysis_failed = true
          next
        end
        reason = if edge['producer_kind'] == 'conservative_all_child_fallback'
          'nested child execution body (callable scope fallback)'
        else
          "reachable #{edge['op']} #{edge['producer_kind']} child body"
        end
        child_context = if edge['producer_kind'] == 'conservative_all_child_fallback'
          # Preserve legacy captured-name propagation on fail-closed paths.
          child_name_context
        elsif %w[BLOCK LAMBDA EXEC].include?(edge['op'])
          child_name_context
        end
        if edge['producer_kind']=='closure_creation' && %w[BLOCK LAMBDA].include?(edge['op']) &&
            @callable_instruction_scope_enabled && strict_host_owner_gate_current? &&
            @fact_effect_runtime_bound == true && fact_effect_runtime_bound? &&
            NativeOpcodeSymbolEffects.unpublished_frame?(@snapshot)
          creation_index=instructions.index { |row|row['pc']==edge['pc'] }
          by_pc=instructions.each_with_index.to_h { |row,i|[row['pc'],i] }
          by_pc[record['ilen']]=instructions.length
          captured=LiveCapturedSymbolFlow.prove(snapshot:@snapshot,record:record,instruction:instructions[creation_index],
            state:cfg[:states][creation_index],runtime_bound:true,
            stable_slot:->(slot) { symbol_register_stable_across_child_calls?(record,slot) },
            successors:->(at) { successors(record,at,by_pc) })
          unless captured.empty?
            child_context=(child_context || {}).merge(captured).freeze
            (@live_captured_symbol_events ||= []) << {'parent_irep'=>record['id'],
              'child_irep'=>child_id,'pc'=>edge['pc'],'context'=>name_context_manifest(captured)}
          end
        end
        # Closure producers may be rebound by native invocation (notably
        # Class.new/Module.new), and unknown callback paths can call a body
        # under a different self. Keep captured lexical self at TOP here.
        if block_relation && edge['op'] == 'BLOCK' &&
            edge['producer_kind'] == 'closure_creation' &&
            edge['pc'] == block_relation['block_pc'] && child_id == block_relation['child_irep']
          @typed_block_relation_events << block_relation.reject { |key,_| key == 'self_context' }.merge(
            'parent_irep'=>record['id'],'lexical_self'=>self_context_manifest(self_context))
          # Separate singleton Symbol contexts avoid overflowing the finite-name
          # cap and preserve each receiver/argument combination for joining.
          block_relation['selector_names'].each do |name|
            enqueue(child_id,record['id'],'source-proven frozen Array element yield',
              site:{'irep'=>record['id'],'pc'=>edge['pc'],'op'=>'BLOCK'},
              name_context:child_context,self_context:self_context,
              first_argument_context:failed_selector_argument_context(name),
              lexical_super_names:@active_work_context&.dig('lexical_super_names'))
          end
          next
        end
        keyword_relation=keyword_relations.find { |r|r['child_irep']==child_id && r['block_pc']==edge['pc'] && edge['op']=='BLOCK' && edge['producer_kind']=='closure_creation' }
        if keyword_relation
          (@rbs_keyword_yield_events ||= []) << keyword_relation.merge('parent_irep'=>record['id'],'world_epoch'=>world_epoch)
          keyword_relation['key_names'].each do |name|
            enqueue(child_id,record['id'],'source-proven closed keyword Hash key yield',
              site:{'irep'=>record['id'],'pc'=>edge['pc'],'op'=>'BLOCK'},name_context:child_context,
              first_argument_context:failed_selector_argument_context(name),lexical_super_names:@active_work_context&.dig('lexical_super_names'))
          end
          next
        end
        self_relation=array_self_relations.find { |r|r['child_irep']==child_id && r['block_pc']==edge['pc'] && edge['op']=='BLOCK' && edge['producer_kind']=='closure_creation' }
        field_self_relation=field_self_relations.find { |r|r['child_irep']==child_id && r['block_pc']==edge['pc'] && edge['op']=='BLOCK' && edge['producer_kind']=='closure_creation' }
        child_self_context = self_relation || field_self_relation ? self_context : nil
        if self_relation
          @array_block_self_events << self_relation.merge('parent_irep'=>record['id'],'world_epoch'=>world_epoch,'self_context'=>self_context_manifest(self_context))
          reason='source-proven Array block lexical self'
        end
        if field_self_relation
          @field_block_self_events << field_self_relation.merge('parent_irep'=>record['id'],'world_epoch'=>world_epoch,'self_context'=>self_context_manifest(self_context))
          reason='source-proven field block lexical self'
        end
        lexical_names = %w[BLOCK LAMBDA].include?(edge['op']) && edge['producer_kind']=='closure_creation' ?
          @active_work_context&.dig('lexical_super_names') : nil
        enqueue(child_id, record['id'], reason, site: edge['pc'] &&
          {'irep'=>record['id'],'pc'=>edge['pc'],'op'=>edge['op']}, name_context: child_context,
          self_context: child_self_context, lexical_super_names: lexical_names)
      end
      (scoped_indices || scope.reachable_indices).each do |index|
        instruction = instructions.fetch(index)
        @visited_sites += 1
        @step_count += 1
        if @step_count > @max_steps
          widen(record['id'], instruction, 'execution-closure instruction budget exceeded', category: 'budget')
          @analysis_failed = true
          return
        end
        op = instruction.fetch('op')
        args = instruction.fetch('args', [])
        unless supported_opcode?(op)
          widen(record['id'], instruction, "unknown opcode #{op}", category: 'unknown_opcode')
          next
        end

        fixed_id = instruction.dig('core_fixed', 'id')
        enqueue(fixed_id, record['id'], 'instruction fixed-helper target', site: site(record, instruction)) if fixed_id
        if %w[GETCONST GETMCNST].include?(op)
          constant = record.fetch('symbols', [])[args[1]]
          add_autoload_target(constant, record, instruction) if constant.is_a?(String)
        end

        if op == 'ALIAS'
          disable_owner_refinement!(irep_id: record['id'], instruction: instruction,
            reason: 'reachable ALIAS opcode')
          record_alias_execution_dependencies(record, instruction)
          next
        elsif op == 'UNDEF'
          disable_owner_refinement!(irep_id: record['id'], instruction: instruction,
            reason: 'reachable UNDEF opcode')
          record_undef_execution_dependencies(record, instruction)
          next
        elsif NativeConstantMutationEffects::OPCODES.include?(op) && constant_mutation_classification_enabled?
          record_constant_mutation(op, record: record, instruction: instruction, route: 'constant_opcode')
        elsif WORLD_MUTATIONS.include?(op)
          widen(record['id'], instruction, "reachable method-world mutation opcode #{op}", category: 'world_mutation')
        end
        activate_lifecycle_for_class_opcode(record, instruction, constructor_flow) if op == 'CLASS'
        if %w[CORECALL CORESELF FIXEDCALL FIXEDSELF FIXEDCALLB FIXEDSELFB].include?(op) && !fixed_id
          widen(record['id'], instruction, "#{op} has no validated fixed-helper target", category: 'fixed_helper')
        end
        if op == 'SUPER'
          expand_super(record, instruction, self_context, state: cfg[:states][index],
            first_argument_context: first_argument_context,
            lifecycle_receiver_fact: world_epoch == @world_epoch && !@world_facts_invalidated &&
              !@constant_facts_invalidated ? static_classref_sites[instruction['pc']]&.fetch('receiver_fact') : nil)
          next
        end

        # In the generated runtime ARYCAT calls vm_splat on A+1. When its
        # input is an Array, vm_splat only clones that Array and does not send
        # #to_a or re-enter Ruby. The name flow's ArrayNamePrefix represents
        # such a definite Array value, so do not add a fictitious callback
        # edge at this site.
        if op == 'ARYCAT' && args[0].is_a?(Integer) &&
            exact_array_register?(cfg[:states][index], args[0] + 1)
          next
        end

        selector = selector_for(record, instruction)
        if selector.nil? && selector_dispatch_opcode?(op)
          widen(record['id'], instruction, 'dispatch selector could not be decoded', category: 'dispatch_name')
        end
        next unless selector
        if rest_scope && rest_scope['empty_query_indices'].include?(index) &&
            private_rest_array_gate_current?(world_epoch) && retain_empty_array_query(record,instruction)
          next
        end

        if NativeEvalWrapperEffects.wrapper?(selector)
          record_native_eval_wrapper_effect_event(selector,
            site: site(record, instruction), route: 'ordinary_dispatch')
        end

        if instruction['core_operation']
          contract = RubyReentryContracts.for_instruction(snapshot: @snapshot,
            record_id: record['id'], instruction_index: index,
            authority: @ruby_reentry_authority)
          @ruby_reentry_events << {
            'site'=>site(record, instruction), 'operation'=>instruction['core_operation'],
            'state'=>contract.state, 'contract_reason'=>contract.reason,
            'contract_targets'=>contract.targets,
            'conformance'=>contract.conformance,
            'provenance'=>contract.provenance
          }
          if contract.known?
            if contract.state == 'none'
              # This is a source-authenticated compiler operation. Its private
              # selector is not an ordinary Ruby dispatch site; callback edges
              # (if any) are represented by the separate per-operation contract.
              next
            end
            callback_selectors = contract.callback_selectors
            if callback_selectors.nil?
              widen(record['id'], instruction,
                'Ruby reentry contract contains an open/dynamic callback selector',
                category: 'ruby_reentry')
              next
            end
            contract.targets.zip(callback_selectors).each do |target, callback|
              if (coverage=native_callback_catalog_coverage_reason(callback))
                add_rbs_interface_callbacks(callback,record,instruction)
                record_native_callback_catalog_coverage(contract.operation,callback,coverage,record:record,instruction:instruction)
                next
              end
              add_selector(callback, record, instruction,
                "Ruby reentry contract for #{contract.operation} (#{target['completeness']})")
              add_failed_selector_hook(callback, record, instruction,
                "Ruby callback #{callback} may fail selector lookup")
              if callback == 'call'
                @dispatch_events << {'site'=>site(record, instruction),
                  'selector'=>'<callable-value>',
                  'reason'=>"#{contract.operation} may invoke a default/block callable through #call",
                  'targets'=>[], 'contract_operation'=>contract.operation}
              end
            end
            next
          end
        end

        if NativeConstantMutationEffects::SELECTORS.include?(selector) && constant_mutation_classification_enabled?
          record_constant_mutation(selector, record: record, instruction: instruction, route: 'ordinary_dispatch')
        elsif WORLD_MUTATIONS.include?(op) || world_mutation_selector?(selector)
          widen(record['id'], instruction, "reachable method-world mutation #{op}/#{selector}", category: 'world_mutation')
        elsif CONSTANT_WORLD_MUTATIONS.include?(selector)
          # RuntimeSourceLoaderBoundary can remove loader call barriers, but it
          # does not make a reachable constant-table mutation safe for a
          # previously captured ClassRef lookup fact.
          disable_owner_refinement!(irep_id: record['id'], instruction: instruction,
            reason: "reachable constant-world mutation #{selector}")
        end

        # The operation itself may dispatch to an application override of
        # send/__send__/public_send or a reflection API. Track it separately
        # from the selector stored in the dynamic argument.
        record_native_producer(selector, record, instruction, cfg[:states][index],
          self_context: self_context, world_epoch: world_epoch)
        contribute_method_value_invocations(record,instruction,block_presence_context,world_epoch:world_epoch)
        implicit_self = op.start_with?('SSEND')
        constructor_site = constructor_sites_by_pc[instruction['pc']]
        lifecycle_site = static_classref_sites[instruction['pc']]
        receiver_fact = if lifecycle_site &&
            world_epoch == @world_epoch && !@world_facts_invalidated
          lifecycle_site['receiver_fact']
        end
        receiver_owner_candidates = if selector == 'new' && constructor_site
          classref_owner_candidates_for_direct_new(constructor_site, record, instruction,
            constructor_flow: constructor_flow, world_epoch: world_epoch)
        end
        if selector != 'new'
          receiver_owner_candidates = classref_owner_candidates_for_static_send(
            static_classref_sites[instruction['pc']], record, instruction,
            constructor_flow:constructor_flow, world_epoch:world_epoch)
          receiver_owner_candidates ||= handler_classref_owner_candidates(rescue_flow,
            record, instruction, world_epoch: world_epoch)
        end
        first_argument_fact = if lifecycle_site &&
            world_epoch == @world_epoch && !@world_facts_invalidated
          lifecycle_site['first_argument_fact']
        end
        dispatch_argument_context = dispatch_first_argument_context(
          record, instruction, selector, cfg[:states][index])
        if dispatch_argument_context && lifecycle_site &&
            argument_type_transfer_current?(record, instruction, constructor_flow, world_epoch) &&
            lifecycle_site['positional_sequence'].is_a?(PositionalSequence)
          dispatch_argument_context=dispatch_argument_context.merge('positional_sequence'=>lifecycle_site['positional_sequence'])
          if fixed_type_call_shape?(record, instruction)
            dispatch_argument_context['argument_type_binding']='fixed_call'
          end
        end
        normal_receiver_flow = normal_receiver_value_flow_at_site(native_clone_flow,
          record, instruction, selector, world_epoch: world_epoch)
        if !normal_receiver_flow || !normal_receiver_flow[:bound]
          normal_receiver_flow = normal_receiver_value_flow_at_site(rescue_flow,
            record, instruction, selector, world_epoch: world_epoch) || normal_receiver_flow
        end
        if !normal_receiver_flow || !normal_receiver_flow[:bound]
          normal_receiver_flow = normal_receiver_value_flow_at_site(rbs_field_flow,
            record, instruction, selector, world_epoch: world_epoch) || normal_receiver_flow
        end
        if !normal_receiver_flow || !normal_receiver_flow[:bound]
          normal_receiver_flow = guarded_receiver_sites[instruction['pc']] || normal_receiver_flow
        end
        if !normal_receiver_flow || !normal_receiver_flow[:bound]
          normal_receiver_flow = array_receiver_flow_at_site(record, instruction, selector,
            cfg[:states][index], world_epoch: world_epoch) || normal_receiver_flow
        end
        if (!normal_receiver_flow || !normal_receiver_flow[:bound]) &&
            world_epoch == @world_epoch && !@world_facts_invalidated && !@owner_refinement_disabled &&
            native_call_callback_covered? && native_block_conversion_gate['enabled'] &&
            NativeCallbackReceivers.adjacent_current_block(snapshot:@snapshot,
              record:record,instruction:instruction,runtime_bound:true)
          bound=@receiver_dispatch_context.for_mapping('Proc#call')
          normal_receiver_flow={bound:bound,event:{'site'=>site(record,instruction),
            'flow_kind'=>'adjacent_current_block','world_epoch'=>world_epoch,
            'receiver_fact'=>bound&.to_h,'classification'=>'normalized current block; nil raises before lookup; no callback purity claim'}} if bound
        end
        if (!normal_receiver_flow || !normal_receiver_flow[:bound]) && !implicit_self &&
            self_context.is_a?(ReceiverDispatchContext::Bound) && self_context.lookup_roots &&
            %w[SEND SEND0 SENDB].include?(op) && @callable_instruction_scope_enabled &&
            strict_host_owner_gate_current? && world_epoch==@world_epoch &&
            !@world_facts_invalidated && !@owner_refinement_disabled
          aliases=(@self_receiver_alias ||= SelfReceiverAlias.new(@snapshot))
          if aliases.at?(record,index,args[0])
            normal_receiver_flow={bound:self_context,event:{'site'=>site(record,instruction),
              'world_epoch'=>world_epoch,'flow_kind'=>'certified_entry_self_alias',
              'receiver_fact'=>self_context.to_h,'effects_proven'=>false}}
          end
        end
        normal_receiver_bound = normal_receiver_flow && normal_receiver_flow[:bound]
        normal_receiver_flow_event = normal_receiver_flow && normal_receiver_flow[:event]
        if !normal_receiver_bound && lifecycle_site &&
            argument_type_transfer_current?(record, instruction, constructor_flow, world_epoch)
          type = lifecycle_site['receiver_fact']&.instance_type
          bound = @receiver_dispatch_context.for_instance_type(type)
          if bound
            normal_receiver_bound = bound
            normal_receiver_flow_event = {'site'=>site(record,instruction), 'world_epoch'=>world_epoch,
              'flow_kind'=>'value_local_instance_type', 'receiver_fact'=>bound.to_h,
              'effects_proven'=>false}
          end
        end
        add_selector(selector, record, instruction, 'dispatch operation may select an application override',
          receiver_context: implicit_self ? self_context : nil, implicit_self: implicit_self,
          normal_receiver_bound: normal_receiver_bound,
          normal_receiver_flow: normal_receiver_flow_event,
          lifecycle_receiver_fact: receiver_fact,
          receiver_owner_candidates: receiver_owner_candidates,
          lifecycle_first_argument_fact: first_argument_fact,
          lifecycle_argument_count: lifecycle_site && lifecycle_site['argc'],
          lifecycle_producer_kind: 'direct_static_send',
          first_argument_context: dispatch_argument_context,
          block_presence_context: dispatch_block_presence(record, instruction,
            block_presence_context, world_epoch: world_epoch))

        # Every ordinary dispatch can miss independently of whether another
        # owner has a candidate body. The Symbol passed to method_missing is
        # the failed selector, which is distinct from the hook selector.
        # An explicit Ruby call to method_missing is handled above with its
        # actual first argument and must not recursively synthesize :method_missing.
        add_failed_selector_hook(selector, record, instruction,
          'unknown receiver may miss the static selector',
          receiver_context: implicit_self ? self_context : nil,
          implicit_self: implicit_self,
          normal_receiver_bound: normal_receiver_bound,
          normal_receiver_flow: normal_receiver_flow_event,
          receiver_owner_candidates: receiver_owner_candidates,
          original_arguments: dispatch_argument_context || call_argument_prefix(record,instruction,cfg[:states][index])) unless selector == 'method_missing'

        if DYNAMIC_SENDS.include?(selector)
          expand_dynamic_send(record, instruction, selector, cfg[:states][index])
        elsif REFLECTION_ALL.include?(selector)
          effect = metadata_enumeration_effect(selector)
          record_metadata_enumeration_effect_event(selector,
            site: site(record, instruction), effect: effect)
          unless effect['authorized_for_candidate_classification'] == true
            widen(record['id'], instruction, "#{selector} exposes an open method/selector inventory", category: 'reflection')
          end
        elsif REFLECTION_NAMED.include?(selector)
          expand_named_reflection(record, instruction, selector, cfg[:states][index])
        end
        record_native_block_conversion(record, instruction, constructor_flow,
          block_presence_context, world_epoch: world_epoch) if %w[SENDB SSENDB].include?(op)
        add_native_callbacks(selector, record, instruction)
        add_call_control_targets(op, record, instruction)
        if %w[SENDB SSENDB].include?(op) && !native_producer_contracts_bound?
          widen(record['id'], instruction,
            'block argument may be converted through to_proc or passed to an unmodeled native callback',
            category: 'native_reentry')
        end
        add_load_barrier_targets(selector, record, instruction)
      end
    end

    def selector_for(record, instruction)
      op = instruction['op']
      args = instruction.fetch('args', [])
      if SENDS.include?(op)
        record.fetch('symbols', [])[args[1]]
      else
        GenericReachability::IMPLICIT[op]
      end
    rescue StandardError
      nil
    end

    def selector_dispatch_opcode?(op)
      SENDS.include?(op) || GenericReachability::IMPLICIT.key?(op)
    end

    def add_rbs_interface_callbacks(selector, record, instruction, receiver_bound:nil)
      return unless @rbs_type_contracts
      @rbs_interface_callback_keys ||= Set.new
      @rbs_interface_callback_events ||= []
      interface_scope=RbsDispatchInterfaceScope.callbacks(types:@rbs_type_contracts,selector:selector,
        contexts:@receiver_dispatch_context,receiver_bound:receiver_bound,
        runtime_bound:receiver_bound.is_a?(ReceiverDispatchContext::Bound) && @receiver_dispatch_context &&
          receiver_owner_refinement_enabled? && !@owner_refinement_disabled && !@world_facts_invalidated)
      interface_scope['callbacks'].each do |callback|
        key = [record['id'], instruction['pc'], selector, callback, @world_epoch]
        next if @rbs_interface_callback_keys.include?(key)
        if @rbs_interface_callback_keys.length >= 20_000
          widen(record['id'], instruction, 'RBS interface callback budget exceeded', category: 'rbs_interface')
          return
        end
        @rbs_interface_callback_keys << key
        @rbs_interface_callback_events << {'site'=>site(record,instruction),
          'api_selector'=>selector,'callback_selector'=>callback,
          'receiver'=>'unknown; retain every candidate',
          'scope'=>'possible API match, including all RBS overloads; not proof of execution',
          'type_sources'=>@rbs_type_contracts.sources,'dispatch_interface_scope'=>interface_scope}
        reason = "RBS interface argument of #{selector}: possible #{callback} call"
        add_selector(callback, record, instruction, reason)
        add_failed_selector_hook(callback, record, instruction, reason)
      end
    end

    def add_selector(selector, record, instruction, reason, receiver_context: nil,
                     implicit_self: false, target_self_context: :owner_lookup,
                     lifecycle_receiver_fact: nil, lifecycle_first_argument_fact: nil,
                     lifecycle_argument_count: nil, lifecycle_producer_kind: nil,
                     first_argument_context: nil, receiver_owner_candidates: nil,
                     normal_receiver_bound: nil, normal_receiver_flow: nil,
                     block_presence_context: nil, captured_entries: nil)
      if NativeConstantMutationEffects::SELECTORS.include?(selector.to_s) && constant_mutation_classification_enabled?
        record_constant_mutation(selector.to_s, record: record, instruction: instruction, route: 'selector_candidate')
      elsif world_mutation_selector?(selector.to_s)
        widen(record['id'], instruction, "reachable method-world mutation selector #{selector}",
          category: 'world_mutation')
      end
      activate_native_proc_composition(selector.to_s, record:record, instruction:instruction,
        receiver_bound: implicit_self ? receiver_context : normal_receiver_bound, reason:reason)
      add_rbs_interface_callbacks(selector.to_s,record,instruction,
        receiver_bound:implicit_self ? receiver_context : normal_receiver_bound)
      native_alias_producer_origins(selector, record: record, instruction: instruction,
        receiver_bound: implicit_self ? receiver_context : normal_receiver_bound,
        receiver_fact: lifecycle_receiver_fact, first_argument_fact: lifecycle_first_argument_fact,
        argument_count: lifecycle_argument_count)
      activate_native_copy_callbacks(selector.to_s,record,instruction,reason,
        receiver_bound: implicit_self ? receiver_context : normal_receiver_bound)
      if selector.to_s == 'new'
        activate_native_lifecycle_for_new(record, instruction, reason,
          receiver_fact: lifecycle_receiver_fact,
          first_argument_fact: lifecycle_first_argument_fact,
          argument_count: lifecycle_argument_count,
          first_argument_context: first_argument_context,
          producer_kind: lifecycle_producer_kind || 'unbounded_selector_route')
      elsif selector.to_s == 'exception'
        activate_native_exception_lifecycle(record, instruction, reason,
          producer_kind: lifecycle_producer_kind || 'unbounded_selector_route')
      end
      rows = captured_entries || @entries_by_selector[selector.to_s] || []
      all_rows = rows
      receiver_filter_context = if implicit_self
        receiver_context
      else
        normal_receiver_bound
      end
      refine_receiver = captured_entries.nil? && receiver_filter_context.is_a?(ReceiverDispatchContext::Bound) &&
        !@owner_refinement_disabled && !@world_facts_invalidated &&
        receiver_owner_refinement_enabled?
      rows = rows.select do |row|
        @receiver_dispatch_context.mapping_owner_possible?(receiver_filter_context, row['mapping'])
      end if refine_receiver
      receiver_rows_after = rows
      classref_rows_before = rows
      lookup_selector = selector_for(record, instruction)
      classref_lookup_branch = if selector.to_s == 'new'
        'success_candidate'
      elsif selector.to_s == 'method_missing' &&
          first_argument_context_signature(first_argument_context).first(3) == [true, :symbols, ['new']]
        'missing_hook_candidate'
      elsif receiver_owner_candidates.is_a?(Set) && selector.to_s == lookup_selector
        'success_candidate'
      elsif receiver_owner_candidates.is_a?(Set) && selector.to_s == 'method_missing' &&
          first_argument_context_signature(first_argument_context).first(3) == [true, :symbols, [lookup_selector]]
        'missing_hook_candidate'
      end
      refine_classref = !classref_lookup_branch.nil? &&
        static_selector_instruction?(record, instruction, lookup_selector) &&
        receiver_owner_candidates.is_a?(Set) && receiver_owner_candidates.frozen? &&
        @classref_dispatch_context&.metadata_complete? &&
        !@owner_refinement_disabled && !@world_facts_invalidated &&
        receiver_owner_refinement_enabled?
      if refine_classref
        rows = rows.select do |row|
          owner = row['mapping'].split('#', 2).first
          !@classref_dispatch_context.known_owner?(owner) || receiver_owner_candidates.include?(owner)
        end
        record_constructor_owner_proof_event(record, instruction,
          receiver_owner_candidates, classref_rows_before, rows, dispatch_selector: selector.to_s)
      end
      if rows.empty?
        event = dispatch_event(record, instruction, selector, reason, [])
        event['implicit_self_context'] = self_context_manifest(receiver_context) if implicit_self
        event['normal_receiver_value_flow'] = normal_receiver_value_flow_manifest(
          normal_receiver_flow, applied: refine_receiver,
          reason: refine_receiver ? nil : normal_receiver_refinement_disabled_reason(normal_receiver_flow)) if normal_receiver_flow
        if selector.to_s == 'method_missing' && first_argument_context
          event['method_missing_first_argument'] = first_argument_context_manifest(first_argument_context)
        elsif first_argument_context
          event['ordinary_first_argument_context'] = first_argument_context_manifest(first_argument_context)
        end
        if refine_receiver
          event['receiver_owner_refinement'] = receiver_owner_refinement(all_rows, receiver_rows_after,
            receiver_filter_context, applied: true,
            context_role: implicit_self ? 'self_context' : 'receiver_context')
        elsif receiver_filter_context.is_a?(ReceiverDispatchContext::Bound)
          event['receiver_owner_refinement'] = receiver_owner_refinement(all_rows, receiver_rows_after,
            receiver_filter_context, applied: false,
            context_role: implicit_self ? 'self_context' : 'receiver_context',
            reason: implicit_self ? receiver_owner_refinement_disabled_reason :
              normal_receiver_refinement_disabled_reason(normal_receiver_flow))
        end
        attach_classref_refinement(event,
          classref_rows_before, rows, receiver_owner_candidates, applied: refine_classref,
          record: record, instruction: instruction) if classref_lookup_branch
        @dispatch_events << event
        return
      end
      targets = []
      rows.each do |row|
        id = valid_irep_id(row['target_irep'])
        next unless id
        targets << id
        @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], id],
          'selector'=>selector.to_s,'site'=>site(record, instruction),'reason'=>reason}
        name_context = method_mapping_name_context(row)
        mapped_self_context = if target_self_context == :top
          nil
        elsif @owner_refinement_disabled || @world_facts_invalidated
          nil
        elsif implicit_self && receiver_context
          receiver_context
        elsif normal_receiver_bound.is_a?(ReceiverDispatchContext::Bound)
          normal_receiver_bound
        elsif receiver_context
          receiver_context
        else
          @receiver_dispatch_context.for_mapping(row['mapping'])
        end
        mapped_self_context = @receiver_dispatch_context.for_method_entry(
          mapped_self_context, row['mapping']) if mapped_self_context
        entry_instruction = @records[id]&.fetch('instructions', [])&.first
        entry_spec = entry_instruction && entry_instruction['args']&.first
        has_block_slot = entry_instruction && entry_instruction['op'] == 'ENTER' &&
          entry_spec.is_a?(Integer) && (entry_spec & 1) == 1
        enqueue_method_entry(id, record['id'], "selector #{selector}: #{reason}", site: site(record, instruction),
          name_context: name_context, self_context: mapped_self_context,
          first_argument_context: first_argument_context,
          block_presence_context: has_block_slot ? block_presence_context : nil)
      end
      event = dispatch_event(record, instruction, selector, reason, targets.uniq.sort)
      event['block_presence_context'] = block_presence_context || 'TOP'
      event['implicit_self_context'] = self_context_manifest(receiver_context) if implicit_self
      event['normal_receiver_value_flow'] = normal_receiver_value_flow_manifest(
        normal_receiver_flow, applied: refine_receiver,
        reason: refine_receiver ? nil : normal_receiver_refinement_disabled_reason(normal_receiver_flow)) if normal_receiver_flow
      if selector.to_s == 'method_missing' && first_argument_context
        event['method_missing_first_argument'] = first_argument_context_manifest(first_argument_context)
      elsif first_argument_context
        event['ordinary_first_argument_context'] = first_argument_context_manifest(first_argument_context)
      end
      if refine_receiver
        event['receiver_owner_refinement'] = receiver_owner_refinement(all_rows, receiver_rows_after,
          receiver_filter_context, applied: true,
          context_role: implicit_self ? 'self_context' : 'receiver_context')
      elsif receiver_filter_context.is_a?(ReceiverDispatchContext::Bound)
        event['receiver_owner_refinement'] = receiver_owner_refinement(all_rows, receiver_rows_after,
          receiver_filter_context, applied: false,
          context_role: implicit_self ? 'self_context' : 'receiver_context',
          reason: implicit_self ? receiver_owner_refinement_disabled_reason :
            normal_receiver_refinement_disabled_reason(normal_receiver_flow))
      end
      attach_classref_refinement(event,
        classref_rows_before, rows, receiver_owner_candidates, applied: refine_classref,
        record: record, instruction: instruction) if classref_lookup_branch
      @dispatch_events << event
    end

    def static_selector_instruction?(record, instruction, expected)
      return false unless record.is_a?(Hash) && instruction.is_a?(Hash) && SENDS.include?(instruction['op'])
      selector_for(record, instruction) == expected
    rescue StandardError
      false
    end

    def classref_owner_refinement_manifest(before_rows, after_rows, candidates, applied:, reason: nil)
      before_rows = [] unless before_rows.is_a?(Array)
      after_rows = [] unless after_rows.is_a?(Array)
      result = {'applied'=>applied == true,
        'candidate_owner_count'=>candidates.is_a?(Set) ? candidates.length : nil,
        'candidate_mapping_count_before'=>before_rows.length,
        'candidate_mapping_count_after'=>after_rows.length}
      result['reason'] = reason if reason
      result
    end

    def attach_classref_refinement(event, before_rows, after_rows, candidates,
        applied:, record:, instruction:)
      block_send = %w[SENDB SSENDB].include?(instruction['op'])
      reason = unless applied
        if block_send
          proof = @classref_block_operand_proofs&.fetch([record['id'], instruction['pc']], nil)
          if !strict_host_owner_gate_current? || !native_lifecycle_activation_enabled?
            'current source-bound Host, semantic pins, producer and root obligations are required'
          elsif @owner_refinement_disabled || @world_facts_invalidated
            'reachable method-world mutation disables owner filtering'
          elsif !proof&.supported?
            proof&.reason || 'the explicit block operand has no current bounded value-kind proof'
          else
            'no exact current direct-new ClassRef owner superset was produced'
          end
        else
          classref_owner_refinement_disabled_reason('new', record, instruction, candidates)
        end
      end
      refinement = classref_owner_refinement_manifest(before_rows, after_rows,
        candidates, applied: applied, reason: reason)
      if block_send
        proof = @classref_block_operand_proofs&.fetch([record['id'], instruction['pc']], nil)
        refinement['block_operand_proof'] = proof.to_h if proof
      end
      refinement['lookup_selector'] = selector_for(record, instruction)
      refinement['candidate_selector'] = event['selector']
      event[block_send ? 'classref_block_owner_refinement' : 'classref_owner_refinement'] = refinement
    end

    def classref_owner_refinement_disabled_reason(selector, record, instruction, candidates)
      return 'selector is not a direct static new send' unless
        selector.to_s == 'new' && static_selector_instruction?(record, instruction, 'new')
      return '&block to_proc may run before receiver lookup; block sends keep all new owners' if
        %w[SENDB SSENDB].include?(instruction['op'])
      return 'reachable method-world mutation disables owner filtering' if @owner_refinement_disabled || @world_facts_invalidated
      return 'current source-bound host_call_json_env audit and semantic source pins are required' unless
        strict_host_owner_gate_current?
      return 'CallableScopeSemanticPins are not current' unless
        @callable_semantic_source_pins.is_a?(Hash) && @callable_semantic_source_pins['supported'] == true
      return 'class graph is incomplete' unless @classref_dispatch_context&.metadata_complete?
      return 'no exact direct-new ClassRef owner superset was produced' unless candidates.is_a?(Set)
      return 'current source-bound host_call_json_env audit and semantic source pins are required' unless
        receiver_owner_refinement_enabled?
      'ClassRef owner refinement is unavailable'
    rescue StandardError
      'ClassRef owner refinement is unavailable'
    end

    def record_constructor_owner_proof_event(record, instruction, candidates, before_rows, after_rows, dispatch_selector: 'new')
      return unless record.is_a?(Hash) && instruction.is_a?(Hash) && candidates.is_a?(Set)
      event_key = [record['id'], instruction['pc'], instruction['op'], @world_epoch, candidates, dispatch_selector]
      return unless @constructor_owner_proof_event_keys.add?(event_key)

      unknown_count = 0
      excluded_owner_count = 0
      before_rows.each do |row|
        owner = row['mapping'].split('#', 2).first
        if !@classref_dispatch_context.known_owner?(owner)
          unknown_count += 1
        elsif !candidates.include?(owner)
          excluded_owner_count += 1
        end
      end
      @constructor_owner_proof_events << {
        'site'=>site(record, instruction), 'world_epoch'=>@world_epoch,
        'lookup_selector'=>selector_for(record, instruction), 'candidate_selector'=>dispatch_selector,
        'candidate_owner_count'=>candidates.length,
        'candidate_mapping_count_before'=>before_rows.length,
        'candidate_mapping_count_after'=>after_rows.length,
        'excluded_known_mapping_count'=>excluded_owner_count,
        'unknown_mapping_count_retained'=>unknown_count
      }
    rescue StandardError
      nil
    end

    # Consume exact ClassRef provenance only for fixed ordinary explicit sends.
    # The same owner set restricts the success and missing-hook obligations.
    def classref_owner_candidates_for_static_send(row, record, instruction,
        constructor_flow:, world_epoch:)
      return unless row.is_a?(Hash) && constructor_flow.is_a?(ConstructorReceiverFlow::Result) &&
        constructor_flow.irep_id == record['id'] && constructor_flow.complete? &&
        constructor_flow.constant_world_stable == true &&
        constructor_flow.stability_breakers.is_a?(Array) && constructor_flow.stability_breakers.empty?
      return unless row['direct_static'] == true && row['site'] == site(record,instruction) &&
        row['selector'] == selector_for(record,instruction) && row['selector'] != 'new'
      return if @constant_facts_invalidated || @owner_refinement_disabled || @world_facts_invalidated
      @classref_dispatch_context&.possible_lookup_owners_for_static_send(row['receiver_fact'],
        instruction:instruction, strict_host_gate:strict_host_owner_gate_current?,
        semantic_pins_current:@callable_semantic_source_pins.is_a?(Hash) &&
          @callable_semantic_source_pins['supported'] == true,
        world_epoch_current:world_epoch == @world_epoch,
        owner_refinement_enabled:receiver_owner_refinement_enabled?)
    rescue StandardError, SystemStackError
      nil
    end

    def classref_owner_candidates_for_direct_new(constructor_site, record, instruction,
        constructor_flow:, world_epoch:)
      return unless constructor_site.is_a?(Hash) && record.is_a?(Hash) && instruction.is_a?(Hash)
      return unless selector_for(record, instruction) == 'new' &&
        static_selector_instruction?(record, instruction, 'new') &&
        %w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(instruction['op']) &&
        constructor_site['selector'] == 'new' && constructor_site['direct_static'] == true
      return unless constructor_site_flow_valid?(constructor_flow, constructor_site,
        record, instruction)
      # A method/constant world mutator on any reachable path prevents using
      # this body's snapshot-derived class graph, even if the mutator occurs
      # after this send in instruction order.
      return unless constructor_flow.respond_to?(:stability_breakers) &&
        constructor_flow.stability_breakers.is_a?(Array) && constructor_flow.stability_breakers.empty?
      if %w[SENDB SSENDB].include?(instruction['op'])
        proof = classref_block_operand_proof(record, instruction,
          constructor_flow: constructor_flow, world_epoch: world_epoch)
        return unless proof&.supported?
      end

      site_row = constructor_site['site']
      return unless site_row.is_a?(Hash) && site_row['irep'] == record['id'] &&
        site_row['pc'] == instruction['pc'] && site_row['op'] == instruction['op']

      world_epoch_current = world_epoch == @world_epoch && !@world_facts_invalidated
      strict_host_gate = strict_host_owner_gate_current?
      semantic_pins_current = @callable_semantic_source_pins.is_a?(Hash) &&
        @callable_semantic_source_pins['supported'] == true && receiver_owner_refinement_enabled?
      owner_refinement_enabled = !@owner_refinement_disabled && receiver_owner_refinement_enabled?
      @classref_dispatch_context&.possible_lookup_owners(constructor_site['receiver_fact'],
        direct_static_new_site: true,
        strict_host_gate: strict_host_gate,
        semantic_pins_current: semantic_pins_current,
        world_epoch_current: world_epoch_current,
        owner_refinement_enabled: owner_refinement_enabled)
    rescue StandardError, SystemStackError
      nil
    end

    # An ensure/rescue suffix does not invalidate facts on normal-entry paths
    # before its first protected range. Rebuild that bounded region against
    # the current record; a stored receipt alone never grants authority or
    # marks the whole handler-bearing body complete.
    def constructor_site_flow_valid?(flow, constructor_site, record, instruction)
      return false unless flow.is_a?(ConstructorReceiverFlow::Result) &&
        flow.irep_id == record['id']
      return true if flow.complete?
      receipt = constructor_site['site_scope']
      return false unless receipt.is_a?(Hash)
      current = HandlerFreePrefix.new(@snapshot).analyze(record).
        site_receipt(instruction['pc'])
      current.is_a?(Hash) && current == receipt &&
        current['site_op'] == instruction['op']
    rescue StandardError, SystemStackError
      false
    end

    def classref_block_operand_proof(record, instruction, constructor_flow:, world_epoch:)
      return unless native_lifecycle_activation_enabled? && native_producer_contracts_bound? &&
        strict_host_owner_gate_current? && receiver_owner_refinement_enabled? &&
        !@owner_refinement_disabled && !@world_facts_invalidated && world_epoch == @world_epoch &&
        @callable_semantic_source_pins['supported'] == true
      args = instruction['args']
      # Packed and keyword layouts remain conservative in ConstructorReceiverFlow.
      return unless args.is_a?(Array) && args.length == 3 &&
        args[0].is_a?(Integer) && args[2].is_a?(Integer) && args[2].between?(0, 14)
      operand = args[0] + args[2] + 1
      key = [record['id'], instruction['pc']]
      proof = @block_argument_flow.prove(record: record, instruction: instruction,
        operand_register: operand, source_bound_entry: true,
        noncallback_constant_sites: Array(constructor_flow.noncallback_constant_sites),
        preserve_callback_locals: call_frame_effect_gate['enabled'] == true)
      @classref_block_operand_proofs[key] = proof
      proof
    rescue StandardError, SystemStackError
      nil
    end

    def strict_host_owner_gate_current?
      return false unless @runtime_edge_audit_validation.is_a?(Hash) &&
        @runtime_edge_audit_validation['validated_for_compiler_context'] == true &&
        @runtime_edge_audit&.entry_contract == 'host_call_json_env' &&
        @runtime_edge_audit.instance_of?(ChiburuPrototype::NativeRuntimeEdgeAudit::Result) &&
        @compiler_context && @compiler_context.instance_variable_get(:@snapshot).equal?(@snapshot)
      true
    rescue StandardError
      false
    end

    def classref_dispatch_context_summary
      {'class_graph_complete'=>@classref_dispatch_context&.metadata_complete? == true,
        'owner_filter_enabled'=>receiver_owner_refinement_enabled? && !@owner_refinement_disabled,
        'candidate_owner_proof_count'=>@constructor_owner_proof_events.length,
        'semantics'=>'direct static new receiver ClassRef lookup-owner superset; no winner, visibility, or app/core precedence selected',
        'unknown_mapping_owner_policy'=>'retain mappings whose owner is absent from the validated class graph'}
    end

    def receiver_owner_refinement_disabled_reason
      if @owner_refinement_disabled
        'reachable method-world mutation globally disables owner filtering'
      elsif !receiver_owner_refinement_enabled?
        'current source-bound host_call_json_env audit and semantic source pins are required for owner filtering'
      else
        'receiver lookup ancestry is unavailable or incomplete; retain every selector owner'
      end
    end

    def add_failed_selector_hook(selector, record, instruction, reason,
                                 receiver_context: nil, implicit_self: false,
                                 normal_receiver_bound: nil, normal_receiver_flow: nil,
                                 receiver_owner_candidates: nil, original_arguments: nil)
      name = selector.to_s
      return if name == 'method_missing'
      unless selector_name?(name)
        widen(record && record['id'], instruction,
          "failed selector #{name.inspect} cannot be represented as a valid selector Symbol; retain all mappings",
          category: 'dynamic_selector')
        return
      end

      record_method_missing_seed_event(name, record, instruction, reason,
        status: 'finite_implicit_failed_selector')

      add_selector('method_missing', record, instruction, reason,
        receiver_context: receiver_context, implicit_self: implicit_self,
        first_argument_context: failed_selector_argument_context(name, original_arguments:original_arguments),
        normal_receiver_bound: normal_receiver_bound,
        normal_receiver_flow: normal_receiver_flow,
        receiver_owner_candidates: receiver_owner_candidates)
    end

    def failed_selector_argument_context(name, original_arguments: nil)
      return nil unless selector_name?(name)
      failed_name = MethodEntryNameFlow::SymbolNameSet.new(
        names: Set[name.dup.freeze].freeze).freeze
      ArgumentPrefixRelations.prepend({'names'=>failed_name, 'present'=>true},original_arguments)
    end

    def explicit_method_missing_argument_context(instruction, state)
      op = instruction['op']
      args = instruction.fetch('args', [])
      unless SENDS.include?(op)
        return {'names'=>nil, 'present'=>nil}
      end

      count = %w[SEND0 SSEND0].include?(op) ? 0 : send_positional_count(args[2])
      return {'names'=>nil, 'present'=>nil} if count.nil? || count == 15
      return {'names'=>nil, 'present'=>false} if count.zero?

      register = args[0].is_a?(Integer) ? args[0] + 1 : nil
      {'names'=>immutable_symbol_name_fact(state && register && state[register]), 'present'=>true}
    rescue StandardError
      {'names'=>nil, 'present'=>nil}
    end

    # Context for the static operation itself. Packed positional extraction is
    # allowed here only for the concrete ArrayNamePrefix domain; the dynamic
    # selector operand is expanded separately and never reuses this context.
    def dispatch_first_argument_context(record, instruction, selector, state)
      decoded = fixed_block_argument_instruction(record, instruction) || instruction
      if selector == 'method_missing'
        return call_argument_prefix(record,decoded,state) || explicit_method_missing_argument_context(instruction, state)
      end

      ordinary = OrdinaryFirstArgumentFlow.context(record: record,
        instruction: decoded, state: state)
      return call_argument_prefix(record,decoded,state) || ordinary if ordinary
      return unless %w[SENDB SSENDB].include?(instruction['op'])

      args = instruction['args']
      return unless args.is_a?(Array) && args.length == 3 && args[0].is_a?(Integer)
      packed_register = args[0] + 1
      return unless state.is_a?(Hash) && state[packed_register].is_a?(ArrayNamePrefix)

      call_argument_prefix(record,instruction,state) || PackedPositionalFirstArgumentFlow.context(record: record,
        instruction: instruction, state: state)
    rescue StandardError
      nil
    end

    # Decode fixed positional arguments only after proving that the explicit
    # block is already nil/Proc. An arbitrary to_proc callback can replace
    # captured argument slots before the target call and therefore stays TOP.
    def fixed_block_argument_instruction(record, instruction)
      return unless %w[SENDB SSENDB].include?(instruction['op']) &&
        !instruction.key?('core_fixed') && !instruction.key?('core_operation')
      args=instruction['args'];work=@active_work_context
      return unless args.is_a?(Array) && args.length==3 && args[2].is_a?(Integer) &&
        args[2].between?(0,14) && work && work['id']==record['id'] &&
        native_block_conversion_gate['enabled']==true
      presence=dispatch_block_presence(record,instruction,work['block_presence_context'],world_epoch:work['world_epoch'])
      return unless %w[known_nil known_non_nil].include?(presence)
      @fixed_block_argument_events ||= []
      key=[record['id'],instruction['pc'],work['world_epoch'],presence]
      @fixed_block_argument_event_keys ||= Set.new
      if @fixed_block_argument_events.length<4096 && @fixed_block_argument_event_keys.add?(key)
        @fixed_block_argument_events << {'site'=>site(record,instruction),'positional_count'=>args[2],
          'block_presence'=>presence,'world_epoch'=>work['world_epoch'],
          'proof'=>'physical nil/Proc block; no guest to_proc before positional dispatch',
          'selection_authorized'=>false,'retention_authorized'=>false}
      end
      instruction.merge('op'=>instruction['op']=='SENDB' ? 'SEND' : 'SSEND')
    rescue StandardError, SystemStackError
      nil
    end

    def call_argument_prefix(record,instruction,state)
      fixed=ArgumentPrefixRelations.fixed(record,instruction,state)
      return fixed if fixed
      # Reuse the checked packed static-call decoder before consuming the
      # additional prefix slots. Keyword-rest Hashes remain separate.
      decoded=PackedPositionalFirstArgumentFlow.context(record:record,instruction:instruction,state:state)
      return unless decoded && instruction['args'].is_a?(Array)
      prefix=state.is_a?(Hash) && state[instruction['args'][0]+1]
      return unless prefix.is_a?(ArrayNamePrefix)
      forwarding=private_keyword_forwarding_for(record)
      index=record['instructions'].index(instruction)
      absent=instruction['args'][2]==15 || Array(forwarding['empty_keyword_call_indices']).include?(index)
      ArgumentPrefixRelations.from_array(prefix,keywords:absent ? 'none' : 'possible')
    rescue StandardError
      nil
    end

    # Native send consumes its selector argument before invoking the target.
    # Reflection producers do not share this argv: their consumers call later.
    def dynamic_target_first_argument_context(instruction, state)
      if ArgumentPrefixRelations.reviewed? && instruction.is_a?(Hash) &&
          %w[SEND SSEND SENDB SSENDB].include?(instruction['op']) &&
          instruction['args'].is_a?(Array) && instruction['args'].length==3 &&
          [15,255].include?(instruction['args'][2]) && !instruction.key?('core_operation') &&
          !instruction.key?('core_fixed') && native_producer_contracts_bound? && strict_host_owner_gate_current?
        base=instruction['args'][0]
        prefix=base.is_a?(Integer) && state.is_a?(Hash) && state[base+1]
        return ArgumentPrefixRelations.drop_selector(prefix,keywords:instruction['args'][2]==15 ? 'none' : 'possible') if prefix.is_a?(ArrayNamePrefix) && prefix.has_first==true
      end
      binding = NativeReentryActivationContracts.object_send_invocation_binding(instruction: instruction)
      return unless binding
      register = binding['first_argument_register']
      count=binding['target_positional_count']
      out={'names'=>immutable_symbol_name_fact(register && state && state[register]),
        'present'=>binding['first_argument_present']}
      if ArgumentPrefixRelations.reviewed? && binding['keyword_count']==0
        out['following']=ArgumentPrefixRelations.slot(register && state && state[register+1],count>1)
        out['keywords']='none'
      end
      sequence = current_call_type_sequence(instruction)
      if sequence
        out['positional_sequence'] = sequence.drop(1)
        out['argument_type_binding'] = 'fixed_call'
      end
      out
    rescue StandardError
      nil
    end

    # The API selector is argument zero of native send, not of its target.
    # Read only the current invocation's source-bound register analysis.
    def current_call_type_sequence(instruction)
      work = @active_work_context
      return unless work && %w[SEND SSEND SEND0 SSEND0].include?(instruction['op']) &&
        work['world_epoch'] == @world_epoch && !@world_facts_invalidated &&
        !@constant_facts_invalidated && !@owner_refinement_disabled &&
        native_producer_contracts_bound? && strict_host_owner_gate_current?
      key = [work['id'], name_context_signature(work['name_context']),
        self_context_signature(work['self_context']), work['world_epoch']]
      flow = @constructor_receiver_flow_results&.[](key)
      return unless flow && flow.complete? && flow.constant_world_stable == true
      row = Array(flow.dispatch_sites).find { |r| r['site'] == site(@records.fetch(work['id']), instruction) }
      sequence = row && row['positional_sequence']
      sequence if sequence.is_a?(PositionalSequence)
    rescue StandardError
      nil
    end

    # A plain fixed call copies its actual argument values before entering
    # Ruby. It does not require the separate proof for indexing a private rest
    # Array. Block conversion/packed calls keep that stronger existing gate.
    def argument_type_transfer_current?(record, instruction, flow, epoch)
      plain = fixed_type_call_shape?(record, instruction)
      return private_rest_array_gate_current?(epoch) unless plain
      flow && flow.complete? && flow.constant_world_stable == true &&
        native_lifecycle_activation_enabled? && strict_host_owner_gate_current? &&
        @fact_effect_runtime_bound == true && fact_effect_runtime_bound? &&
        epoch == @world_epoch && !@world_facts_invalidated &&
        !@constant_facts_invalidated && !@owner_refinement_disabled
    end

    def fixed_type_call_shape?(record, instruction)
      return false if instruction.key?('core_fixed') || instruction.key?('core_operation')
      return true if %w[SEND SSEND SEND0 SSEND0].include?(instruction['op'])
      return false unless %w[SENDB SSENDB].include?(instruction['op']) &&
        instruction['args'][2].between?(0,14) && native_block_conversion_gate['enabled'] == true
      NativeBlockConversion.adjacent_literal(snapshot:@snapshot,record:record,instruction:instruction)&.fetch('kind',nil) == 'nil_or_proc'
    end

    def dynamic_method_missing_argument_context(instruction, state)
      dynamic_target_first_argument_context(instruction, state)
    end

    def send_positional_count(encoded)
      return nil unless encoded.is_a?(Integer) && encoded.between?(0, 255)
      encoded & 15
    end

    def duplicate_first_argument_context(context)
      return nil unless context.is_a?(Hash)
      out={'names'=>scalar_name_fact(context['names']), 'present'=>context['present']}
      tail=ArgumentPrefixRelations.following(context)
      out['following']=tail if tail
      out['keywords']=context['keywords'] if context.key?('keywords')
      out['positional_sequence']=context['positional_sequence'] if context['positional_sequence'].is_a?(PositionalSequence)
      out['argument_type_binding']='fixed_call' if context['argument_type_binding']=='fixed_call'
      out
    end

    def first_argument_context_signature(context)
      return [:top] unless context.is_a?(Hash)
      names = context['names']
      symbol_names = names.is_a?(MethodEntryNameFlow::SymbolNameSet)
      values = symbol_names ? names.names : names
      values = values.to_a.sort if values.is_a?(Set)
      result=[context['present'], symbol_names ? :symbols : :strings, values]
      tail=ArgumentPrefixRelations.tail_signature(context)
      result << tail if tail
      if context['positional_sequence'].is_a?(PositionalSequence)
        result << nil unless tail
        result << context['positional_sequence'].to_h
      end
      if context['argument_type_binding']=='fixed_call'
        result << nil while result.length<5
        result << 'fixed_call'
      end
      result
    end

    def first_argument_context_manifest(context)
      signature = first_argument_context_signature(context)
      out={'present'=>signature[0], 'kind'=>signature[1].to_s,
        'names'=>signature[2].is_a?(Array) ? signature[2] : nil}
      if signature.length>3 && signature[3]
        out['keywords']=signature[3][0]
        out['following']={'present'=>signature[3][1],'names'=>signature[3][2]}
      end
      out['positional_sequence']=signature[4] if signature[4]
      out['argument_type_binding']=signature[5] if signature[5]
      out
    end

    def immutable_symbol_name_fact(value)
      value.is_a?(MethodEntryNameFlow::SymbolNameSet) ? scalar_name_fact(value) : nil
    end

    def add_native_callbacks(selector, record, instruction)
      callbacks = GenericReachability::NATIVE_CALLBACKS[selector]
      if callbacks && GenericReachability::ENUM_DISPATCH.include?(selector) &&
          native_producer_contracts_bound? && typed_enumerator_flow_gate['enabled'] == true
        # Current audited finite native calls remain independently rooted.
        # Dynamic descriptor calls are eagerly covered at every producer;
        # an unknown producer still forces full retention at finalization.
        callbacks = callbacks - NativeValues::ENUM_METHODS
      end
      return unless callbacks && !callbacks.empty?
      lifecycle_owns_initialize = selector == 'new' && native_lifecycle_activation_enabled?
      copy_callbacks = native_copy_activation_enabled? ?
        NativeCopyActivationContracts::PRODUCERS.fetch(selector, []) : []
      callbacks.each do |callback|
        if (coverage=native_callback_catalog_coverage_reason(callback))
          add_rbs_interface_callbacks(callback,record,instruction)
          record_native_callback_catalog_coverage(selector,callback,coverage,record:record,instruction:instruction)
          next
        end
        # For a source-bound `new` producer, the lifecycle activation below
        # supplies a receiver-specific initialize may-call superset. Keep the
        # other audited callbacks (notably Array conversion helpers) intact.
        next if lifecycle_owns_initialize && callback == 'initialize'
        # The same audited copy producer has already registered these edges
        # with its receiver domain. Do not reintroduce an unbounded duplicate.
        next if copy_callbacks.include?(callback)
        add_selector(callback, record, instruction, "declared callback superset for #{selector}")
        add_failed_selector_hook(callback, record, instruction,
          "declared Ruby callback #{callback} may miss selector lookup")
      end
      unless callback_coverage_authorized?
        widen(record['id'], instruction,
          "native callback edges for #{selector} lack complete source-callsite coverage; retain all mappings",
          category: 'native_callback_coverage')
      end
    end

    def initialize_native_method_missing_activation
      @native_method_missing_inventory = NativeMethodMissingContracts.project(
        audit_result: @runtime_edge_audit, generator: @compiler_context,
        snapshot: @snapshot, emitted_wat: @runtime_edge_audit&.emitted_wat)
      @native_method_missing_activation_gate = build_native_method_missing_activation_gate
    rescue StandardError, SystemStackError => error
      @native_method_missing_inventory = {
        'status'=>'UNKNOWN_METHOD_MISSING_LOOKUP_INVENTORY',
        'reason'=>"method_missing inventory initialization failed closed: #{error.class}",
        'fallback_required'=>true, 'selection_authorized'=>false,
        'retention_authorized'=>false
      }
      @native_method_missing_activation_gate = {
        'complete'=>false,
        'unresolved'=>['source_bound_method_missing_inventory']
      }
    end

    def build_native_method_missing_activation_gate
      inventory = @native_method_missing_inventory || {}
      boundary = inventory['emitter_source_boundary_complete'] == true &&
        source_loader_boundary_certified?
      source_complete = native_method_missing_source_inventory_valid?(inventory)
      families = @native_producer_families || {}
      family_ids = %w[symbol_to_proc_callback enumerator_method_dispatch
        object_send_api_dispatch active_method_super_dispatch method_descriptor_call_dispatch]
      family_shape = families.keys.sort == family_ids.sort
      family_entries = family_shape && families.values.all? do |row|
        row.is_a?(Hash) && row['unresolved'].is_a?(Array) && row['unresolved'].empty?
      end
      producer_inventory_join = native_method_missing_producer_inventory_join_valid?(inventory)
      callback_join = native_callback_selector_domain_join
      root_status = native_root_obligation_status({})
      base = {
        'compiler_context_validated'=>@runtime_edge_audit_validation['validated_for_compiler_context'] == true,
        'host_call_json_env'=>@runtime_edge_audit&.entry_contract == 'host_call_json_env',
        'strict_emitter_source_boundary'=>boundary,
        'complete_class_lookup_graph'=>@receiver_dispatch_context.metadata_complete? == true,
        'native_five_producer_contracts_bound'=>native_producer_contracts_bound? == true,
        'native_five_producer_snapshot_closure_complete'=>family_shape && family_entries,
        'native_callable_root_obligations_complete'=>root_status['complete'] == true,
        'native_method_missing_source_inventory_complete'=>source_complete,
        'native_method_missing_producer_inventory_join_complete'=>producer_inventory_join,
        'native_hash_send_domain_join_complete'=>native_hash_send_domain_join_valid?(inventory),
        'native_callback_selector_closure_complete'=>callback_join['complete'] == true,
        'unresolved_future_producer_families'=>family_shape,
        'raw_or_extension_route_excluded_by_strict_host_boundary'=>boundary
      }
      unresolved = base.filter_map { |name, value| name unless value == true }
      {
        'complete'=>unresolved.empty?,
        'conditions'=>base,
        'unresolved'=>unresolved,
        'native_callback_selector_domain_join'=>callback_join,
        'native_callback_selectors_uncovered'=>callback_join['uncovered'],
        'native_root_obligations'=>root_status,
        'candidate_claims'=>{
          'producer_coverage_complete'=>inventory['producer_coverage_complete'] == true,
          'argument_flow_coverage_complete'=>inventory['argument_flow_coverage_complete'] == true,
          'candidate_flags_used_as_standalone_veto'=>false
        },
        'semantics'=>'only the exact metadata-only native method_missing lookup root may be omitted; all dispatch misses retain finite failed-selector Symbols, and any later unbounded consumer widens back to the full mapping catalog'
      }
    rescue StandardError, SystemStackError => error
      {'complete'=>false, 'unresolved'=>['activation_gate_error'],
        'reason'=>"method_missing consumer gate failed closed: #{error.class}"}
    end

    def native_method_missing_source_inventory_valid?(inventory)
      return false unless inventory.is_a?(Hash) &&
        inventory['status'] == 'SOURCE_BOUND_METHOD_MISSING_LOOKUP_INVENTORY_CANDIDATE' &&
        inventory['compiler_context_validated'] == true &&
        inventory['source_pins_complete'] == true &&
        inventory['native_edge_coverage_complete'] == true &&
        inventory['native_method_missing_lookup_inventory_complete'] == true &&
        inventory['direct_missing_send_callsite_inventory_complete'] == true &&
        inventory['execution_callsite_inventory_complete'] == true &&
        inventory['failed_selector_prepend_contract_supported'] == true &&
        inventory['emitter_source_boundary_complete'] == true

      dsl = NativeMethodMissingContracts.dsl
      expected_sources = dsl.fetch('source_callsite_inventory')
      expected_execution = dsl.fetch('execution_callsite_inventory')
      actual = inventory['source_callsite_inventory']
      return false unless actual.is_a?(Array)
      source_rows = actual.select do |row|
        row.is_a?(Hash) && row['id'].is_a?(String) && row['actual_call_counts'].is_a?(Hash)
      end
      execution_rows = actual.select do |row|
        row.is_a?(Hash) && row['owner'].is_a?(String) && row['actual_call_count'].is_a?(Integer)
      end
      return false unless source_rows.length + execution_rows.length == actual.length
      return false unless source_rows.map { |row| row['id'] }.sort ==
        expected_sources.map { |row| row.fetch('id') }.sort
      return false unless execution_rows.map { |row| row['owner'] }.sort ==
        expected_execution.map { |row| row.fetch('owner') }.sort

      source_rows.all? do |actual_row|
        expected = expected_sources.find { |row| row['id'] == actual_row['id'] }
        targets = expected && (expected['targets'] || [expected['target']])
        expected && actual_row.slice(*expected.keys) == expected &&
          targets.is_a?(Array) && actual_row['actual_call_counts'].keys.sort == targets.sort &&
          actual_row['actual_call_counts'].values.all? { |count| count == expected['source_sites'] } &&
          actual_row['semantic_fragments_complete'] == true &&
          actual_row['missing_semantic_fragments'] == []
      end && execution_rows.all? do |actual_row|
        expected = expected_execution.find { |row| row['owner'] == actual_row['owner'] }
        expected && actual_row.slice(*expected.keys) == expected &&
          actual_row['actual_call_count'] == expected['count'] &&
          actual_row['semantic_fragments_complete'] == true &&
          actual_row['missing_semantic_fragments'] == []
      end
    rescue StandardError
      false
    end

    def native_hash_send_domain_join_valid?(inventory)
      domain = inventory['native_hash_send_selector_domain']
      obligations = inventory['native_hash_send_implicit_miss_obligations']
      return false unless domain.is_a?(Hash) && obligations.is_a?(Array) &&
        domain['id'] == 'native_hash_send_finite_selector_domain' &&
        domain['caller'] == '$vm_send' && domain['callee'] == '$vm_native_hash_send' &&
        domain['forwarded_name'] == 'same incoming $name' &&
        domain['joined_domain'].to_s.include?('vm_send finite-selector census')

      names = domain['selector_names']
      expected = %w[each each_pair each_key each_value keys values to_proc [] []=].to_set
      return false unless names.is_a?(Array) && names.all? { |name| selector_name?(name) } && names.to_set == expected
      obligations.map { |row| row.is_a?(Hash) && row['failed_selector'] }.to_set == expected &&
        obligations.all? do |row|
          row.is_a?(Hash) && row['producer'] == 'native_hash_send' &&
            row['method_missing_argv0_symbol_name'] == row['failed_selector']
        end
    rescue StandardError
      false
    end

    def native_method_missing_producer_inventory_join_valid?(inventory)
      rows = inventory['producer_inventory']
      expected = NativeMethodMissingContracts.dsl.fetch('producer_inventory')
      return false unless rows.is_a?(Array) && rows == expected

      family_by_id = {
        'native_send_api'=>'object_send_api_dispatch',
        'symbol_proc'=>'symbol_to_proc_callback',
        'enumerator_saved_name'=>'enumerator_method_dispatch',
        'super_and_alias'=>'active_method_super_dispatch',
        'saved_method_proxy'=>'method_descriptor_call_dispatch',
        'saved_method_or_unbound_method'=>'method_descriptor_call_dispatch',
        'reflection_and_respond_to_missing'=>'method_descriptor_call_dispatch',
        'visibility_and_public_send'=>'object_send_api_dispatch'
      }
      base_routes = %w[rite_direct_send rite_dynamic_send explicit_method_missing_call
        native_hash_send native_callback_selector raw_or_extension_dispatch]
      ids = rows.map { |row| row['id'] }
      return false unless ids.uniq.length == ids.length && ids.sort ==
        (family_by_id.keys + base_routes).sort
      return false unless family_by_id.all? do |id, family|
        row = rows.find { |candidate| candidate['id'] == id }
        row && row['closure_family'] == family &&
          row['closure_family_status'] == 'existing selector-producer family'
      end
      return false unless base_routes.all? do |id|
        row = rows.find { |candidate| candidate['id'] == id }
        row && row['closure_family'].nil?
      end

      # Static and dynamic RITE sends are walked directly. Every native
      # producer family above must be closed by the independent consumer
      # census, and the exact HostCodec/strict emitter proof excludes raw or
      # extension entry routes from this execution.
      inventory['native_method_missing_lookup_inventory_complete'] == true &&
        inventory['direct_missing_send_callsite_inventory_complete'] == true &&
        inventory['execution_callsite_inventory_complete'] == true &&
        inventory['failed_selector_prepend_contract_supported'] == true
    rescue StandardError
      false
    end

    def native_callback_selector_domain_join
      report = @runtime_edge_audit&.report
      finite = report&.dig('selector_supersets', 'finite_names')
      return {'complete'=>false, 'uncovered'=>nil,
        'reason'=>'the exact in-process audit has no finite native selector domain'} unless
        finite.is_a?(Array) && finite.all? { |name| selector_name?(name) }

      callbacks = GenericReachability::NATIVE_CALLBACKS.values
      return {'complete'=>false, 'uncovered'=>nil,
        'reason'=>'native callback selector catalog is malformed'} unless
        callbacks.all? { |names| names.is_a?(Array) && names.all? { |name| selector_name?(name) } }

      native_callback_selector_domain_join_valid?(finite,
        callbacks.flatten.uniq)
    rescue StandardError, SystemStackError
      {'complete'=>false, 'uncovered'=>nil,
        'reason'=>'native callback selector domain join failed closed'}
    end

    def native_callback_selector_domain_join_valid?(finite_names,
        callback_names = GenericReachability::NATIVE_CALLBACKS.values.flatten.uniq)
      return {'complete'=>false, 'uncovered'=>nil,
        'reason'=>'callback selector join input is malformed'} unless
        finite_names.is_a?(Array) && finite_names.all? { |name| selector_name?(name) } &&
        callback_names.is_a?(Array) && callback_names.all? { |name| selector_name?(name) }

      covered = (finite_names + NativeValues::ENUM_METHODS).to_set
      uncovered = callback_names.uniq.reject { |name| covered.include?(name) }.sort
      {'complete'=>uncovered.empty?, 'covered_native_selector_names'=>covered.to_a.sort,
        'callback_selector_names'=>callback_names.uniq.sort,
        'uncovered'=>uncovered,
        'reason'=>uncovered.empty? ?
          'every audited native callback selector is included in the current emitted finite selector or Enumerator domain' :
          'an unjoined callback selector requires TOP method_missing coverage'}
    rescue StandardError, SystemStackError
      {'complete'=>false, 'uncovered'=>nil,
        'reason'=>'callback selector join validation failed closed'}
    end

    def native_method_missing_root_skip_authorized?
      @native_method_missing_activation_gate.is_a?(Hash) &&
        @native_method_missing_activation_gate['complete'] == true
    end

    def native_method_missing_activation_summary
      inventory = @native_method_missing_inventory || {}
      gate = @native_method_missing_activation_gate || {'complete'=>false,
        'unresolved'=>['activation_gate_unavailable']}
      native_producers = native_producer_closure_summary
      unresolved_after_scan = native_producers['complete'] == true ? [] :
        native_producers.fetch('families', {}).filter_map do |family, row|
          family unless row['complete'] == true
        end
      narrow_complete = @native_method_missing_root_skipped &&
        !@catalog_mappings_retained && !@analysis_failed && unresolved_after_scan.empty?
      {
        'version'=>NativeMethodMissingContracts::VERSION,
        'status'=>inventory['status'] || 'UNKNOWN_METHOD_MISSING_LOOKUP_INVENTORY',
        'native_method_missing_lookup_inventory_complete'=>inventory['native_method_missing_lookup_inventory_complete'] == true,
        'direct_missing_send_callsite_inventory_complete'=>inventory['direct_missing_send_callsite_inventory_complete'] == true,
        'execution_callsite_inventory_complete'=>inventory['execution_callsite_inventory_complete'] == true,
        'failed_selector_prepend_contract_supported'=>inventory['failed_selector_prepend_contract_supported'] == true,
        'native_producer_candidate_coverage_complete'=>inventory['producer_coverage_complete'] == true,
        'native_argument_flow_candidate_coverage_complete'=>inventory['argument_flow_coverage_complete'] == true,
        'consumer_activation_gate'=>gate,
        'metadata_only_lookup_root_skipped'=>@native_method_missing_root_skipped,
        'method_missing_narrowing_complete_after_scan'=>narrow_complete,
        'fallback_required'=>!narrow_complete,
        'full_catalog_fallback_reinstated'=>@catalog_mappings_retained == true,
        'seed_events'=>@native_method_missing_seed_events.uniq.sort_by do |row|
          [row['status'].to_s, row['selector'].to_s, row.dig('site', 'irep').to_i,
            row.dig('site', 'pc').to_i]
        end,
        'post_scan_unresolved_native_producer_families'=>unresolved_after_scan,
        'selection_authorized'=>false,
        'retention_authorized'=>false
      }
    rescue StandardError, SystemStackError => error
      {'status'=>'UNKNOWN_METHOD_MISSING_ACTIVATION',
        'reason'=>"method_missing activation summary failed closed: #{error.class}",
        'fallback_required'=>true,'selection_authorized'=>false,'retention_authorized'=>false}
    end

    def record_method_missing_seed_event(selector, record, instruction, reason, status:)
      events = @native_method_missing_seed_events ||= []
      keys = @native_method_missing_seed_event_keys
      unless keys.is_a?(Set)
        keys = Set.new
        events.each do |existing|
          keys << method_missing_seed_event_key(existing) if existing.is_a?(Hash)
        end
        @native_method_missing_seed_event_keys = keys
      end

      site_row = record && instruction ? site(record, instruction) : nil
      if site_row
        site_row = site_row.transform_values { |value| method_missing_seed_event_value(value) }.freeze
      end
      row = {
        'selector'=>method_missing_seed_event_value(selector),
        'site'=>site_row,
        'reason'=>method_missing_seed_event_value(reason.to_s),
        'status'=>method_missing_seed_event_value(status)
      }.freeze
      events << row if keys.add?(method_missing_seed_event_key(row))
      row
    rescue StandardError
      nil
    end

    def method_missing_seed_event_key(row)
      site_row = row['site']
      site_key = if site_row.is_a?(Hash)
        [site_row['irep'], site_row['pc'], method_missing_seed_event_value(site_row['op'])].freeze
      else
        site_row
      end
      [method_missing_seed_event_value(row['selector']), site_key,
        method_missing_seed_event_value(row['reason']),
        method_missing_seed_event_value(row['status'])].freeze
    end

    def method_missing_seed_event_value(value)
      value.is_a?(String) ? value.dup.freeze : value
    end

    def add_native_failed_selector_root(selector, reason, receiver_context:nil, ordinary_lookup:false)
      name = selector.to_s
      return if name == 'method_missing'
      unless selector_name?(name)
        widen(nil, nil,
          "native failed selector #{name.inspect} cannot be represented as a valid selector Symbol; retain all mappings",
          category: 'native_runtime_selector')
        return
      end
      first_argument_context = failed_selector_argument_context(name)
      rows = @entries_by_selector['method_missing'] || []
      targets = []
      typed=receiver_context.is_a?(ReceiverDispatchContext::Bound) &&
        receiver_owner_refinement_enabled? && !@owner_refinement_disabled && !@world_facts_invalidated
      lookup_success_bound=native_method_missing_source_inventory_valid?(@native_method_missing_inventory || {}) &&
        receiver_owner_refinement_enabled? && !@owner_refinement_disabled &&
        !@world_facts_invalidated && !@constant_facts_invalidated && strict_host_owner_gate_current?
      lookup_success=(@native_ruby_lookup_success ||= NativeRubyLookupSuccess.new(@snapshot))
      rows.each do |row|
        next if typed && !@receiver_dispatch_context.mapping_owner_possible?(receiver_context,row['mapping'])
        if lookup_success.excludes_miss?(selector:name,hook_mapping:row['mapping'],source_bound:lookup_success_bound,ordinary_lookup:ordinary_lookup)
          (@native_failed_lookup_exclusions ||= []) << {'selector'=>name,'hook_mapping'=>row['mapping'],
            'reason'=>'own Ruby definition on every represented hook-owner ancestry; no saved undef/native alias for selector',
            'world_epoch'=>@world_epoch,'scope'=>'implicit native lookup failure only; successful Ruby dispatch retained'}
          next
        end
        id = valid_irep_id(row['target_irep'])
        next unless id
        targets << id
        @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], id],
          'selector'=>'method_missing', 'site'=>nil,
          'reason'=>"native selector #{name} may miss: #{reason}"}
        enqueue_method_entry(id, nil, "native selector #{name} may enter method_missing", root: true,
          name_context: method_mapping_name_context(row),
          self_context: typed ? receiver_context : @receiver_dispatch_context.for_mapping(row['mapping']),
          first_argument_context: first_argument_context)
      end
      record_method_missing_seed_event(name, nil, nil, reason,
        status:'finite_native_implicit_failed_selector')
      @dispatch_events << {'site'=>nil, 'selector'=>'method_missing',
        'reason'=>"native selector #{name} may miss: #{reason}",
        'targets'=>targets.uniq.sort,
        'method_missing_first_argument'=>first_argument_context_manifest(first_argument_context),
        'native_failed_receiver_context'=>typed ? self_context_manifest(receiver_context) : nil}
    end

    # These omitted native roots have no Ruby caller body to replay. Restore
    # their failed-selector arguments explicitly when lookup premises expire.
    def replay_native_failed_lookup_exclusions(reason)
      names=Array(@native_failed_lookup_exclusions).map { |r|r['selector'] }.uniq
      replayed=(@native_failed_lookup_exclusions_replayed ||= Set.new)
      names.each do |name|
        next unless replayed.add?(name)
        add_native_failed_selector_root(name,"native lookup success invalidation replay: #{reason}")
      end
    end

    def native_copy_activation_enabled?
      @native_copy_inventory&.dig('enabled') == true && native_lifecycle_activation_enabled?
    end

    def activate_native_copy_callbacks(selector,record,instruction,reason, receiver_bound: nil)
      callbacks=NativeCopyActivationContracts::PRODUCERS[selector]
      return unless callbacks && native_copy_activation_enabled?
      # Copy retains the ordinary receiver class. Decline singleton/object
      # domains (dup drops singleton methods), stale worlds and unknown routes.
      bound = if !@owner_refinement_disabled && !@world_facts_invalidated &&
          receiver_owner_refinement_enabled? &&
          @receiver_dispatch_context.nominal_receiver_classes(receiver_bound)
        # A copied receiver is a different value; dup may drop singleton
        # methods. Keep its class domain, never the entry lookup shape.
        receiver_bound.lookup_roots ? @receiver_dispatch_context.for_instance_type(receiver_bound.instance_type) : receiver_bound
      end
      @native_copy_activations << {'receiver_context'=>self_context_manifest(bound),
        'producer'=>selector,'site'=>record && instruction && site(record,instruction),
        'reason'=>reason,'callbacks'=>callbacks}
      callbacks.each do |callback|
        add_selector(callback,record,instruction,"source-bound copy callback for #{selector}",
          normal_receiver_bound: bound)
        add_failed_selector_hook(callback,record,instruction,"copy callback candidate #{callback}",
          normal_receiver_bound: bound)
      end
    end

    def initialize_native_lifecycle_activation
      @native_lifecycle_inventory = NativeLifecycleActivationContracts.project(
        audit_result: @runtime_edge_audit, generator: @compiler_context,
        snapshot: @snapshot, emitted_wat: @runtime_edge_audit&.emitted_wat)
      @native_lifecycle_activation_gate = {
        'compiler_context_validated'=>@runtime_edge_audit_validation['validated_for_compiler_context'] == true,
        'host_call_json_env'=>@runtime_edge_audit&.entry_contract == 'host_call_json_env',
        'semantic_source_pins_complete'=>@callable_semantic_source_pins['supported'] == true,
        'callable_instruction_scope_enabled'=>@callable_instruction_scope_enabled == true,
        'complete_class_lookup_graph'=>@receiver_dispatch_context.metadata_complete? == true,
        'native_producer_contracts_bound'=>native_producer_contracts_bound? == true,
        'native_producer_closure_complete'=>native_producer_closure_summary['complete'] == true,
        'native_root_obligations_complete'=>native_root_obligation_status({})['complete'] == true,
        'fresh_strict_emitter_profile'=>source_loader_boundary_certified?,
        'emitter_profile_reason'=>source_loader_boundary_certified? ?
          'fresh RuntimeSourceLoaderBoundary certificate verifies the current 27 semantic sources, exact WAT tree, loaded generator/runtime template/builtins, and handler chain' :
          'fresh strict emitter/source-loader profile certificate is required for lifecycle producer absence proof'
      }
      @native_lifecycle_activation_enabled = native_lifecycle_inventory_valid? &&
        @runtime_edge_audit_validation['validated_for_compiler_context'] == true &&
        @runtime_edge_audit&.entry_contract == 'host_call_json_env' &&
        @callable_semantic_source_pins['supported'] == true &&
        @callable_instruction_scope_enabled == true &&
        @receiver_dispatch_context.metadata_complete? &&
        native_producer_contracts_bound? &&
        native_producer_closure_summary['complete'] == true &&
        native_root_obligation_status({})['complete'] == true &&
        source_loader_boundary_certified?

    rescue StandardError, SystemStackError => error
      @native_lifecycle_inventory = {'status'=>'UNKNOWN_LIFECYCLE_ACTIVATION_INVENTORY',
        'reason'=>"lifecycle activation initialization failed closed: #{error.class}",
        'compiler_context_validated'=>false, 'source_pins_complete'=>false,
        'native_edge_inventory_complete'=>false, 'activation_coverage_complete'=>false,
        'fallback_required'=>true, 'selection_authorized'=>false, 'retention_authorized'=>false}
      @native_lifecycle_activation_enabled = false
      @native_lifecycle_activation_gate = {'fresh_strict_emitter_profile'=>false,
        'emitter_profile_reason'=>"strict emitter/source-loader profile check failed closed: #{error.class}"}
    end

    def native_lifecycle_inventory_valid?
      report = @native_lifecycle_inventory
      return false unless report.is_a?(Hash) &&
        report['status'] == 'SOURCE_BOUND_LIFECYCLE_INVENTORY_CANDIDATE' &&
        report['compiler_context_validated'] == true && report['source_pins_complete'] == true &&
        report['native_edge_inventory_complete'] == true
      edges = report['native_lifecycle_edges']
      producers = report['producer_inventory']
      return false unless edges.is_a?(Array) && !edges.empty? &&
        edges.all? do |row|
          row.is_a?(Hash) && %w[initialize inherited].include?(row['selector']) &&
            row['selector'] == row['family'] && row['site_id'].is_a?(String) &&
            row['site_id'].match?(/\A[0-9a-f]{64}\z/) &&
            row['owner'].is_a?(String) && !row['owner'].empty? &&
            row['callee'].is_a?(String) && !row['callee'].empty? &&
            row['selector_expression'].is_a?(String) &&
            row['owner_function_sha256'].is_a?(String) &&
            row['owner_function_sha256'].match?(/\A[0-9a-f]{64}\z/)
        end && edges.map { |row| row['site_id'] }.uniq.length == edges.length &&
        %w[initialize inherited].all? { |selector| edges.any? { |row| row['selector'] == selector } } &&
        producers.is_a?(Array) && !producers.empty? &&
        producers.all? do |row|
          row.is_a?(Hash) && row['id'].is_a?(String) && row['kind'].is_a?(String) &&
            row['path'].is_a?(String)
        end
      true
    rescue StandardError
      false
    end

    def native_lifecycle_activation_enabled?
      @native_lifecycle_activation_enabled == true
    end

    def constructor_receiver_flow_for(record, name_context, self_context, world_epoch: @world_epoch,
        constants_stable: nil, first_argument_context: nil)
      return unless @constructor_receiver_flow
      # The pinned setter can also name an anonymous copied class, whose
      # lexical-owner slot overlaps its native allocation-base metadata.
      # Keep only mapped-self lookup ancestry after a constant write; do not
      # infer constructor receiver/result kinds from the saved class image.
      return if @constant_facts_invalidated
      return unless native_lifecycle_activation_enabled? && !@world_facts_invalidated &&
        world_epoch == @world_epoch
      mapping = if self_context.is_a?(ReceiverDispatchContext::Bound)
        @entries.find do |row|
          row['target_irep'] == record['id'] && row['mapping'].split('#', 2).first == self_context.anchor
        end&.fetch('mapping')
      end
      self_fact = @constructor_receiver_flow.self_fact_for_context(self_context)
      self_fact = self_fact.with_instance_type(self_context.instance_type) if self_context.is_a?(ReceiverDispatchContext::Bound) && self_context.instance_type
      self_classref_names(self_context) # refresh the independent runtime/type declaration gate
      classrefs = NativeSelfClassResult.self_classrefs(context: self_context,
        receiver_dispatch: @receiver_dispatch_context,
        runtime_bound: @self_class_result_gate['enabled'] == true && !@self_class_result_disabled &&
          !@world_facts_invalidated && !@owner_refinement_disabled)
      self_fact = ConstructorReceiverFlow::Fact.exact_classrefs(classrefs) if classrefs
      stable_constants = constants_stable.nil? ?
        native_lifecycle_activation_enabled? && !@world_facts_invalidated &&
          !@constant_facts_invalidated && world_epoch == @world_epoch :
        constants_stable == true && native_lifecycle_activation_enabled? &&
          !@world_facts_invalidated && !@constant_facts_invalidated && world_epoch == @world_epoch
      result = @constructor_receiver_flow.analyze_irep(record['id'], mapping: mapping,
        self_fact: self_fact, constants_stable: stable_constants,
        self_classref_names: self_classref_names(self_context),
        preserve_classref_locals: @self_class_result_gate['enabled'] == true && !@self_class_result_disabled,
        first_argument_context: first_argument_context,
        instance_new_result: ->(receiver, actuals, instruction) {
          instance_new_type_result(receiver, actuals, instruction, record: record, world_epoch: world_epoch)
        },
        ordinary_method_entry: @active_work_context&.dig('ordinary_method_entry') == true &&
          @active_work_context['id'] == record['id'])
      @constructor_receiver_flow_results[[record['id'], name_context_signature(name_context),
        self_context_signature(self_context), world_epoch]] = result
      result
    rescue StandardError, SystemStackError
      nil
    end

    def instance_new_type_result(receiver, actuals, instruction, record:, world_epoch:)
      return unless @rbs_type_contracts && strict_host_owner_gate_current? &&
        native_lifecycle_activation_enabled? && receiver_owner_refinement_enabled? &&
        !@world_facts_invalidated && !@constant_facts_invalidated &&
        !@owner_refinement_disabled && world_epoch == @world_epoch
      @native_instance_type_result ||= NativeInstanceTypeResult.new(@snapshot,
        flow: @constructor_receiver_flow, types: @rbs_type_contracts)
      block_bound = %w[SENDB SSENDB].include?(instruction['op']) && fixed_type_call_shape?(record,instruction)
      @native_instance_type_result.result(receiver, actuals, instruction, runtime_bound: true, block_bound: block_bound)
    end

    def activate_native_lifecycle_for_new(record, instruction, reason, receiver_fact: nil,
        first_argument_fact: nil, argument_count: nil, producer_kind: 'unknown_route', first_argument_context: nil)
      site_row = record && instruction ? site(record, instruction) : nil
      event = {'site'=>site_row, 'producer_kind'=>producer_kind, 'selector'=>'new',
        'argument_count'=>argument_count,
        'reason'=>reason.to_s, 'receiver_fact'=>lifecycle_fact_manifest(receiver_fact),
        'first_argument_fact'=>lifecycle_fact_manifest(first_argument_fact),
        'activated_selectors'=>{}, 'activation_reasons'=>[]}
      unless native_lifecycle_activation_enabled?
        event['status'] = 'legacy_superset_retained'
        event['activation_reasons'] << 'source-bound lifecycle inventory or producer closure is unavailable; audited initialize/inherited roots remain seeded'
        @native_lifecycle_events << event
        return event
      end

      if receiver_fact.is_a?(ConstructorReceiverFlow::Fact) && receiver_fact.exact_classrefs?
        event['rbs_nominal_hierarchy'] = receiver_fact.classrefs.filter_map do |name|
          @rbs_type_contracts.hierarchy_receipt(@snapshot, name)
        end
      end
      initialize_owners = initialize_candidate_owners_for_new(receiver_fact)
      initialize_rows = lifecycle_rows('initialize', initialize_owners)
      record_typed_constructor_inputs(record, instruction, initialize_rows,
        first_argument_fact: first_argument_fact, producer_kind: producer_kind)
      event['activated_selectors']['initialize'] = activate_lifecycle_rows('initialize',
        initialize_rows, record: record, instruction: instruction, producer_kind: producer_kind,
        first_argument_context: first_argument_context,
        reason: 'native .new may allocate an initialized instance')
      event['activation_reasons'] << if initialize_owners
        if initialize_owners.empty?
          'exact built-in Class/Module receiver uses the distinct class-construction route and does not dispatch instance initialize'
        else
          'receiver ClassRefs select every mapped owner in validated superclass/include/prepend ancestry; no lookup winner is chosen'
        end
      else
        'receiver or allocator route is unresolved; every initialize candidate remains active'
      end

      inherited_owners = inherited_candidate_owners(receiver_fact, first_argument_fact,
        argument_count)
      unless inherited_owners == :not_applicable
        # New anonymous classes are absent from the frozen nominal-class
        # inventory. Revoke/replay facts that depended on that closed set.
        @self_class_result_disabled = true
        if @self_class_result_gate && @self_class_result_gate['enabled'] == true
          disable_owner_refinement!(irep_id: record && record['id'], instruction: instruction,
            reason: 'possible Class.new invalidates the finite receiver-class inventory',
            lifecycle_context: event.slice('producer_kind', 'selector', 'argument_count',
              'receiver_fact', 'first_argument_fact', 'reason'))
        end
      end
      if inherited_owners == :not_applicable
        event['activated_selectors']['inherited'] = []
        event['activation_reasons'] << 'exact receiver is not the built-in Class constructor; Class.new inherited route is distinct'
      else
        inherited_rows = lifecycle_rows('inherited', inherited_owners)
        event['activated_selectors']['inherited'] = activate_lifecycle_rows('inherited',
          inherited_rows, record: record, instruction: instruction, producer_kind: producer_kind,
          reason: 'Class.new may invoke the newly-created class superclass inherited hook')
        event['activation_reasons'] << if inherited_owners
          'exact Class.new superclass selects all mapped owners in validated singleton lookup ancestry'
        else
          'Class.new superclass or receiver is unresolved; every inherited candidate remains active'
        end
      end
      event['status'] = 'producer_triggered_candidate_activation'
      @native_lifecycle_events << event
      event
    rescue StandardError, SystemStackError => error
      event ||= {'site'=>site_row, 'producer_kind'=>producer_kind, 'selector'=>'new',
        'activated_selectors'=>{}, 'activation_reasons'=>[]}
      event['status'] = 'activation_failed_closed'
      event['activation_reasons'] << "activation projection failed: #{error.class}; retain the complete lifecycle candidate set"
      @native_lifecycle_events << event
      # Any unexpected implementation error is converted into the conservative
      # lifecycle supersets, even when an exact receiver fact was present.
      if native_lifecycle_activation_enabled?
        %w[initialize inherited].each do |selector|
          activate_lifecycle_rows(selector, lifecycle_rows(selector, nil),
            record: record, instruction: instruction, producer_kind: producer_kind,
            reason: 'lifecycle activation failed closed')
        end
      end
      event
    end

    # Exception#exception is an independent native allocator path that sends
    # initialize. It has no receiver/argument binding in this closure, so its
    # only safe lifecycle obligation is the complete initialize candidate
    # set. It must never stand in for ordinary Class#new or Class#inherited.
    def activate_native_exception_lifecycle(record, instruction, reason,
        producer_kind: 'unknown_route')
      site_row = record && instruction ? site(record, instruction) : nil
      event = {'site'=>site_row, 'producer_kind'=>producer_kind, 'selector'=>'exception',
        'reason'=>reason.to_s,
        'receiver_fact'=>lifecycle_fact_manifest(nil),
        'first_argument_fact'=>lifecycle_fact_manifest(nil),
        'activated_selectors'=>{}, 'activation_reasons'=>[]}
      unless native_lifecycle_activation_enabled?
        event['status'] = 'legacy_superset_retained'
        event['activation_reasons'] << 'source-bound lifecycle inventory or producer closure is unavailable; audited initialize roots remain seeded'
        @native_lifecycle_events << event
        return event
      end

      rows = lifecycle_rows('initialize', nil)
      event['activated_selectors']['initialize'] = activate_lifecycle_rows('initialize',
        rows, record: record, instruction: instruction, producer_kind: producer_kind,
        reason: 'native Exception#exception may allocate an exception and dispatch initialize')
      event['activation_reasons'] << 'exception is an independent native allocator selector; receiver identity is unresolved, so every initialize candidate remains active'
      event['status'] = 'producer_triggered_candidate_activation'
      @native_lifecycle_events << event
      event
    rescue StandardError, SystemStackError => error
      event ||= {'site'=>site_row, 'producer_kind'=>producer_kind, 'selector'=>'exception',
        'activated_selectors'=>{}, 'activation_reasons'=>[]}
      event['status'] = 'activation_failed_closed'
      event['activation_reasons'] << "exception lifecycle activation failed: #{error.class}; retain the complete initialize candidate set"
      @native_lifecycle_events << event
      if native_lifecycle_activation_enabled?
        activate_lifecycle_rows('initialize', lifecycle_rows('initialize', nil),
          record: record, instruction: instruction, producer_kind: producer_kind,
          reason: 'exception lifecycle activation failed closed')
      end
      event
    end

    def activate_lifecycle_for_class_opcode(record, instruction, _constructor_flow)
      site_row = site(record, instruction)
      unless native_lifecycle_activation_enabled?
        @native_lifecycle_events << {'site'=>site_row, 'producer_kind'=>'class_instruction',
          'selector'=>'CLASS', 'status'=>'legacy_superset_retained',
          'activation_reasons'=>['source-bound lifecycle inventory is unavailable; CLASS world mutation keeps complete mapping candidates']}
        return
      end
      rows = lifecycle_rows('inherited', nil)
      activated = activate_lifecycle_rows('inherited', rows, record: record,
        instruction: instruction, producer_kind: 'class_instruction',
        reason: 'reachable CLASS may invoke the superclass inherited hook')
      @native_lifecycle_events << {'site'=>site_row, 'producer_kind'=>'class_instruction',
        'selector'=>'CLASS', 'status'=>'producer_triggered_candidate_activation',
        'activated_selectors'=>{'inherited'=>activated},
        'activation_reasons'=>['CLASS parent fact is unresolved; every inherited candidate remains active']}
    end

    def inherited_candidate_owners(receiver_fact, first_argument_fact, argument_count)
      return :not_applicable if receiver_fact.is_a?(ConstructorReceiverFlow::Fact) &&
        (receiver_fact.definitely_not_classref? || receiver_fact.excludes_class_constructor?)
      return nil unless receiver_fact.is_a?(ConstructorReceiverFlow::Fact) && receiver_fact.exact_classrefs?
      return :not_applicable unless receiver_fact.classrefs.include?('Class')
      parents = if argument_count == 0
        ['Object']
      elsif first_argument_fact.is_a?(ConstructorReceiverFlow::Fact) && first_argument_fact.exact_classrefs?
        class_parent_refs = first_argument_fact.classrefs.filter_map do |name|
          row = @snapshot.fetch('classes', {})[name]
          return nil unless row.is_a?(Hash)
          name unless row['module'] == true
        end
        return :not_applicable if class_parent_refs.empty?
        class_parent_refs
      elsif first_argument_fact.is_a?(ConstructorReceiverFlow::Fact) &&
          first_argument_fact.definitely_not_classref?
        return :not_applicable
      else
        return nil
      end
      owner_sets = parents.map { |name| @constructor_receiver_flow.singleton_lookup_owners(name) }
      return nil if owner_sets.any?(&:nil?)
      owner_sets.reduce(Set.new) { |all, owners| all | owners }.freeze
    rescue StandardError
      nil
    end

    def initialize_candidate_owners_for_new(receiver_fact)
      return nil unless receiver_fact.is_a?(ConstructorReceiverFlow::Fact) && receiver_fact.exact_classrefs?
      classrefs = receiver_fact.classrefs.filter_map do |name|
        row = @snapshot.fetch('classes', {})[name]
        return nil unless row.is_a?(Hash)
        name unless %w[Class Module].include?(name)
      end
      return Set.new.freeze if classrefs.empty?
      @constructor_receiver_flow.initialize_candidate_owners(
        ConstructorReceiverFlow::Fact.exact_classrefs(classrefs))
    rescue StandardError
      nil
    end

    def lifecycle_rows(selector, owners)
      rows = @entries_by_selector[selector] || []
      return rows unless owners.is_a?(Set)
      # A malformed/unknown mapping owner remains a candidate. Exact graph
      # owners outside the lookup ancestry can be excluded from this producer.
      rows.select do |row|
        owner = row['mapping'].split('#', 2).first
        !@snapshot.fetch('classes', {}).key?(owner) || owners.include?(owner)
      end
    end

    def activate_lifecycle_rows(selector, rows, record:, instruction:, producer_kind:, reason:, first_argument_context: nil)
      parent_id = record && record['id']
      site_row = record && instruction ? site(record, instruction) : nil
      activated = []
      add_native_failed_selector_root(selector,
        "native lifecycle #{producer_kind}: #{reason}")
      rows.each do |row|
        id = valid_irep_id(row['target_irep'])
        next unless id
        mapping_entry = [row['source'], row['mapping'], id]
        activated << mapping_entry
        @mapping_events << {'mapping_entry'=>mapping_entry, 'selector'=>selector,
          'site'=>site_row, 'reason'=>"native lifecycle #{producer_kind}: #{reason}"}
        enqueue_method_entry(id, parent_id, "native lifecycle #{selector}: #{reason}", site: site_row,
          name_context: method_mapping_name_context(row),
          first_argument_context: selector == 'initialize' ? first_argument_context : nil,
          self_context: @owner_refinement_disabled ? nil : @receiver_dispatch_context.for_mapping(row['mapping']))
      end
      activated.uniq.sort
    end

    def typed_call_relations_for_analysis
      @typed_call_relations_for_analysis ||= TypedCallRelations.new(@snapshot,
        type_contracts: @rbs_type_contracts || RbsTypeContracts.builtin)
    end

    # Feed actual native .new producer inputs into the shared relation ledger.
    # This does not discharge other allocator, root, alias or writer obligations.
    def record_typed_constructor_inputs(record, instruction, initialize_rows,
                                      first_argument_fact:, producer_kind:)
      engine = typed_call_relations_for_analysis
      first = if first_argument_fact.is_a?(ConstructorReceiverFlow::Fact)
        if first_argument_fact.exact_classrefs?
          AnalysisFact.known(first_argument_fact.classrefs.map { |name| {'kind'=>'class', 'class'=>name} })
        elsif first_argument_fact.instance_type
          AnalysisFact.known([{'kind'=>'instance_type','type'=>first_argument_fact.instance_type.to_h}])
        elsif first_argument_fact.excludes_class_constructor?
          AnalysisFact.known([{'excludes_class_constructor'=>true,
            'constraint'=>'input excludes the exact built-in Class constructor receiver'}])
        else
          AnalysisFact.unknown('constructor-first-argument-type-unavailable')
        end
      else
        AnalysisFact.unknown('constructor-first-argument-type-unavailable')
      end
      origin = {'site'=>record && instruction ? site(record, instruction) : nil,
        'producer_kind'=>producer_kind,
        'incoming_edge'=>@active_work_context && @active_work_context['incoming_edge'],
        'first_argument_context'=>first_argument_context_manifest(@active_work_context && @active_work_context['first_argument_context']),
        'world_epoch'=>@world_epoch}
      token = Digest::SHA256.hexdigest(JSON.generate(origin))
      engine.bindings.each do |owner, binding|
        next unless binding.dig('constructor', 'bound')
        id = binding.dig('constructor', 'irep')
        next unless initialize_rows.any? { |row| row['target_irep'] == id }
        engine.initialize_fields(owner:owner, allocation:token, arguments:[first], origin:origin)
      end
    end

    def record_typed_forwarding_candidate(record, instruction, state)
      return unless @snapshot.is_a?(Hash)
      engine = typed_call_relations_for_analysis
      actual_site = site(record, instruction)
      return unless engine.bindings.values.any? { |binding| binding['forwards'].any? { |row| row['bound'] && row['site'] == actual_site } }
      origin = {'site'=>actual_site,
        'first_argument_context'=>first_argument_context_manifest(@active_work_context && @active_work_context['first_argument_context']),
        'incoming_edge'=>@active_work_context && @active_work_context['incoming_edge'],
        'world_epoch'=>@world_epoch}
      key = Digest::SHA256.hexdigest(JSON.generate(origin))
      @typed_call_relation_forward_keys ||= Set.new
      if (@typed_call_relation_forward_events || []).length >= TypedCallRelations::MAX_ALLOCATION_GROUPS
        @typed_call_relation_forward_event_overflow_count = (@typed_call_relation_forward_event_overflow_count || 0) + 1
        return
      end
      return if @typed_call_relation_forward_keys.include?(key)
      names = first_name_set(state && state[instruction.fetch('args')[0] + 1])
      selector = names.is_a?(Set) && !names.empty? ?
        AnalysisFact.known(names.to_a.sort.map { |name| {'selector'=>name} }) :
        AnalysisFact.unknown('forwarded-selector-unavailable')
      engine.bindings.each do |owner, binding|
        next unless binding['forwards'].any? { |row| row['bound'] && row['site'] == actual_site }
        # Current selector work contexts have no instance allocation identity.
        # Do not pick one of the constructor seeds or combine unrelated types.
        relation = engine.forward(owner:owner, allocation:"unresolved-receiver:#{key}",
          site:actual_site, selector:selector,
          arguments:AnalysisFact.unknown('forwarded-argument-type-input-unavailable'),
          block:AnalysisFact.unknown('forwarded-block-type-input-unavailable'))
        @typed_call_relation_forward_events ||= []
        @typed_call_relation_forward_events << relation.transform_values do |value|
          value.is_a?(AnalysisFact) ? value.manifest : value
        end.merge('origin'=>origin, 'allocation_identity_resolved'=>false)
      end
      @typed_call_relation_forward_keys << key
    end

    def lifecycle_fact_manifest(fact)
      if fact.is_a?(ConstructorReceiverFlow::Fact) && fact.classrefs_or_scalars?
        # The pinned lifecycle inventory consumes the older three-state
        # schema. Project conservatively without changing that contract;
        # finite candidates remain diagnostic metadata, not new authority.
        return ConstructorReceiverFlow::Fact.top(
          excludes_class_constructor: fact.excludes_class_constructor?,
          reason: 'finite ClassRef/scalar union projected to legacy lifecycle inventory').to_h.merge(
            'finite_lookup_values'=>fact.to_h)
      end
      fact.is_a?(ConstructorReceiverFlow::Fact) ? fact.to_h :
        {'state'=>'top', 'classrefs'=>nil, 'excludes_class_constructor'=>false,
          'reason'=>'receiver flow unavailable or this producer route is not a direct static send'}
    end

    def native_lifecycle_activation_summary
      inventory = @native_lifecycle_inventory || {}
      event_projection = NativeLifecycleActivationContracts.project_activation_events(
        inventory: inventory, events: @native_lifecycle_events)
      {'version'=>inventory['version'] || NativeLifecycleActivationContracts::VERSION,
        'status'=>@native_lifecycle_activation_enabled ? 'SOURCE_BOUND_PRODUCER_TRIGGERED_CANDIDATE' :
          (inventory['status'] || 'UNKNOWN_LIFECYCLE_ACTIVATION_INVENTORY'),
        'source_bound_inventory'=>inventory['status'] == 'SOURCE_BOUND_LIFECYCLE_INVENTORY_CANDIDATE',
        'source_pins_complete'=>inventory['source_pins_complete'] == true,
        'native_edge_inventory_complete'=>inventory['native_edge_inventory_complete'] == true,
        'producer_triggered_activation_enabled'=>native_lifecycle_activation_enabled?,
        'activation_gate'=>@native_lifecycle_activation_gate,
        'fallback_required'=>true,
        'event_projection'=>event_projection,
        'deferred'=>@native_lifecycle_deferred,
        'activated'=>@native_lifecycle_events,
        'producers'=>@native_lifecycle_events.map do |row|
          {'site'=>row['site'], 'producer_kind'=>row['producer_kind'],
            'selector'=>row['selector'], 'status'=>row['status'],
            'argument_count'=>row['argument_count'],
            'receiver_fact'=>row['receiver_fact'],
            'first_argument_fact'=>row['first_argument_fact']}
        end,
        'activation_coverage_complete'=>false,
        'selection_authorized'=>false, 'retention_authorized'=>false,
        'vm_bodies_removed'=>false,
        'proof_scope'=>'producer-triggered lifecycle candidate roots only; not full selector closure, VM reachability, or body-removal evidence'}
    end

    # ALIAS installs the body found through `old_selector` under
    # `new_selector` on the current target class. The target class is a
    # runtime value, so retain the source/new selector bodies across every
    # owner, plus both possible definition hooks. This is a may-call ledger,
    # not permission to change method metadata or omit other world effects.
    # Unknown operands still widen the full catalog.
    def record_alias_execution_dependencies(record, instruction)
      args = instruction.fetch('args', [])
      symbols = record.fetch('symbols', [])
      new_selector = args[0].is_a?(Integer) ? symbols[args[0]] : nil
      old_selector = args[1].is_a?(Integer) ? symbols[args[1]] : nil
      unless selector_name?(new_selector) && selector_name?(old_selector)
        widen(record['id'], instruction,
          'ALIAS source or destination selector is unknown; retain all mappings',
          category: 'world_mutation')
        @world_mutation_events << {'site'=>site(record, instruction), 'opcode'=>'ALIAS',
          'status'=>'widened_unknown_selector', 'selection_authorized'=>false,
          'retention_authorized'=>false}
        return
      end

      dependencies = []
      [
        [old_selector, 'ALIAS source body and original selector'],
        [new_selector, 'ALIAS destination may later dispatch to aliased body'],
        ['method_added', 'class/module method-definition hook'],
        ['singleton_method_added', 'singleton-class method-definition hook']
      ].uniq { |selector, _reason| selector }.each do |selector, reason|
        add_selector(selector, record, instruction, "ALIAS dependency: #{reason}")
        entries = (@entries_by_selector[selector] || []).filter_map do |row|
          id = valid_irep_id(row['target_irep'])
          {'source'=>row['source'], 'mapping'=>row['mapping'], 'target_irep'=>id} if id
        end
        dependencies << {'selector'=>selector, 'reason'=>reason, 'mapping_entries'=>entries}
      end
      @world_mutation_events << {
        'site'=>site(record, instruction), 'opcode'=>'ALIAS', 'status'=>'finite_selector_dependencies',
        'new_selector'=>new_selector, 'old_selector'=>old_selector,
        'target_owner'=>'runtime current target class; all app/core owners retained as a superset',
        'root_dependencies'=>dependencies,
        'selection_authorized'=>false, 'retention_authorized'=>false
      }
    end

    # UNDEF installs an undefined-method tombstone on the current target
    # class. In the runtime source this path does not invoke method_undefined
    # or any other Ruby hook. Later sends may continue lookup at another owner
    # or fall through to method_missing, so retain both finite selector
    # supersets. Unknown operands conservatively widen the catalog.
    def record_undef_execution_dependencies(record, instruction)
      args = instruction.fetch('args', [])
      symbols = record.fetch('symbols', [])
      selector = args[0].is_a?(Integer) ? symbols[args[0]] : nil
      unless selector_name?(selector)
        widen(record['id'], instruction,
          'UNDEF selector is unknown; retain all mappings', category: 'world_mutation')
        @world_mutation_events << {'site'=>site(record, instruction), 'opcode'=>'UNDEF',
          'status'=>'widened_unknown_selector', 'selection_authorized'=>false,
          'retention_authorized'=>false}
        return
      end

      dependencies = []
      [
        [selector, 'undefined selector may resolve at another owner'],
        ['method_missing', 'future sends may fall through to method_missing']
      ].uniq { |name, _reason| name }.each do |name, reason|
        first_argument_context = if name == 'method_missing' && selector != 'method_missing'
          failed_selector_argument_context(selector)
        end
        add_selector(name, record, instruction, "UNDEF dependency: #{reason}",
          first_argument_context: first_argument_context)
        entries = (@entries_by_selector[name] || []).filter_map do |row|
          id = valid_irep_id(row['target_irep'])
          {'source'=>row['source'], 'mapping'=>row['mapping'], 'target_irep'=>id} if id
        end
        dependencies << {'selector'=>name, 'reason'=>reason, 'mapping_entries'=>entries}
      end
      @world_mutation_events << {
        'site'=>site(record, instruction), 'opcode'=>'UNDEF', 'status'=>'finite_selector_dependencies',
        'undefined_selector'=>selector,
        'target_owner'=>'runtime current target class; all app/core owners retained as a superset',
        'root_dependencies'=>dependencies,
        'selection_authorized'=>false, 'retention_authorized'=>false
      }
    end

    def selector_name?(name)
      name.is_a?(String) && !name.empty? && name.valid_encoding?
    rescue StandardError
      false
    end

    def dispatch_event(record, instruction, selector, reason, targets)
      {'site'=>site(record, instruction),'selector'=>selector.to_s,'reason'=>reason,'targets'=>targets,
        'entry_block_presence_context'=>@active_work_context&.fetch('block_presence_context', nil) || 'TOP',
        'world_epoch'=>@active_work_context&.fetch('world_epoch', @world_epoch)}
    end

    def expand_dynamic_send(record, instruction, selector, state)
      if empty_native_dynamic_invocation?(record,instruction,state)
        record_empty_native_send(record,instruction,selector)
        return
      end
      args = instruction.fetch('args', [])
      argc = SENDS.include?(instruction['op']) ? dynamic_send_arity(instruction) : 0
      name_reg = args[0].to_i + 1
      names = state && first_name_set(state[name_reg])
      unless names.is_a?(Set) && !names.empty?
        widen(record['id'], instruction, "#{selector} has an unknown selector operand", category: 'dynamic_selector')
        return
      end
      names.each do |name|
        native_origin_producer(name) unless DYNAMIC_SENDS.include?(name) &&
          dynamic_target_first_argument_context(instruction,state)&.fetch('present',nil)==false && native_empty_send_gate['enabled']==true
        contribute_dynamic_target(name, record, instruction, state,
          reason: "finite selector operand of #{selector}",
          missing_reason: "finite dynamic selector #{name} may miss")
      end
      @dispatch_events << {'site'=>site(record, instruction),'selector'=>selector,'reason'=>'finite selector operand',
        'dynamic_names'=>names.to_a.sort,'argument_count'=>argc}
    end

    # Both the bytecode route and the native API inventory describe the same
    # invocation: remove the selector once, then retain its success and miss
    # obligations together. Descriptor acquisition is a different invocation.
    def contribute_dynamic_target(name, record, instruction, state, reason:, missing_reason:)
      receiver = dynamic_target_self_context(record, instruction)
      class_chain=@receiver_dispatch_context.send(:owner_closure,'Class') if receiver
      module_chain=@receiver_dispatch_context.send(:owner_closure,'Module') if receiver
      lifecycle_fact = if receiver &&
          class_chain && module_chain && !@receiver_dispatch_context.anchors(receiver).empty? &&
          @receiver_dispatch_context.anchors(receiver).all? { |owner|
            !class_chain.include?(owner) && !module_chain.include?(owner) && !owner.start_with?('SingletonClass:') }
        ConstructorReceiverFlow::Fact.definitely_not_classref(reason:'trusted ordinary instance receiver of native send')
      end
      add_selector(name, record, instruction, reason,
        receiver_context:receiver, implicit_self:!receiver.nil?,
        lifecycle_receiver_fact:lifecycle_fact,
        lifecycle_producer_kind:receiver ? 'native_send_receiver_projection' : nil,
        first_argument_context: dynamic_target_first_argument_context(instruction, state),
        block_presence_context: forwarded_native_block_presence(record,instruction,state))
      add_failed_selector_hook(name, record, instruction, missing_reason,
        receiver_context:receiver, implicit_self:!receiver.nil?,
        original_arguments:dynamic_target_first_argument_context(instruction,state))
    end

    # The invocation DSL binds native send's target receiver to the API
    # receiver. Only plain implicit-self calls consume the current self fact;
    # block conversion, arbitrary receiver registers and native roots stay TOP.
    def dynamic_target_self_context(record, instruction)
      return unless record.is_a?(Hash) && instruction.is_a?(Hash)
      return unless @active_work_context.is_a?(Hash) && @active_work_context['id'] == record['id']
      return unless DYNAMIC_SENDS.include?(selector_for(record,instruction))
      binding=NativeSendReceiverProjection.binding(instruction:instruction)
      return unless binding && native_producer_contracts_bound? && receiver_owner_refinement_enabled? &&
        @active_work_context['world_epoch'] == @world_epoch &&
        !@world_facts_invalidated && !@owner_refinement_disabled
      context=if %w[SSEND SSENDB].include?(instruction['op'])
        @active_work_context['self_context']
      else
        flow=rbs_field_receiver_flow_for(record,@active_work_context['self_context'],world_epoch:@world_epoch)
        candidate=flow && flow.complete? && flow.world_epoch==@world_epoch && flow.send_sites.find { |r|r.dig('site','pc')==instruction['pc'] && r.dig('site','op')==instruction['op'] }
        fact=candidate && candidate['receiver_fact']
        fact.bound if fact.respond_to?(:owner?) && fact.owner?
      end
      return unless context.is_a?(ReceiverDispatchContext::Bound) && @receiver_dispatch_context&.metadata_complete?
      @native_producer_receiver_events ||= []
      @native_producer_receiver_events << {
        'site'=>site(record,instruction),'api_selector'=>selector_for(record,instruction),
        'world_epoch'=>@world_epoch,'contract'=>binding,
        'status'=>'producer_self_candidate_projection','reason'=>nil,
        'receiver_context'=>self_context_manifest(context),
        'consumer_receiver_fact'=>'same immediate native API receiver',
        'selection_authorized'=>false,'retention_authorized'=>false}
      context
    rescue StandardError
      nil
    end

    def native_empty_send_gate
      @native_empty_send_gate ||= NativeEmptySendTarget.assess(
        source_profile:@fact_effect_source_profile,
        compiler_bound:strict_host_owner_gate_current?,
        emission_chain_bound:fresh_array_hashcat_name_flow_profile['supported']==true,
        producer_bound:native_producer_contracts_bound?)
    end

    def empty_native_dynamic_invocation?(record,instruction,state)
      context=call_argument_prefix(record,instruction,state)
      context.is_a?(Hash) && context['present']==false && native_empty_send_gate['enabled']==true
    end

    def record_empty_native_send(record,instruction,selector)
      event={'site'=>site(record,instruction),'selector'=>selector,'world_epoch'=>@world_epoch,
        'native_target'=>'none; positional selector missing before native target lookup',
        'exception'=>'ArgumentError','operation_override_and_missing_edges'=>'retained',
        'selection_authorized'=>false,'retention_authorized'=>false}
      @native_empty_send_events ||= []
      @native_empty_send_events << event unless @native_empty_send_events.include?(event)
    end

    def dynamic_send_arity(instruction)
      op = instruction['op']
      args = instruction.fetch('args', [])
      %w[SEND SENDB SSEND SSENDB].include?(op) ? args[2].to_i : 0
    end

    def expand_named_reflection(record, instruction, selector, state)
      args = instruction.fetch('args', [])
      argc = %w[SEND SENDB SSEND SSENDB].include?(instruction['op']) ? args[2].to_i : 0
      name_reg = args[0].to_i + 1
      names = state && first_name_set(state[name_reg])
      unless names.is_a?(Set) && !names.empty?
        widen(record['id'], instruction, "#{selector} receives an unknown method name", category: 'reflection_name')
        return
      end
      metadata_only = retain_non_escaping_method_metadata(names, record, instruction,
        world_epoch: @active_work_context&.fetch('world_epoch', @world_epoch) || @world_epoch)
      unless metadata_only
        names.each do |name|
          native_origin_producer(name)
          add_selector(name, record, instruction, "finite method name passed to #{selector}")
        end
      end
      @dispatch_events << {'site'=>site(record, instruction),'selector'=>selector,'reason'=>'finite reflection name',
        'dynamic_names'=>names.to_a.sort,'argument_count'=>argc, 'metadata_only'=>metadata_only}
    end

    def lexical_super_context_enabled?
      @callable_instruction_scope_enabled == true && @fact_effect_runtime_bound == true &&
        @fact_effect_source_profile&.supported? == true && !@catalog_mappings_retained
    end

    def lexical_super_mapping_names(id)
      return nil unless lexical_super_context_enabled?
      @lexical_super_mapping_cache ||= {}
      return @lexical_super_mapping_cache[id] if @lexical_super_mapping_cache.key?(id)
      @lexical_super_mapping_cache[id]=LexicalSuperContext.mapping_names(@snapshot,@entries,id,alias_pairs:@lexical_super_alias_pairs)
    end

    def lexical_super_saved_names(object)
      return nil unless lexical_super_context_enabled?
      LexicalSuperContext.saved_names(object)
    end

    def expand_super(record, instruction, self_context = nil, state: nil,
                     first_argument_context: nil, lifecycle_receiver_fact: nil)
      lexical_names=@active_work_context&.dig('lexical_super_names')
      selectors = Array(lexical_names).dup
      definition_names = @snapshot.fetch('method_definition_names', {}).merge(
        @snapshot.fetch('saved_method_original_names', {}))
      aliases = @snapshot.fetch('method_native_aliases', {})
      mappings = @entries.select { |row| row['target_irep'] == record['id'] }
      mappings.each do |row|
        key = row['mapping']
        original = definition_names[key]
        if original.nil?
          original = key.split('#', 2).last
        elsif !original.is_a?(String)
          widen(record['id'], instruction, "malformed original selector for #{key}", category: 'super_name')
          return
        end
        selectors << original
        alias_row = aliases[key]
        if alias_row
          if alias_row.is_a?(Hash) && alias_row['name'].is_a?(String)
            selectors << alias_row['name']
          else
            widen(record['id'], instruction, "malformed native alias origin for #{key}", category: 'super_name')
            return
          end
        end
      end
      native_aliases = aliases.filter_map do |key, row|
        next unless mappings.any? { |mapping| mapping['mapping'] == key }
        row['name'] if row.is_a?(Hash) && row['name'].is_a?(String)
      end
      selectors.concat(native_aliases)
      selectors.uniq!
      if selectors.empty?
        widen(record['id'], instruction, 'SUPER owner/method name cannot be recovered from method mappings', category: 'super_name')
        return
      end
      selectors.each do |selector|
        # SUPER forwards the actual callsite registers, not the unchanged
        # entry context. The immutable Symbol fact is useful for ordinary
        # reflection APIs as well as method_missing.
        argument_context = super_first_argument_context(instruction, state, first_argument_context)
        add_selector(selector, record, instruction, 'SUPER preserves current method selector across every owner',
          receiver_context: self_context, implicit_self: true,
          lifecycle_receiver_fact: lifecycle_receiver_fact,
          lifecycle_producer_kind: 'super_self_receiver',
          first_argument_context: argument_context)
        add_failed_selector_hook(selector, record, instruction,
          'SUPER may fail lookup after current ancestry',
          receiver_context: self_context, implicit_self: true, original_arguments:argument_context)
      end
      @dispatch_events << {'site'=>site(record, instruction),'selector'=>'<SUPER>',
        'reason'=>'selector recovered from method entry or captured lexical activation',
        'lexical_super_names'=>lexical_names, 'dynamic_names'=>selectors.sort}
    end

    def super_first_argument_context(instruction, state, _incoming_context)
      args = instruction.fetch('args', [])
      encoded = args[1]
      count = send_positional_count(encoded)
      return {'names'=>nil, 'present'=>nil} if count.nil?
      if count == 15
        packed_register = args[0].is_a?(Integer) ? args[0] + 1 : nil
        packed = packed_register && state && state[packed_register]
        return {'names'=>nil, 'present'=>packed.has_first} if packed.is_a?(ArrayNamePrefix) &&
          packed.has_first != true
        return {'names'=>immutable_symbol_name_fact(packed.first_names), 'present'=>true} if
          packed.is_a?(ArrayNamePrefix) && packed.has_first == true
        return {'names'=>nil, 'present'=>nil}
      end
      return {'names'=>nil, 'present'=>false} if count.zero?
      register = args[0].is_a?(Integer) ? args[0] + 1 : nil
      {'names'=>immutable_symbol_name_fact(state && register && state[register]), 'present'=>true}
    rescue StandardError
      {'names'=>nil, 'present'=>nil}
    end

    def add_autoload_target(constant, record, instruction)
      return if source_loader_boundary_certified?
      source = @snapshot['source_loader'] || {}
      descriptor = Array(source['autoloads']).find { |row| row['name'] == constant }
      return unless descriptor
      id = (source['source_roots'] || {})[descriptor['path']]
      id = id.to_i if id.respond_to?(:to_i)
      enqueue(id, record['id'], "autoload target for #{constant}", site: site(record, instruction)) if valid_irep_id(id)
    end

    def add_call_control_targets(op, record, instruction)
      return unless %w[CALL BLKCALL SENDB SSENDB].include?(op)
      # All saved closures/method values are roots and every syntactic child is
      # closed above. This edge records the unknown Proc call without treating
      # value/effect analysis as available.
      @dispatch_events << {'site'=>site(record, instruction),'selector'=>'<callable-value>',
        'reason'=>'callable value may dispatch to saved Closure/Method roots',
        'targets'=>[]}
    end

    def add_load_barrier_targets(selector, record, instruction)
      return unless %w[require require_relative load autoload].include?(selector)
      return if source_loader_boundary_certified?
      source = @snapshot['source_loader'] || {}
      roots = (source['source_roots'] || {}).values.filter_map do |value|
        value = value.to_i if value.respond_to?(:to_i)
        valid_irep_id(value)
      end
      roots.each { |id| enqueue(id, record['id'], "source-loader body reachable through #{selector}", site: site(record, instruction)) }
      if source['native_extensions'] == 'explicitly unsupported when executed'
        widen(record['id'], instruction, 'reachable source loader may dispatch into unsupported native extension code', category: 'native_extension')
      end
    end

    def world_mutation_selector?(selector)
      return !constant_mutation_classification_enabled? if
        NativeConstantMutationEffects::SELECTORS.include?(selector.to_s)
      return !native_eval_wrapper_effect_gate(selector)['authorized_for_candidate_classification'] if
        NativeEvalWrapperEffects.wrapper?(selector)

      always_mutating = %w[eval class_eval module_eval instance_eval instance_exec class_exec module_exec
        define_method define_singleton_method alias_method remove_method undef_method
        include prepend extend const_set remove_const private protected public module_function
        attr attr_reader attr_writer attr_accessor]
      return true if always_mutating.include?(selector)
      %w[require require_relative load autoload].include?(selector) &&
        !source_loader_boundary_certified?
    end

    def constant_mutation_classification_enabled?
      constant_mutation_effect_gate['authorized_for_candidate_classification'] == true
    end

    def constant_mutation_effect_gate
      @constant_mutation_effect_gate ||= NativeConstantMutationEffects.assess(
        audit: @runtime_edge_audit, compiler_context: @compiler_context, snapshot: @snapshot,
        root_obligations: native_root_obligation_status({}),
        receiver_context: @receiver_dispatch_context, classref_context: @classref_dispatch_context)
    end

    def record_constant_mutation(operation, record: nil, instruction: nil, route:)
      return unless constant_mutation_classification_enabled?
      site_row = record && instruction ? site(record, instruction) : nil
      key = [operation, site_row, route]
      if @constant_mutation_event_keys.add?(key)
        @constant_mutation_events << {'operation'=>operation, 'site'=>site_row, 'route'=>route,
          'root_path'=>root_path(record && record['id']),
          'incoming_edge'=>@active_work_context && @active_work_context['incoming_edge'],
          'diagnostic_scope'=>'root path is a representative parent chain; incoming edge is the current queued context',
          'invalidates'=>NativeConstantMutationEffects::DECLARATION['invalidates'],
          'preserves'=>NativeConstantMutationEffects::DECLARATION['preserves'],
          'selection_authorized'=>false, 'retention_authorized'=>false}
      end
      return if @constant_facts_invalidated
      record_fact_invalidation_receipt('constant_table', record: record, instruction: instruction, reason: operation)
      @constant_facts_invalidated = true
      @world_epoch += 1
      replay_native_failed_lookup_exclusions(operation)
      # Snapshot constant resolution is now unusable in every caller. Replay
      # earlier bodies with that premise disabled, retaining mapped-self
      # ancestry, name and block facts. Actual method mutation still performs
      # the separate TOP-self replay and full-catalog fallback below.
      @processed_work_contexts.dup.each do |work|
        enqueue(work['id'], record && record['id'],
          "constant fact invalidation replay: #{operation}", site: site_row,
          name_context: work['name_context'], self_context: work['self_context'],
          first_argument_context: work['first_argument_context'],
          block_presence_context: work['block_presence_context'],
            ordinary_method_entry:work['ordinary_method_entry'],lexical_super_names: work['lexical_super_names'], world_epoch: @world_epoch)
      end
    end

    def constant_mutation_effects_summary
      {'gate'=>constant_mutation_effect_gate, 'constant_facts_invalidated'=>@constant_facts_invalidated == true,
        'method_facts_invalidated'=>@world_facts_invalidated == true,
        'events'=>@constant_mutation_events, 'world_epoch'=>@world_epoch,
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end

    def native_eval_wrapper_effect_gate(selector)
      unless NativeEvalWrapperEffects.wrapper?(selector)
        return {'version'=>NativeEvalWrapperEffects::VERSION, 'selector'=>selector.to_s,
          'status'=>'WRAPPER_EFFECT_GATE_DENIED',
          'authorized_for_candidate_classification'=>false,
          'conditions'=>{}, 'unresolved'=>['selector is not one of the six reviewed wrappers'],
          'selection_authorized'=>false,'retention_authorized'=>false,'effect_proof'=>false}
      end

      @native_eval_wrapper_effect_gate ||= NativeEvalWrapperEffects.assess(
        selector: selector,
        audit: @runtime_edge_audit,
        audit_validation: @runtime_edge_audit_validation,
        compiler_context: @compiler_context,
        snapshot: @snapshot,
        semantic_pins: @callable_semantic_source_pins,
        root_obligations: native_root_obligation_status({}),
        receiver_context: @receiver_dispatch_context,
        classref_context: @classref_dispatch_context)
    rescue StandardError, SystemStackError => error
      {'version'=>NativeEvalWrapperEffects::VERSION, 'selector'=>selector.to_s,
        'status'=>'WRAPPER_EFFECT_GATE_DENIED',
        'authorized_for_candidate_classification'=>false,
        'conditions'=>{}, 'unresolved'=>["selector effect assessment failed closed: #{error.class}"],
        'selection_authorized'=>false,'retention_authorized'=>false,'effect_proof'=>false}
    end

    def record_native_eval_wrapper_effect_event(selector, site:, route:,
                                                alias_mapping: nil, dispatched_selector: nil)
      gate = native_eval_wrapper_effect_gate(selector)
      return unless gate['authorized_for_candidate_classification'] == true
      row = {'selector'=>selector.to_s, 'site'=>site, 'route'=>route,
        'classification'=>'native Closure-only wrapper; nested closure body remains ordinary reachability',
        'override_policy'=>'all matching application/core mapping candidates are still retained and scanned'}
      row['alias_mapping'] = alias_mapping if alias_mapping
      row['dispatched_selector'] = dispatched_selector if dispatched_selector
      key = [row['selector'], row['site'], row['route'], alias_mapping, dispatched_selector]
      return unless @native_eval_wrapper_effect_event_keys.add?(key)
      @native_eval_wrapper_effect_events << row
    rescue StandardError
      nil
    end

    def native_eval_wrapper_effects_summary
      gate = @native_eval_wrapper_effect_gate || native_eval_wrapper_effect_gate('instance_eval')
      {
        'version'=>NativeEvalWrapperEffects::VERSION,
        'status'=>gate['status'],
        'authorized_for_candidate_classification'=>gate['authorized_for_candidate_classification'] == true,
        'gate'=>gate,
        'reviewed_selectors'=>NativeEvalWrapperEffects::WRAPPERS,
        'intrinsic_effects'=>NativeEvalWrapperEffects::INTRINSIC_EFFECTS,
        'observed_events'=>@native_eval_wrapper_effect_events,
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'effect_proof'=>false
      }
    rescue StandardError, SystemStackError => error
      {'version'=>NativeEvalWrapperEffects::VERSION,
        'status'=>'WRAPPER_EFFECT_GATE_DENIED',
        'authorized_for_candidate_classification'=>false,
        'gate'=>{'unresolved'=>["effect summary failed closed: #{error.class}"]},
        'reviewed_selectors'=>NativeEvalWrapperEffects::WRAPPERS,
        'intrinsic_effects'=>NativeEvalWrapperEffects::INTRINSIC_EFFECTS,
        'observed_events'=>[], 'selection_authorized'=>false,
        'retention_authorized'=>false, 'effect_proof'=>false}
    end

    def metadata_enumeration_effect(selector)
      @metadata_enumeration_effect_assessment ||= MetadataEnumerationEffects.assess_all(
        audit: @runtime_edge_audit,
        audit_validation: @runtime_edge_audit_validation,
        compiler_context: @compiler_context,
        snapshot: @snapshot,
        semantic_pins: @callable_semantic_source_pins,
        closure_context: self,
        selectors: MetadataEnumerationEffects::SELECTORS)
      MetadataEnumerationEffects.for_selector(@metadata_enumeration_effect_assessment, selector)
    rescue StandardError, SystemStackError => error
      {'version'=>MetadataEnumerationEffects::VERSION, 'selector'=>selector.to_s,
        'scope'=>MetadataEnumerationEffects::SCOPE,
        'status'=>'METADATA_ENUMERATION_GATE_DENIED',
        'authorized_for_candidate_classification'=>false,
        'unresolved'=>["metadata enumeration assessment failed closed: #{error.class}"],
        'selection_authorized'=>false,'retention_authorized'=>false,
        'method_mapping_deletion_authorized'=>false,'descriptor_deletion_authorized'=>false,
        'effect_proof'=>false}
    end

    def record_metadata_enumeration_effect_event(selector, site:, effect:)
      row = {'selector'=>selector.to_s, 'site'=>site,
        'status'=>effect['status'],
        'authorized_for_candidate_classification'=>effect['authorized_for_candidate_classification'] == true,
        'scope'=>effect['scope'] || MetadataEnumerationEffects::SCOPE,
        'effect_classification'=>effect['effect_classification'],
        'metadata_retention_obligation'=>effect['metadata_retention_obligation'],
        'selection_authorized'=>false,'retention_authorized'=>false,
        'method_mapping_deletion_authorized'=>false}
      key = [row['selector'], row['site']]
      return unless @metadata_enumeration_effect_event_keys.add?(key)
      @metadata_enumeration_effect_events << row
    rescue StandardError
      nil
    end

    def metadata_enumeration_effects_summary
      @metadata_enumeration_effect_assessment || {
        'version'=>MetadataEnumerationEffects::VERSION,
        'selectors'=>MetadataEnumerationEffects::SELECTORS,
        'scope'=>MetadataEnumerationEffects::SCOPE,
        'status'=>'NOT_OBSERVED',
        'authorized_for_candidate_classification'=>false,
        'unresolved'=>['no reviewed metadata enumeration selector was observed'],
        'selection_authorized'=>false,'retention_authorized'=>false,
        'method_mapping_deletion_authorized'=>false,'descriptor_deletion_authorized'=>false,
        'effect_proof'=>false
      }
    rescue StandardError, SystemStackError => error
      {'version'=>MetadataEnumerationEffects::VERSION,
        'selectors'=>MetadataEnumerationEffects::SELECTORS,
        'scope'=>MetadataEnumerationEffects::SCOPE,
        'status'=>'METADATA_ENUMERATION_GATE_DENIED',
        'authorized_for_candidate_classification'=>false,
        'unresolved'=>["metadata enumeration summary failed closed: #{error.class}"],
        'selection_authorized'=>false,'retention_authorized'=>false,
        'method_mapping_deletion_authorized'=>false,'descriptor_deletion_authorized'=>false,
        'effect_proof'=>false}
    end

    # ArrayNamePrefix/ArrayKindFact already prove a physical Array on the
    # normal CFG edge. Use that kind as an ancestry lower bound, preserving
    # every possible override/singleton owner in the current lookup graph.
    # Unlike constant values this fact does not depend on constant tables.
    def array_receiver_gate_current?(epoch)
      @callable_instruction_scope_enabled && strict_host_owner_gate_current? &&
        @fact_effect_runtime_bound == true && fact_effect_runtime_bound? && source_loader_boundary_certified? &&
        epoch == @world_epoch && !@world_facts_invalidated && !@owner_refinement_disabled &&
        @receiver_dispatch_context.metadata_complete? && NativeCallFrameEffects.unpublished_frame?(@snapshot)
    end

    def array_receiver_flow_at_site(record, instruction, selector, state, world_epoch:)
      return unless array_receiver_gate_current?(world_epoch) &&
        %w[SEND SEND0 SENDB].include?(instruction['op']) &&
        !instruction.key?('core_fixed') && !instruction.key?('core_operation') &&
        static_selector_instruction?(record, instruction, selector) &&
        @snapshot.dig('classes', 'Array', 'builtin') == true
      args = instruction['args']
      return unless args.is_a?(Array) && args[0].is_a?(Integer) &&
        exact_array_register?(state, args[0])
      return unless instruction['op'] == 'SEND0' ||
        (args[2].is_a?(Integer) && args[2].between?(0, 14))
      if instruction['op'] == 'SENDB'
        # Unknown &:to_proc coercion could reenter Ruby before lookup. Only
        # the existing source-bound nil/Proc proof excludes that coercion.
        return unless native_block_conversion_gate['enabled'] == true &&
          dispatch_block_presence(record, instruction, @active_work_context&.dig('block_presence_context'),
            world_epoch: world_epoch)
      end
      bound = @receiver_dispatch_context.for_mapping('Array#' + selector.to_s)
      return unless bound
      {bound: bound, event: {'site'=>site(record, instruction), 'flow_kind'=>'physical_array_kind',
        'world_epoch'=>world_epoch, 'runtime_bound'=>true, 'receiver_fact'=>bound.to_h,
        'classification'=>'existing normal-edge physical Array fact; ancestry candidates only; callbacks and exceptions retained'}}
    rescue StandardError
      nil
    end

    def private_rest_array_gate_current?(epoch)
      @callable_instruction_scope_enabled && strict_host_owner_gate_current? &&
        @fact_effect_runtime_bound == true && fact_effect_runtime_bound? && source_loader_boundary_certified? &&
        epoch==@world_epoch && !@world_facts_invalidated && !@constant_facts_invalidated &&
        !@owner_refinement_disabled && NativeCallFrameEffects.unpublished_frame?(@snapshot)
    end

    def private_rest_array_scope_for(record,context,indices,world_epoch:)
      return unless private_rest_array_gate_current?(world_epoch)
      work=@active_work_context
      query=CurrentMethodBlockQuery.supported?(snapshot:@snapshot,record_id:record['id'],
        ordinary_method_entry:work && work['ordinary_method_entry'],runtime_bound:true)
      result=(@private_rest_array_scope ||= PrivateRestArrayScope.new(@snapshot)).prove(
        record:record,context:context,indices:indices,
        ordinary_method_entry:work && work['ordinary_method_entry'],runtime_bound:true,current_block_query_bound:query)
      if result
        (@private_rest_array_events ||= []) << result.merge('irep'=>record['id'],'world_epoch'=>world_epoch,
          'instruction_count_before'=>indices.length,'instruction_count_after'=>result['normal_reachable_indices'].length)
      end
      result
    end

    def entry_predicate_scope_for(record,context,block_presence,indices,world_epoch:)
      # Select the supported entry shape before running expensive Host gates.
      first=record['instructions']&.first
      return unless first && first['op']=='ENTER' && context.is_a?(Hash) && context['keywords']=='none' &&
        PositionalSequence.from_context(context)&.length &&
        ClosureValues::PositionalEntry.decode(first['args'][0]).values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest)==[0,0,1,0,0,0]
      work=@active_work_context
      return unless work && work['id']==record['id'] && work['ordinary_method_entry']==true
      # Build the candidate without granting it authority; authenticate only
      # when it would actually remove an instruction from this context.
      candidate=(@entry_predicate_scope ||= EntryPredicateScope.new(@snapshot,types:@rbs_type_contracts)).prove(
        record:record,context:context,block_presence:block_presence,indices:indices,
        ordinary_method_entry:true,runtime_bound:true)
      return unless candidate && private_rest_array_gate_current?(world_epoch) &&
        NativeConstantMutationEffects.runtime_source_identity['supported']==true &&
        block_presence_gate_current?(world_epoch)
      events=(@entry_predicate_events ||= [])
      events << candidate.merge('irep'=>record['id'],'world_epoch'=>world_epoch,
        'first_argument_context'=>first_argument_context_manifest(context)) if events.length<4096
      candidate
    rescue StandardError, SystemStackError
      nil
    end

    def retain_empty_array_query(record,instruction)
      keys=%w[Enumerable#any? Array#each]
      pending=keys.map { |key|@snapshot.fetch('core_methods')[key] }; retained=Set.new
      until pending.empty?
        id=pending.pop;return false unless valid_irep_id(id)
        next unless retained.add?(id)
        pending.concat(@records.fetch(id).fetch('children'))
      end
      @retained.merge(retained)
      keys.each do |key|
        @mapping_events << {'mapping_entry'=>['core_methods',key,@snapshot['core_methods'][key]],
          'selector'=>key.split('#',2)[1],'site'=>site(record,instruction),
          'reason'=>'reviewed empty rest Array query; physical Ruby bodies retained; no block is invoked'}
      end
      true
    rescue StandardError
      false
    end

    def forwarded_native_block_presence(record,instruction,state)
      work=@active_work_context;return unless work && native_producer_contracts_bound?
      presence=dispatch_block_presence(record,instruction,work['block_presence_context'],world_epoch:work['world_epoch'])
      return presence if presence
      forwarding=private_keyword_forwarding_for(record)
      presence=forwarding.fetch('block_presence_by_index',{})[record['instructions'].index(instruction)]
      return presence if presence
      return unless %w[SENDB SSENDB].include?(instruction['op']) && instruction['args'][2]==15 &&
        exact_array_register?(state,instruction['args'][0]+1) && native_block_conversion_gate['enabled'] &&
        NativeCallFrameEffects.unpublished_frame?(@snapshot) && block_presence_gate_current?(work['world_epoch'])
      operand=@block_argument_flow.send(:explicit_block_operand_register,instruction)
      proof=@block_argument_flow.prove(record:record,instruction:instruction,operand_register:operand,
        source_bound_entry:true,entry_block_presence:work['block_presence_context'],
        noncallback_constant_sites: @active_constructor_flow&.irep_id==record['id'] &&
          private_rest_array_gate_current?(work['world_epoch']) ? Array(@active_constructor_flow.noncallback_constant_sites) : [],
        preserve_callback_locals:call_frame_effect_gate['enabled']==true)
      'known_nil' if proof.supported? && proof.possible_kinds==[BlockArgumentFlow::NIL_KIND]
    rescue StandardError
      nil
    end

    def private_rest_symbol_sites_for(record,context,by_pc)
      return {} unless @callable_instruction_scope_enabled && strict_host_owner_gate_current? &&
        @fact_effect_runtime_bound == true && fact_effect_runtime_bound? &&
        source_loader_boundary_certified? && !@world_facts_invalidated && !@constant_facts_invalidated &&
        !@owner_refinement_disabled && @receiver_dispatch_context.metadata_complete? &&
        NativeOpcodeSymbolEffects.unpublished_frame?(@snapshot)
      owners=@receiver_dispatch_context.send(:owner_closure,'Array')
      key=[record['id'],first_argument_context_signature(context),@world_epoch]
      @private_rest_symbol_cache ||= {}
      @private_rest_symbol_cache[key] ||= begin
        sites=PrivateRestSymbolFlow.compute(snapshot:@snapshot,record:record,context:context,runtime_bound:true,
          readonly_call:->(selector) { PrivateRestSymbolFlow.readonly_array_call?(selector,@snapshot,owners,@records) },
          successors:->(at) { successors(record,at,by_pc) })
        sites.each do |index,fact|
          (@private_rest_symbol_events ||= []) << {'irep'=>record['id'],'pc'=>record['instructions'][index]['pc'],
            'names'=>fact.names.to_a.sort,'world_epoch'=>@world_epoch,
            'proof'=>'private one-element rest Array; no exposure before native Integer index read'}
        end
        sites
      end
    rescue StandardError, SystemStackError
      {}
    end

    def private_rest_prefixes_for(record,context,by_pc)
      return {} unless @callable_instruction_scope_enabled && strict_host_owner_gate_current? &&
        @fact_effect_runtime_bound == true && fact_effect_runtime_bound? &&
        source_loader_boundary_certified? && !@world_facts_invalidated && !@constant_facts_invalidated &&
        !@owner_refinement_disabled && @receiver_dispatch_context.metadata_complete? &&
        NativeOpcodeSymbolEffects.unpublished_frame?(@snapshot)
      key=[record['id'],first_argument_context_signature(context),@world_epoch]
      @private_rest_prefix_cache ||= {}
      @private_rest_prefix_cache[key] ||= begin
        aliases=PrivateRestPrefixFlow.compute(snapshot:@snapshot,record:record,context:context,runtime_bound:true,
          successors:->(at) { successors(record,at,by_pc) })
        tail=ArgumentPrefixRelations.following(context)
        prefix=ArrayNamePrefix.new(token:[:private_rest_prefix,key].freeze,
          has_first:true,first_names:tail && tail['names'],exact_length:nil)
        aliases.transform_values { |slots|slots.to_h { |slot|[slot,prefix] } }
      end
    rescue StandardError, SystemStackError
      {}
    end

    def private_keyword_forwarding_for(record)
      entry=record.fetch('instructions',[]).first;work=@active_work_context
      return {} unless entry && entry['op']=='ENTER' && entry['args'].length==1 &&
        ClosureValues::PositionalEntry.decode(entry['args'][0]).values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest,:block,:no_block)==[0,0,1,0,0,1,1,0] &&
        work && work['id']==record['id'] && work['ordinary_method_entry']==true &&
        work['first_argument_context'].is_a?(Hash) && work['first_argument_context']['keywords']=='none' &&
        private_rest_array_gate_current?(work['world_epoch']) && native_block_conversion_gate['enabled']==true
      profile=fresh_array_hashcat_name_flow_profile
      return {} unless profile['supported']==true
      key=[record['id'],first_argument_context_signature(work['first_argument_context']),work['world_epoch'],work['block_presence_context']]
      @private_keyword_forwarding_results ||= {}
      @private_keyword_forwarding_results[key] ||= PrivateKeywordForwardingFlow.prove(
        snapshot:@snapshot,record:record,context:work['first_argument_context'],
        ordinary_method_entry:true,runtime_bound:true,source_profile:profile['local_source_profile'],
        block_presence:work['block_presence_context']).then do |proof|
          proof.empty? ? {} : proof.merge('irep'=>record['id'],'world_epoch'=>work['world_epoch'],
            'selection_authorized'=>false,'retention_authorized'=>false)
        end
    rescue StandardError, SystemStackError
      {}
    end

    def array_block_self_relations_for(record,self_context,classref_sites,world_epoch:)
      return [] unless self_context.is_a?(ReceiverDispatchContext::Bound) &&
        !AnalysisDemandSites.query(record,ops:%w[SENDB],selectors:%w[map collect]).empty? &&
        private_rest_array_gate_current?(world_epoch) && keyword_protocol_runtime_bound?
      @array_block_self_relation ||= ArrayBlockSelfRelation.new(@snapshot,types:@rbs_type_contracts)
      @array_block_self_relation.prove(record:record,self_context:self_context,classref_sites:classref_sites,runtime_bound:true,
        stable_slot:->(slot) { symbol_register_stable_across_child_calls?(record,slot) })
    rescue StandardError, SystemStackError
      []
    end

    def rbs_class_field_flow_for(record,self_context,classref_sites,world_epoch:)
      return unless @rbs_type_contracts && self_context.is_a?(ReceiverDispatchContext::Bound) &&
        self_context.kind=='owner_ancestor' && self_context.anchor.start_with?('SingletonClass:') &&
        record['symbols'].any? { |name|name.start_with?('@') && @rbs_type_contracts.class_field_type(self_context.anchor.delete_prefix('SingletonClass:'),name) } &&
        private_rest_array_gate_current?(world_epoch) && keyword_protocol_runtime_bound?
      @rbs_field_call_frame_gate ||= NativeCallFrameEffects.assess(audit:@runtime_edge_audit,
        compiler_context:@compiler_context,snapshot:@snapshot)
      return unless @rbs_field_call_frame_gate['enabled']==true
      @rbs_class_field_flow ||= RbsClassFieldFlow.new(@snapshot,types:@rbs_type_contracts)
      constructor_inputs=classref_sites.sort_by { |pc,_|pc }.map do |pc,row|
        fact=row['receiver_fact']
        [pc,row['selector'],fact.respond_to?(:to_h) ? fact.to_h : nil]
      end
      key=[record['id'],self_context_signature(self_context),world_epoch,constructor_inputs]
      @rbs_class_field_results[key] ||= @rbs_class_field_flow.analyze(record:record,self_context:self_context,
        classref_sites:classref_sites,runtime_bound:true,world_epoch:world_epoch)
    rescue StandardError, SystemStackError
      nil
    end

    def field_block_self_relations_for(record,self_context,flow,world_epoch:)
      return [] if AnalysisDemandSites.query(record,ops:%w[SENDB]).empty?
      return [] unless flow&.complete? && private_rest_array_gate_current?(world_epoch) && keyword_protocol_runtime_bound?
      @field_block_self_relation ||= FieldBlockSelfRelation.new(@snapshot,types:@rbs_type_contracts)
      @field_block_self_relation.prove(record:record,self_context:self_context,flow:flow,runtime_bound:true)
    rescue StandardError, SystemStackError
      []
    end

    def keyword_protocol_runtime_bound?
      return @keyword_protocol_runtime_bound unless @keyword_protocol_runtime_bound.nil?
      @keyword_protocol_runtime_bound=NativeConstantMutationEffects.runtime_source_identity['supported']==true
    end

    def rbs_keyword_yield_relations_for(record,world_epoch:)
      work=@active_work_context
      return [] unless work && work['id']==record['id'] && work['ordinary_method_entry']==true &&
        record['instructions'].first&.dig('op')=='ENTER' &&
        ClosureValues::PositionalEntry.decode(record['instructions'][0]['args'][0])[:keyword_rest]==1 &&
        !AnalysisDemandSites.query(record,ops:%w[SENDB],selectors:%w[each]).empty? &&
        private_rest_array_gate_current?(world_epoch) && keyword_protocol_runtime_bound?
      mappings=@entries.filter_map { |e|e['mapping'] if e['target_irep']==record['id'] }.uniq
      return [] if mappings.empty?
      @rbs_keyword_yield_relation ||= RbsKeywordYieldRelation.new(@snapshot,types:@rbs_type_contracts)
      @rbs_keyword_yield_relation.prove(record:record,mappings:mappings,ordinary_method_entry:true,runtime_bound:true)
    rescue StandardError, SystemStackError
      []
    end

    def finite_interpolation_sites_for(record,context)
      work=@active_work_context
      return {} unless work && work['id']==record['id'] && context.is_a?(Hash) &&
        context['names'].is_a?(MethodEntryNameFlow::SymbolNameSet) &&
        record['instructions'].any? { |i|i['op']=='STRCAT' } &&
        private_rest_array_gate_current?(work['world_epoch']) && keyword_protocol_runtime_bound?
      @finite_interpolation_flow ||= FiniteInterpolationFlow.new(@snapshot,types:@rbs_type_contracts)
      @finite_interpolation_flow.prove(record:record,context:context,runtime_bound:true)
    rescue StandardError, SystemStackError
      {}
    end

    def selector_name_flow(record, name_context, first_argument_context = nil, normal_return_names: {})
      instructions = record.fetch('instructions', [])
      return {states: []} if instructions.empty?
      catch_handlers = record['catch_handlers']
      unless catch_handlers.is_a?(Array) &&
          (catch_handlers.empty? || FactEffects.valid_catch_handler_table?(record))
        record_fact_effect_loss(site: {'irep'=>record['id']}, opcode: nil,
          fact_domain: 'all', reason: 'malformed_catch_handler_table')
        return {states: {}}
      end
      by_pc = instructions.each_with_index.to_h { |row, index| [row.fetch('pc'), index] }
      by_pc[record.fetch('ilen', 0)] = instructions.length
      interpolation_sites = finite_interpolation_sites_for(record,first_argument_context)
      private_rest_sites = private_rest_symbol_sites_for(record,first_argument_context,by_pc)
      private_prefixes = private_rest_prefixes_for(record,first_argument_context,by_pc)
      forwarding=private_keyword_forwarding_for(record)
      states = {0 => {}}
      queue = [0]
      queued = Set[0]
      updates = 0
      while (index = queue.shift)
        queued.delete(index)
        input = states.fetch(index).dup
        private_prefixes.fetch(index,{}).each { |slot,fact|input[slot]=fact }
        instruction = instructions.fetch(index)
        effect = instruction['op'] == 'SUPER' ? fact_effect_for_super(input, record, instruction) : nil
        output = transfer_names(input, record, instruction, name_context,
          first_argument_context, fact_effect: effect, private_rest_symbol: private_rest_sites[index])
        output=input.dup if Array(forwarding['empty_merge_indices']).include?(index)
        write_name(output,instruction['args'][0],interpolation_sites[index].to_set) if interpolation_sites[index]
        if (names = normal_return_names[index])
          write_name(output, instruction['args'][0], names.to_set, immutable_symbol: true)
        end
        successors(record, index, by_pc).each do |dest|
          merge = merge_name_states(states[dest], output)
          next if states[dest] == merge
          states[dest] = merge
          queue << dest if queued.add?(dest)
          updates += 1
          if updates > [instructions.length * 12, 4096].max
            @widen_events << {'site'=>{'irep'=>record['id']},'category'=>'cfg_budget',
              'reason'=>'finite selector CFG budget exceeded; dynamic operands widen at this record'}
            return {states: {}}
          end
        end
        catch_handlers.each do |handler|
          next unless instruction['pc'] >= handler['begin'] && instruction['pc'] < handler['end']
          dest = by_pc[handler['target']]
          next unless dest
          # Ensure handlers can run on normal and exceptional exits, while
          # rescue handlers run after a source-proved exceptional projection.
          # Unknown/malformed effects are TOP (the empty finite-fact state).
          edge_state = if handler['type'] == 1
            {}
          elsif FactEffects.nonraising_local_opcode?(record: record,
              instruction: instruction, source_profile: @fact_effect_source_profile,
              runtime_bound: @fact_effect_runtime_bound && fact_effect_runtime_bound?)
            next
          elsif instruction['op'] == 'SUPER'
            projection = FactEffects.exceptional_state(input: input,
              post_state: output, effect: effect,
              symbol_fact: method(:immutable_symbol_selector_fact?))
            record_fact_effect_projection(projection, record, instruction, edge: 'exception')
            projection.state || {}
          else
            record_fact_effect_loss(site: site(record, instruction),
              opcode: instruction['op'], fact_domain: 'all', reason: 'unknown_exception_effect')
            {}
          end
          merge = merge_name_states(states[dest], edge_state)
          next if states[dest] == merge
          states[dest] = merge
          queue << dest if queued.add?(dest)
          updates += 1
          if updates > [instructions.length * 12, 4096].max
            @widen_events << {'site'=>{'irep'=>record['id']},'category'=>'cfg_budget',
              'reason'=>'exceptional finite selector CFG budget exceeded'}
            return {states: {}}
          end
        end
      end
      private_prefixes.each { |index,facts|states[index]=states[index].merge(facts) if states.key?(index) }
      {states: states}
    rescue StandardError => error
      @widen_events << {'site'=>{'irep'=>record['id']},'category'=>'cfg_error',
        'reason'=>"selector CFG unavailable: #{error.class}"}
      {states: {}}
    end

    def transfer_names(input, record, instruction, name_context,
                       first_argument_context = nil, fact_effect: nil, private_rest_symbol: nil)
      op = instruction.fetch('op')
      args = instruction.fetch('args', [])
      output = input.dup
      local_effect = OpcodeRegisterEffects.describe(record, instruction)
      if %w[LOADSYM SYMBOL].include?(op)
        return {} unless local_effect.local_normal?
        name = OpcodeRegisterEffects.literal_symbol(record, instruction)
        write_name(output, args[0], name, immutable_symbol: true)
      elsif op == 'STRING'
        entry = record.fetch('pool', [])[args[1]]
        hex = entry.is_a?(Hash) && entry['type'] == 0 && entry['bytes'].is_a?(String) ? entry['bytes'] : nil
        bytes = hex && hex.match?(/\A(?:[0-9a-fA-F]{2})*\z/) ? [hex].pack('H*') : nil
        name = bytes&.force_encoding(Encoding::UTF_8)
        write_name(output, args[0], name&.valid_encoding? ? name : nil)
      elsif op == 'MOVE'
        value = output[args[1]]
        output.delete(args[0])
        output[args[0]] = duplicate_name_fact(value) if name_fact?(value)
      elsif op == 'GETUPVAR'
        name = name_context && name_context[[args[2], args[1]]]
        immutable_symbol = @captured_method_symbol_slots &&
          @captured_method_symbol_slots[name_context]&.include?([args[2], args[1]])
        write_name(output, args[0], name, immutable_symbol: immutable_symbol == true)
      elsif op == 'ARRAY'
        count = args[1]
        first = count.is_a?(Integer) && count.positive? ? scalar_name_set(output[args[0]]) : nil
        output[args[0]] = ArrayNamePrefix.new(token: [record['id'], instruction['pc'], name_context_signature(name_context)].freeze,
          has_first: count.is_a?(Integer) && count.positive?, first_names: first,
          second_present: count.is_a?(Integer) ? count>1 : nil,
          second_names: count.is_a?(Integer) && count>1 ? immutable_symbol_name_fact(output[args[0]+1]) : nil,
          exact_length:count)
      elsif op == 'ARRAY2'
        base = args[1]
        count = args[2]
        first = count.is_a?(Integer) && count.positive? ? scalar_name_set(output[base]) : nil
        output[args[0]] = ArrayNamePrefix.new(token: [record['id'], instruction['pc'], name_context_signature(name_context)].freeze,
          has_first: count.is_a?(Integer) && count.positive?, first_names: first,
          second_present: count.is_a?(Integer) ? count>1 : nil,
          second_names: count.is_a?(Integer) && count>1 ? immutable_symbol_name_fact(output[base+1]) : nil,
          exact_length:count)
      elsif op == 'GETIDX' && private_rest_symbol.is_a?(MethodEntryNameFlow::SymbolNameSet)
        output.replace(callback_array_kind_state(input,record,instruction))
        output[args[0]]=private_rest_symbol
      elsif op == 'HASH'
        # The zero-entry native constructor only allocates and writes A.
        # Nonempty hashes can call user-defined hash/eql? and remain barriers.
        destination = validated_empty_hash_destination(args, record)
        destination.nil? ? output.clear : output.delete(destination)
      elsif op == 'HASHCAT'
        preserve_fresh_symbol_array_across_hashcat!(output, record, instruction)
      elsif op == 'ADD'
        output.replace(project_opcode_symbol_facts(input, record, instruction))
      elsif %w[STRCAT SETIDX GETIDX GETIDX0].include?(op)
        # A callback may mutate Array contents, while a proved untouched
        # caller slot still contains an Array. No scalar name is preserved.
        output.replace(callback_array_kind_state(input, record, instruction))
      elsif op == 'ARYCAT'
        array_concat_name_prefix!(output, args[0], record, instruction, name_context)
      elsif op == 'ARGARY'
        argary_name_prefix!(output, args, record, instruction, name_context)
      elsif op == 'LOADNIL'
        output.delete(args[0])
        output[args[0]] = NIL_NAME_FACT if args[0].is_a?(Integer)
      elsif op == 'OCLASS'
        # The pinned VM path constructs the fixed Object ClassRef into only
        # operand A; it does not dispatch Ruby or mutate another local. Keep
        # unrelated NameFlow facts, but fail closed on malformed operands.
        destination = validated_oclass_destination(args, record)
        destination.nil? ? output.clear : output.delete(destination)
      elsif local_effect.local_normal?
        local_effect.writes.each { |register| output.delete(register) }
      elsif op == 'ENTER'
        # vm_enter allocates the rest formal as an Array before the body runs.
        # This is a source-level runtime guarantee, unlike an unknown splat
        # operand whose vm_splat path may call user-defined to_a.
        register = rest_argument_register(record, args)
        if register
          output[register] = ArrayKindFact.new(
            token: [:rest_formal, record['id'], register].freeze)
        end
        seed_method_entry_names!(output, record, instruction, first_argument_context)
      elsif op == 'GETCONST'
        # The generated generic runtime resolves GETCONST from its immutable
        # compile-time class table and returns a ClassRef; it does not send
        # const_missing. Only the destination register changes.
        output.delete(args[0])
      elsif op == 'GETMCNST'
        # GETMCNST can re-enter const_missing. Without a closure over the
        # current activation, that callback cannot replace a local register;
        # it can mutate Array contents, so retain only physical Array kind.
        if record.fetch('children', []).empty?
          downgrade_array_contents!(output)
          output.delete(args[0])
        else
          preserve_stable_child_facts!(output, record)
          output.delete(args[0])
        end
      elsif SEND_LIKE.include?(op) || op == 'BLKCALL'
        callback_name_barrier!(output, record, instruction)
      elsif %w[BLOCK LAMBDA].include?(op)
        # Closure construction allocates a callable and captures the current
        # frame; it does not execute the child body. Future callback barriers
        # account for child writes and mutable captured Array contents.
        output.delete(args[0]) if args[0].is_a?(Integer)
      elsif op == 'EXCEPT'
        # EXCEPT writes its destination with the pending exception (or nil).
        # A prior method_missing formal in that register is no longer current.
        output.delete(args[0]) if args[0].is_a?(Integer)
      elsif op == 'RESCUE'
        # RESCUE stores the is-a? result in its second operand.
        output.delete(args[1]) if args[1].is_a?(Integer)
      elsif op == 'SUPER'
        effect = fact_effect || fact_effect_for_super(input, record, instruction)
        projection = FactEffects.apply_normal(state: input, effect: effect,
          symbol_fact: method(:immutable_symbol_selector_fact?))
        record_fact_effect_projection(projection, record, instruction, edge: 'normal')
        output.replace(projection.state || {})
      elsif PRESERVE.include?(op)
        output
      elsif %w[GETIV GETGV GETSV GETCV].include?(op)
        output.delete(args[0]) if args[0].is_a?(Integer)
      else
        # An opcode not audited as a local-only write can invoke Ruby or write
        # captured state. Drop all selector constants at that boundary.
        output.clear
      end
      output
    end

    def self_classref_names(context)
      @self_class_result_gate ||= NativeSelfClassResult.assess(
        audit: @runtime_edge_audit, compiler_context: @compiler_context, snapshot: @snapshot)
      NativeSelfClassResult.classrefs(snapshot: @snapshot, context: context,
        receiver_dispatch: @receiver_dispatch_context,
        runtime_bound: @self_class_result_gate['enabled'] == true && !@self_class_result_disabled &&
          !@world_facts_invalidated && !@owner_refinement_disabled)
    end

    def call_frame_effect_gate
      @call_frame_effect_gate ||= NativeCallFrameEffects.assess(
        audit: @runtime_edge_audit, compiler_context: @compiler_context, snapshot: @snapshot)
    end

    def opcode_symbol_effect_gate
      @opcode_symbol_effect_gate ||= NativeOpcodeSymbolEffects.assess(
        audit: @runtime_edge_audit, compiler_context: @compiler_context, snapshot: @snapshot)
    end

    def project_opcode_symbol_facts(input, record, instruction)
      result = NativeOpcodeSymbolEffects.project(input: input, record: record, instruction: instruction,
        runtime_bound: opcode_symbol_effect_gate['enabled'] == true,
        captures_complete: @setupvar_targets_complete,
        symbol_fact: method(:immutable_symbol_selector_fact?),
        stable_register: ->(register) { symbol_register_stable_across_child_calls?(record, register) },
        frame_unpublished: NativeOpcodeSymbolEffects.unpublished_frame?(@snapshot))
      if result.any?
        (@opcode_symbol_effect_events ||= []) << {'site'=>site(record, instruction),
          'preserved_registers'=>result.keys.sort, 'fact_type'=>'SymbolLiteral',
          'selection_authorized'=>false, 'retention_authorized'=>false}
      end
      result
    end

    def fact_effect_runtime_bound?
      emitter = fresh_array_hashcat_name_flow_profile
      conditions = emitter.is_a?(Hash) && emitter['conditions'].is_a?(Hash) ? emitter['conditions'] : {}
      required = %w[fresh_host_audit callable_semantic_sources_bound
        native_producer_contracts_bound runtime_resource_tree_and_source_profile_bound
        active_emitter_chains_bound]
      @fact_effect_runtime_conditions = required.to_h do |key|
        [key, conditions[key] == true]
      end.merge('fact_effect_source_profile_bound'=>
        FactEffects.valid_source_profile?(@fact_effect_source_profile))
      @fact_effect_runtime_conditions.values.all? { |value| value == true }
    rescue StandardError
      false
    end

    def fact_effect_for_super(input, record, instruction)
      symbol_registers = if input.is_a?(Hash)
        input.filter_map do |register, fact|
          register if register.is_a?(Integer) && register < record.fetch('nlocals', 0) &&
            immutable_symbol_selector_fact?(fact)
        end
      else
        []
      end
      frame_inaccessible = FactEffects.caller_frame_slot_inaccessible?(
        record: record, snapshot: @snapshot, setupvar_targets: @setupvar_targets,
        setupvar_targets_complete: @setupvar_targets_complete,
        symbol_registers: symbol_registers,
        source_profile: @fact_effect_source_profile,
        runtime_bound: @fact_effect_runtime_bound && fact_effect_runtime_bound?,
        current_instruction: instruction)
      FactEffects.super_effect(record: record, instruction: instruction,
        source_profile: @fact_effect_source_profile,
        runtime_bound: @fact_effect_runtime_bound && fact_effect_runtime_bound?,
        caller_frame_slot_inaccessible: frame_inaccessible,
        stable_registers: symbol_registers,
        captured_slot_writes: @setupvar_targets.map(&:first))
    rescue StandardError
      FactEffects.unknown_effect('unknown_effect')
    end

    def immutable_symbol_selector_fact?(fact)
      return false unless fact.is_a?(MethodEntryNameFlow::SymbolNameSet)
      names = fact.names
      names.is_a?(Set) && names.frozen? && !names.empty? &&
        names.length <= MAX_FINITE_NAMES && names.all? do |name|
          name.is_a?(String) && name.frozen? && !name.empty? && name.valid_encoding?
        end
    rescue StandardError
      false
    end

    # Symbol names are immutable runtime values. The Set that represents them
    # is compiler metadata and older callers need not have frozen that Set.
    # Copy it before retaining the fact so later metadata edits cannot change
    # the retained selector set. Untyped String facts are never promoted.
    def copy_immutable_symbol_selector_fact(fact)
      return unless fact.is_a?(MethodEntryNameFlow::SymbolNameSet)
      names = fact.names
      return unless names.is_a?(Set) && !names.empty? && names.length <= MAX_FINITE_NAMES
      return unless names.all? do |name|
        name.is_a?(String) && name.frozen? && !name.empty? && name.valid_encoding?
      end
      MethodEntryNameFlow::SymbolNameSet.new(names: names.dup.freeze).freeze
    rescue StandardError
      nil
    end

    def record_fact_effect_projection(projection, record, instruction, edge:)
      unless projection.is_a?(FactEffects::Projection)
        record_fact_effect_loss(site: site(record, instruction), opcode: instruction['op'],
          fact_domain: 'all', reason: 'unknown_effect')
        return
      end
      if projection.status == 'top'
        @fact_effect_unknown_count += 1
        record_fact_effect_loss(site: site(record, instruction), opcode: instruction['op'],
          fact_domain: 'all', reason: 'unknown_effect')
      elsif edge == 'exception'
        @fact_effect_exception_count += 1
      else
        @fact_effect_normal_count += 1
      end
      Array(projection.losses).each do |loss|
        record_fact_effect_loss(site: site(record, instruction), opcode: instruction['op'],
          fact_domain: loss['fact_domain'], reason: loss['reason'])
      end
    rescue StandardError
      record_fact_effect_loss(site: site(record, instruction), opcode: instruction['op'],
        fact_domain: 'all', reason: 'unknown_effect')
    end

    def record_fact_effect_loss(site:, opcode:, fact_domain:, reason:)
      @fact_effect_loss_counts ||= Hash.new(0)
      @fact_effect_loss_samples ||= []
      @fact_effect_loss_total ||= 0
      domain = fact_domain.is_a?(String) ? fact_domain : 'unknown'
      why = reason.is_a?(String) ? reason : 'unknown_effect'
      @fact_effect_loss_counts[[domain, why]] += 1
      @fact_effect_loss_total += 1
      if @fact_effect_loss_samples.length < FactEffects::MAX_LOSS_SAMPLES
        @fact_effect_loss_samples << {'site'=>site, 'opcode'=>opcode,
          'fact_domain'=>domain, 'reason'=>why}
      end
    rescue StandardError
      @fact_effect_unknown_count += 1
    end

    def fact_effects_summary
      profile = @fact_effect_source_profile
      {'version'=>FactEffects::VERSION,
        'source_profile'=>profile.respond_to?(:to_h) ? profile.to_h : {'supported'=>false},
        'runtime_bound'=>@fact_effect_runtime_bound == true,
        'runtime_conditions'=>@fact_effect_runtime_conditions || {},
        'normal_projection_count'=>@fact_effect_normal_count || 0,
        'exception_projection_count'=>@fact_effect_exception_count || 0,
        'unknown_projection_count'=>@fact_effect_unknown_count || 0,
        'loss_count'=>@fact_effect_loss_total || 0,
        'loss_counts'=>(@fact_effect_loss_counts || {}).sort_by do |(domain, reason), _count|
          [domain, reason]
        end.map do |(domain, reason), count|
          {'fact_domain'=>domain, 'reason'=>reason, 'count'=>count}
        end,
        'loss_samples'=>@fact_effect_loss_samples || [],
        'selection_authorized'=>false, 'retention_authorized'=>false}
    rescue StandardError => error
      {'version'=>FactEffects::VERSION, 'runtime_bound'=>false,
        'reason'=>"fact effect summary unavailable: #{error.class}",
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end

    def validated_oclass_destination(args, record)
      return unless args.is_a?(Array) && args.length == 1 && record.is_a?(Hash)
      destination = args[0]
      nregs = record['nregs']
      return unless destination.is_a?(Integer) && destination >= 0 &&
        nregs.is_a?(Integer) && nregs.positive? && destination < nregs
      destination
    rescue StandardError
      nil
    end

    def validated_empty_hash_destination(args, record)
      return unless args.is_a?(Array) && args.length == 2 && args[1] == 0
      destination = args[0]
      nregs = record.is_a?(Hash) && record['nregs']
      return unless destination.is_a?(Integer) && destination >= 0 &&
        nregs.is_a?(Integer) && nregs.positive? && destination < nregs
      destination
    rescue StandardError
      nil
    end

    def fresh_array_hashcat_name_flow_profile
      return @fresh_array_hashcat_profile if @fresh_array_hashcat_profile
      local_profile = FreshArrayHashcatNameFlow.source_profile
      source_hashes = NativeCloneReceiverFlow::ACTIVE_GENERATOR_CHAIN_PATHS.to_h do |relative|
        path = File.expand_path("../#{relative}", __dir__)
        [relative, File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil]
      end
      emitter_profile = NativeCloneReceiverFlow.active_generator_emission_chain_profile(
        compiler_context: @compiler_context, root: File.expand_path('..', __dir__),
        source_sha256: source_hashes)
      conditions = {
        'fresh_host_audit'=>@runtime_edge_audit_validation&.fetch('validated_for_compiler_context', false) == true &&
          @runtime_edge_audit&.entry_contract == 'host_call_json_env',
        'callable_semantic_sources_bound'=>@callable_instruction_scope_enabled == true,
        'native_producer_contracts_bound'=>native_producer_contracts_bound? == true,
        'runtime_resource_tree_and_source_profile_bound'=>source_loader_boundary_certified?,
        'active_emitter_chains_bound'=>emitter_profile['supported'] == true,
        'hash_runtime_sources_bound'=>FreshArrayHashcatNameFlow.valid_source_profile?(local_profile)
      }
      @fresh_array_hashcat_profile = {'supported'=>conditions.values.all? { |value| value == true },
        'conditions'=>conditions, 'local_source_profile'=>local_profile,
        'emitter_source_profile'=>emitter_profile,
        'selection_authorized'=>false, 'retention_authorized'=>false}
    rescue StandardError, SystemStackError => error
      @fresh_array_hashcat_profile = {'supported'=>false, 'conditions'=>{},
        'reason'=>"fresh Array HASHCAT profile refused: #{error.class}",
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end

    def preserve_fresh_symbol_array_across_hashcat!(state, record, instruction)
      kept = callback_array_kind_state(state, record, instruction)
      if fresh_array_hashcat_name_flow_profile['supported'] == true
        state.each do |register, fact|
          next unless fact.is_a?(ArrayNamePrefix) && [true,false].include?(fact.has_first)
          symbol_names = copy_immutable_symbol_selector_fact(fact.first_names)
          next unless symbol_names || fact.has_first==false
          proof = FreshArrayHashcatNameFlow.prove(record: record,
            instruction: instruction, register: register, token: fact.token,
            records: @records, snapshot: @snapshot,
            expanded_runtime_bound: @fact_effect_runtime_bound == true &&
              FactEffects.valid_source_profile?(@fact_effect_source_profile) &&
              fact_effect_runtime_bound?)
          next unless proof[:supported] == true && proof[:preserved_registers].include?(register)
          kept[register] = ArrayNamePrefix.new(token: fact.token, has_first: fact.has_first,
            first_names: symbol_names,second_present:fact.second_present,
            second_names:immutable_symbol_name_fact(fact.second_names),exact_length:fact.exact_length)
          names = symbol_names ? symbol_names.names.to_a.sort : []
          key = [record['id'], instruction['pc'], register, fact.token, names]
          @fresh_array_hashcat_event_keys ||= Set.new
          @fresh_array_hashcat_events ||= []
          if @fresh_array_hashcat_event_keys.add?(key)
            @fresh_array_hashcat_events << {'site'=>site(record, instruction),
              'register'=>register, 'producer_pc'=>proof[:producer_pc],
              'symbol_names'=>names,
              'proof'=>'fresh local Array; no escape corridor; HASHCAT inputs exclude its aliases',
              'callback_effects_and_exceptions_retained'=>true,
              'selection_authorized'=>false, 'retention_authorized'=>false}
          end
        end
      end
      # Contents require the fresh-prefix proof; other proved Array slots
      # retain only physical kind. Callback roots and effects are unchanged.
      state.replace(kept)
    end

    def callback_array_kind_state(state, record, instruction)
      profile = fresh_array_hashcat_name_flow_profile
      return {} unless profile['supported'] == true && @fact_effect_runtime_bound == true &&
        FactEffects.valid_source_profile?(@fact_effect_source_profile) && fact_effect_runtime_bound?
      kept = {}
      state.each do |register, fact|
        next unless array_fact?(fact)
        aliases = state.filter_map do |slot, other|
          slot if array_fact?(other) && other.token == fact.token
        end
        proof = FreshArrayHashcatNameFlow.prove_callback_array_kind(record: record,
          instruction: instruction, register: register, candidate_registers: aliases,
          records: @records, snapshot: @snapshot, expanded_runtime_bound: true,
          source_profile: profile['local_source_profile'])
        next unless proof[:supported] == true && proof[:preserved_registers].include?(register)
        kept[register] = ArrayKindFact.new(token: fact.token)
        key = [record['id'], instruction['pc'], register, fact.token]
        @callback_array_kind_event_keys ||= Set.new
        @callback_array_kind_events ||= []
        if @callback_array_kind_event_keys.add?(key)
          @callback_array_kind_events << {'site'=>site(record, instruction),
            'register'=>register, 'fact_domain'=>'physical_array_kind',
            'contents_retained'=>false, 'normal_output_only'=>true,
            'callback_effects_and_exceptions_retained'=>true,
            'selection_authorized'=>false, 'retention_authorized'=>false}
        end
      end
      kept
    rescue StandardError
      {}
    end

    def fresh_array_hashcat_name_flow_summary
      {'version'=>FreshArrayHashcatNameFlow::VERSION,
        'profile'=>@fresh_array_hashcat_profile || {'supported'=>false, 'status'=>'NOT_USED'},
        'preserved_fact_count'=>(@fresh_array_hashcat_events || []).length,
        'events'=>@fresh_array_hashcat_events || [],
        'callback_array_kind_preserved_fact_count'=>(@callback_array_kind_events || []).length,
        'callback_array_kind_events'=>@callback_array_kind_events || [],
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end

    def write_name(state, register, value, immutable_symbol: false)
      state.delete(register)
      if value.is_a?(MethodEntryNameFlow::SymbolNameSet)
        immutable_symbol = true
        value = value.names
      end
      values = value.is_a?(String) ? [value] : value.is_a?(Set) ? value.to_a : []
      return if values.empty? || values.length > MAX_FINITE_NAMES ||
        !values.all? { |name| name.is_a?(String) && name.valid_encoding? }
      names = Set.new(values.sort.map { |name| name.dup.freeze }).freeze
      state[register] = if immutable_symbol
        MethodEntryNameFlow::SymbolNameSet.new(names: names).freeze
      else
        Set.new(names).freeze
      end
    end

    def name_fact?(value)
      value.is_a?(Set) || value.is_a?(MethodEntryNameFlow::SymbolNameSet) ||
        value.is_a?(ArrayNamePrefix) || value.is_a?(ArrayKindFact) ||
        value.equal?(NIL_NAME_FACT)
    end

    def duplicate_name_fact(value)
      case value
      when Set
        value.dup
      when MethodEntryNameFlow::SymbolNameSet
        MethodEntryNameFlow::SymbolNameSet.new(names: value.names.dup.freeze).freeze
      when ArrayNamePrefix
        ArrayNamePrefix.new(token: value.token, has_first: value.has_first,
          first_names: scalar_name_fact(value.first_names),
          second_present:value.second_present,second_names:immutable_symbol_name_fact(value.second_names),
          exact_length:value.exact_length)
      when ArrayKindFact
        ArrayKindFact.new(token: value.token)
      else
        NIL_NAME_FACT if value.equal?(NIL_NAME_FACT)
      end
    end

    def first_name_set(value)
      names = if value.is_a?(MethodEntryNameFlow::SymbolNameSet)
        value.names
      elsif value.is_a?(Set)
        value
      elsif value.is_a?(ArrayNamePrefix) && value.has_first == true
        name_values(value.first_names)
      end
      return names if names.is_a?(Set) && !names.empty?
      nil
    end

    # An element copied into a newly constructed Array is a scalar selector
    # only when that source register itself holds a finite String fact. If the
    # source register holds an ArrayNamePrefix, then the outer Array's element
    # is an Array object, not that nested Array's first String.
    def scalar_name_set(value)
      fact = scalar_name_fact(value)
      names = name_values(fact)
      fact if names.is_a?(Set) && !names.empty?
    end

    def scalar_name_fact(value)
      if value.is_a?(Set) && !value.empty?
        return value
      elsif value.is_a?(MethodEntryNameFlow::SymbolNameSet) &&
          value.names.is_a?(Set) && !value.names.empty?
        return value
      end
      nil
    end

    def name_values(value)
      return value.names if value.is_a?(MethodEntryNameFlow::SymbolNameSet)
      value if value.is_a?(Set)
    end

    def seed_method_entry_names!(state, record, instruction, context)
      seed_rbs_required_names!(state, record, instruction)
      return unless context.is_a?(Hash)
      seed_fixed_required_symbols!(state, record, instruction, context)
      seeded = MethodEntryNameFlow.seed(record: record,
        first_argument_names: context['names'],
        first_argument_present: context['present'], max_names: MAX_FINITE_NAMES)
      return unless seeded.is_a?(Hash)

      entry_spec=ClosureValues::PositionalEntry.decode(instruction['args'][0])
      separate_keywords=entry_spec[:keyword_rest]==1
      positional_only=context['keywords']=='none' || separate_keywords
      tail=ArgumentPrefixRelations.following(context)
      seeded.each do |register, fact|
        if fact.is_a?(MethodEntryNameFlow::RestPrefix)
          state[register] = ArrayNamePrefix.new(
            token: [:method_entry_rest, record['id'], instruction['pc'],
              first_argument_context_signature(context)].freeze,
            has_first: fact.has_first==false && !positional_only ? nil : fact.has_first,
            first_names: scalar_name_fact(fact.first_names),
            second_present:positional_only && tail ? tail['present'] : nil,
            second_names:positional_only && tail ? tail['names'] : nil,
            exact_length:positional_only && fact.has_first==false ? 0 :
              positional_only && fact.has_first==true && tail && tail['present']==false ? 1 : nil)
        elsif scalar_name_fact(fact)
          state[register] = duplicate_name_fact(fact)
        end
      end
      if ArgumentPrefixRelations.reviewed? && tail && (positional_only || tail['present']==true) &&
          entry_spec.values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest)==[1,0,1,0,0,0]
        state[2]=ArrayNamePrefix.new(token:[:method_entry_following,record['id'],first_argument_context_signature(context)].freeze,
          has_first:tail['present'],first_names:tail['names'],
          exact_length:tail['present']==false ? 0 : nil)
      end
    end

    def seed_fixed_required_symbols!(state, record, instruction, context)
      return unless @callable_instruction_scope_enabled == true &&
        record['instructions'].is_a?(Array) && record['instructions'].first.equal?(instruction)
      input = FixedRequiredSymbolFlow.input(record, context)
      return unless input
      rows = if @rbs_analysis_cache
        @rbs_analysis_cache.fetch(record: record, input: input) { FixedRequiredSymbolFlow.compute(input) }
      else
        FixedRequiredSymbolFlow.compute(input)
      end
      # Current caller evidence takes precedence over a wider declared union.
      # The usual child-write and callback barriers apply after this entry.
      state.merge!(FixedRequiredSymbolFlow.facts(rows))
    end

    def rbs_symbol_return_gate_current?(world_epoch)
      @callable_instruction_scope_enabled == true && strict_host_owner_gate_current? &&
        @fact_effect_runtime_bound == true && fact_effect_runtime_bound? &&
        source_loader_boundary_certified? && @receiver_dispatch_context&.metadata_complete? &&
        !@world_facts_invalidated && !@owner_refinement_disabled && world_epoch == @world_epoch
    rescue StandardError, SystemStackError
      false
    end

    # Only ordinary, argument-free implicit-self calls currently supply this
    # normal-edge fact. RBS bounds returned values, never callback effects.
    # Own Ruby presence excludes method_missing/native fallback; every Ruby
    # override candidate still needs its own supported return declaration.
    def rbs_symbol_return_sites_for(record, self_context, world_epoch:)
      return {} unless self_context.is_a?(ReceiverDispatchContext::Bound) &&
        self_context.kind == 'owner_ancestor' && @rbs_type_contracts
      selectors = (@rbs_symbol_return_selectors ||= @rbs_type_contracts.methods.keys.filter_map do |mapping|
        mapping.split('#', 2).last if @rbs_type_contracts.finite_return_symbols(mapping, zero_arguments: true)
      end.to_set.freeze)
      instructions = record.fetch('instructions', [])
      candidates = instructions.each_with_index.select do |ins, _index|
        args = ins['args']
        ins['op'] == 'SSEND0' && !ins.key?('core_fixed') && !ins.key?('core_operation') &&
          args.is_a?(Array) && args.length == 2 && args[0].is_a?(Integer) &&
          record['nregs'].is_a?(Integer) && args[0].between?(1, record['nregs'] - 1) &&
          args[1].is_a?(Integer) && args[1] >= 0 &&
          selectors.include?(record.fetch('symbols', [])[args[1]])
      end
      return {} if candidates.empty? || !rbs_symbol_return_gate_current?(world_epoch)
      owners = @receiver_dispatch_context.possible_lookup_owners(self_context)
      return {} unless owners.is_a?(Set)
      lookup = (@native_ruby_lookup_success ||= NativeRubyLookupSuccess.new(@snapshot))
      candidates.each_with_object({}) do |(ins, index), facts|
        selector = record['symbols'][ins['args'][1]]
        next unless lookup.excludes_miss?(selector: selector,
          hook_mapping: "#{self_context.anchor}#method_missing", source_bound: true, ordinary_lookup: true)
        rows = Array(@entries_by_selector[selector]).select do |row|
          @receiver_dispatch_context.mapping_owner_possible?(self_context, row['mapping'])
        end
        next if rows.empty? || rows.any? { |row| !valid_irep_id(row['target_irep']) }
        returns = rows.map { |row| @rbs_type_contracts.finite_return_symbols(row['mapping'], zero_arguments: true) }
        next unless returns.all?
        names = returns.flatten.uniq.sort
        next unless names.length.between?(1, MAX_FINITE_NAMES)
        facts[index] = names.freeze
        @rbs_symbol_return_event_keys ||= Set.new
        @rbs_symbol_return_events ||= []
        key = [record['id'], ins['pc'], self_context_signature(self_context), world_epoch]
        if @rbs_symbol_return_events.length < 4096 && @rbs_symbol_return_event_keys.add?(key)
          @rbs_symbol_return_events << {'site'=>site(record, ins), 'selector'=>selector,
            'receiver'=>self_context_manifest(self_context), 'world_epoch'=>world_epoch,
            'candidate_mappings'=>rows.map { |row| row['mapping'] }.uniq.sort,
            'symbol_names'=>names, 'normal_output_only'=>true,
            'callbacks_and_exceptions_retained'=>true, 'effects_proven'=>false,
            'selection_authorized'=>false, 'retention_authorized'=>false}
        end
      end
    rescue StandardError, SystemStackError
      {}
    end

    def rbs_block_return_sites_for(record, self_context, argument_context, block_presence, world_epoch:)
      work = @active_work_context
      return {} unless work && work['id'] == record['id'] && work['ordinary_method_entry'] == true &&
        self_context.is_a?(ReceiverDispatchContext::Bound) && @rbs_type_contracts &&
        @receiver_dispatch_context&.metadata_complete?
      owners = @receiver_dispatch_context.possible_lookup_owners(self_context)
      return {} unless owners.is_a?(Set)
      mappings = @entries.filter_map do |entry|
        entry['mapping'] if entry['target_irep'] == record['id'] && owners.include?(entry['mapping'].split('#', 2).first)
      end.uniq
      return {} unless mappings.one?
      first = record['instructions'].first
      return {} unless first && first['op'] == 'ENTER'
      spec = ClosureValues::PositionalEntry.decode(first['args'][0])
      sequence = PositionalSequence.from_context(argument_context)
      count = sequence&.length
      if count.nil? && spec.values_at(:optional, :rest, :post, :keywords, :keyword_rest).all?(&:zero?)
        count = spec[:required]
      end
      contract = @rbs_type_contracts.call_contract(mappings.first, positional_count: count,
        block_presence: block_presence, keywords: argument_context&.fetch('keywords', nil) || 'none')
      types = contract.block_types
      return {} unless types && types.all? do |fn|
        fn.required_positionals.empty? && fn.trailing_positionals.empty? && fn.required_keywords.empty?
      end
      names = contract.finite_block_returns(@rbs_type_contracts, scope: mappings.first.split('#', 2).first.split('::'))
      facts = RbsBlockBodyFlow.prove(record: record, names: names, runtime_bound: true)
      return {} if facts.empty?
      return {} unless rbs_symbol_return_gate_current?(world_epoch) &&
        call_frame_effect_gate['enabled'] == true && NativeOpcodeSymbolEffects.unpublished_frame?(@snapshot)
      # Include every captured subclass and object-specific singleton class.
      # Ancestors of Proc alone do not cover an arbitrary incoming block.
      proc_owners = @receiver_dispatch_context.possible_lookup_owners(
        @receiver_dispatch_context.for_mapping('Proc#call'))
      return {} unless @snapshot.dig('classes', 'Proc', 'builtin') == true &&
        native_method_value_operation?(proc_owners, 'call')
      unless facts.empty?
        @rbs_block_return_events ||= []
        @rbs_block_return_events << {'irep'=>record['id'], 'mapping'=>mappings.first,
          'symbol_names'=>names, 'pcs'=>facts.keys.map { |i| record['instructions'][i]['pc'] },
          'world_epoch'=>world_epoch, 'normal_output_only'=>true,
          'effects_proven'=>false, 'callbacks_and_exceptions_retained'=>true} if @rbs_block_return_events.length < 1024
      end
      facts
    rescue StandardError, SystemStackError
      {}
    end

    def seed_rbs_required_names!(state, record, instruction)
      # A saved child/closure must not borrow the contract of an unrelated
      # method mapping that happens to point at the same IREP.
      work = @active_work_context
      return unless record['instructions'].is_a?(Array) && record['instructions'].first.equal?(instruction) &&
        instruction['op'] == 'ENTER' && instruction['pc'] == 0 &&
        record['instructions'].count { |i| i['op'] == 'ENTER' } == 1
      return unless @callable_instruction_scope_enabled == true &&
        @rbs_type_contracts &&
        work.is_a?(Hash) && work['id'] == record['id'] &&
        work['self_context'].is_a?(ReceiverDispatchContext::Bound) &&
        @receiver_dispatch_context&.metadata_complete?
      spec = ClosureValues::PositionalEntry.decode(instruction['args'][0])
      return unless spec.values_at(:optional,:rest,:post,:keywords,:keyword_rest,:no_block).all?(&:zero?)
      count = spec[:required]
      last = count + spec[:block]
      return unless count.positive? && record['nlocals'].is_a?(Integer) && record['nregs'].is_a?(Integer) &&
        last < record['nlocals'] && last < record['nregs']
      owners = @receiver_dispatch_context.possible_lookup_owners(work['self_context'])
      return unless owners.is_a?(Set)
      mappings = @entries.filter_map do |entry|
        next unless entry['target_irep'] == record['id'] && entry['mapping'].is_a?(String)
        entry['mapping'] if owners.include?(entry['mapping'].split('#',2).first)
      end.uniq
      return unless mappings.one?
      facts = @rbs_type_contracts.finite_required_symbols(mappings.first, required_count: count)
      facts.each do |index, names|
        register = index + 1
        declared = MethodEntryNameFlow::SymbolNameSet.new(names: names.to_set.freeze).freeze
        # A known caller value must not be silently replaced by an incompatible
        # declaration. Keep that observed value; unknown slots use the type.
        state[register] = declared unless state.key?(register)
      end
      @rbs_required_name_events ||= []
      if !facts.empty? && @rbs_required_name_events.length < 1024
        @rbs_required_name_events << {'irep'=>record['id'],'mapping'=>mappings.first,
          'required_count'=>count,'symbols_by_index'=>facts,
          'sources'=>@rbs_type_contracts.sources,'scope'=>'trusted RBS input types; no effects or deletion authority'}
      end
    end

    # A Ruby callback can only mutate a local heap object after that object is
    # exposed through self/arguments/block captures. Keep independent fresh
    # local Arrays across unrelated calls, but invalidate all facts at frames
    # that can manufacture a closure over their own locals. Calls kill the
    # passed values and their tracked aliases before the result register is
    # reused.
    def callback_name_barrier!(state, record, instruction)
      unless record.fetch('children', []).empty?
        preserve_stable_child_facts!(state, record)
        destination = instruction.fetch('args', [])[0]
        state.delete(destination) if destination.is_a?(Integer)
        return
      end
      op = instruction['op']
      args = instruction.fetch('args', [])
      destination = args[0]
      return state.clear unless destination.is_a?(Integer)
      exposed = []
      exposed << destination unless %w[SSEND SSEND0 SSENDB].include?(op)
      count = %w[SEND SENDB SSEND SSENDB].include?(op) ? args[2] :
        (op == 'BLKCALL' ? args[1] : 0)
      unless count.is_a?(Integer) && count >= 0
        state.clear
        return
      end
      if count == 15
        upper = record['nregs']
        unless upper.is_a?(Integer) && upper > destination
          state.clear
          return
        end
        exposed.concat(((destination + 1)...upper).to_a)
      else
        exposed.concat(((destination + 1)..(destination + count)).to_a) if count.positive?
      end
      # The block argument can run arbitrary code. For this dispatch-only
      # analysis, its exact register is not needed: any nested child means the
      # current activation may have escaped through a closure, handled above.
      exposed.uniq.each { |register| invalidate_name_aliases!(state, register) }
      state.delete(destination)
      state
    rescue StandardError
      state.clear
    end

    def preserve_stable_child_facts!(state, record)
      state.delete_if do |register, fact|
        next true unless symbol_register_stable_across_child_calls?(record, register)
        if fact.is_a?(ArrayNamePrefix)
          state[register] = ArrayKindFact.new(token: fact.token)
          false
        elsif fact.is_a?(ArrayKindFact) || fact.is_a?(MethodEntryNameFlow::SymbolNameSet)
          false
        else
          true
        end
      end
      state
    end

    def symbol_register_stable_across_child_calls?(record, register)
      return false unless @setupvar_targets_complete == true && register.is_a?(Integer)
      target = [record['id'], register]
      @setupvar_targets.none? { |candidate, _writer, _pc| candidate == target }
    rescue StandardError
      false
    end

    def invalidate_name_aliases!(state, register)
      fact = state.delete(register)
      if fact.is_a?(ArrayNamePrefix) || fact.is_a?(ArrayKindFact)
        token = fact.token
        if token
          state.keys.each do |candidate|
            other = state[candidate]
            next unless (other.is_a?(ArrayNamePrefix) || other.is_a?(ArrayKindFact)) && other.token == token
            state[candidate] = ArrayKindFact.new(token: token)
          end
        end
        state[register] = ArrayKindFact.new(token: token)
        return
      end
      names = case fact
              when Set then fact
              end
      return if fact.is_a?(MethodEntryNameFlow::SymbolNameSet)
      return unless names.is_a?(Set) && !names.empty?
      state.delete_if do |_candidate, other|
        (other.is_a?(Set) && !(other & names).empty?) ||
          (other.is_a?(ArrayNamePrefix) && name_values(other.first_names).is_a?(Set) &&
            !(name_values(other.first_names) & names).empty?)
      end
    end

    def downgrade_array_contents!(state)
      state.each do |register, fact|
        next unless fact.is_a?(ArrayNamePrefix)
        state[register] = ArrayKindFact.new(token: fact.token)
      end
    end

    def exact_array_register?(state, register)
      state.is_a?(Hash) && (state[register].is_a?(ArrayNamePrefix) || state[register].is_a?(ArrayKindFact))
    end

    def rest_argument_register(record, args)
      return nil unless args.is_a?(Array) && args.length == 1
      aspec = args[0]
      return nil unless aspec.is_a?(Integer) && aspec.between?(0, 0x00ff_ffff)
      required = (aspec >> 18) & 31
      optional = (aspec >> 13) & 31
      rest = (aspec >> 12) & 1
      return nil unless rest == 1
      register = required + optional + 1
      nregs = record['nregs']
      nlocals = record['nlocals']
      return nil unless nregs.is_a?(Integer) && nlocals.is_a?(Integer) &&
        register.positive? && register < nregs && register < nlocals
      register
    rescue StandardError
      nil
    end

    # ARYCAT first calls vm_splat on the right operand. For an Array this is
    # a direct copy; for any other non-nil value vm_splat can dispatch to
    # user-defined #to_a, which may mutate captured local aliases. A nil left
    # operand allocates an exact empty Array before vm_array_add; an exact
    # empty Array prefix has the same copy behavior. Preserve first-element
    # facts only through those source-defined Array paths.
    def array_concat_name_prefix!(state, destination, record, instruction, name_context)
      prefix = state[destination]
      right = destination.is_a?(Integer) ? state[destination + 1] : nil
      token = [record['id'], instruction['pc'], name_context_signature(name_context), :arycat].freeze
      if prefix.equal?(NIL_NAME_FACT) && array_fact?(right)
        state[destination] = concat_empty_array_prefix(right, token)
        return
      end
      unless array_fact?(prefix) && array_fact?(right)
        state.clear
        return
      end
      # vm_array_add allocates a new Array and copies the left elements, so
      # only the destination gets a fresh identity. Other registers remain
      # aliases of the unchanged old Array.
      if prefix.is_a?(ArrayNamePrefix) && prefix.has_first == true
        state[destination] = ArrayNamePrefix.new(
          token: token, has_first: true,
          first_names: scalar_name_fact(prefix.first_names),
          second_present:prefix.exact_length==1 ? (right.is_a?(ArrayNamePrefix) ? right.has_first : nil) : prefix.second_present,
          second_names:prefix.exact_length==1 ? (right.is_a?(ArrayNamePrefix) ? immutable_symbol_name_fact(right.first_names) : nil) : immutable_symbol_name_fact(prefix.second_names),
          exact_length:prefix.exact_length.is_a?(Integer) && right.is_a?(ArrayNamePrefix) && right.exact_length.is_a?(Integer) ? prefix.exact_length+right.exact_length : nil)
      elsif prefix.is_a?(ArrayNamePrefix) && prefix.has_first == false
        state[destination] = concat_empty_array_prefix(right, token)
      else
        state[destination] = ArrayKindFact.new(token: token)
      end
    end

    def concat_empty_array_prefix(right, token)
      if right.is_a?(ArrayNamePrefix)
        ArrayNamePrefix.new(token: token, has_first: right.has_first,
          first_names: right.has_first == true ? scalar_name_fact(right.first_names) : nil,
          second_present:right.second_present,second_names:immutable_symbol_name_fact(right.second_names),exact_length:right.exact_length)
      else
        ArrayKindFact.new(token: token)
      end
    end

    def array_fact?(value)
      value.is_a?(ArrayNamePrefix) || value.is_a?(ArrayKindFact)
    end

    # The source-bound SuperCallLowering rewrites local-level ARGARY to a fresh
    # Array of the method's current required/rest formals before splatted
    # SUPER. Track only the method_missing layouts that lowering supports: one
    # required name, optional rest, and no post or keyword fields. Other
    # layouts (including the high-bit original-argv mode) stay a definite
    # Array but lose their first-element fact.
    def argary_name_prefix!(state, args, record, instruction, name_context)
      destination = args[0]
      pack = args[1]
      unless destination.is_a?(Integer) && pack.is_a?(Integer) &&
          pack.between?(0, 0xffff_ffff)
        state.delete(destination) if destination.is_a?(Integer)
        return
      end
      first = (pack >> 11) & 63
      rest = (pack >> 10) & 1
      post = (pack >> 5) & 31
      keywords = (pack >> 4) & 1
      level = pack & 15
      supported = level.zero? && (pack & (1 << 30)).zero? &&
        [0, 1].include?(first) && rest <= 1 && post.zero? && keywords.zero?
      token = [record['id'], instruction['pc'], name_context_signature(name_context), :argary].freeze
      unless supported
        state[destination] = ArrayKindFact.new(token: token)
        return
      end

      if first == 1
        names = immutable_symbol_name_fact(state[1])
        state[destination] = ArrayNamePrefix.new(token: token,
          has_first: true, first_names: names,
          second_present:rest==0 ? false : state[2].is_a?(ArrayNamePrefix) ? state[2].has_first : nil,
          second_names:rest==1 && state[2].is_a?(ArrayNamePrefix) ? immutable_symbol_name_fact(state[2].first_names) : nil,
          exact_length:rest==0 ? 1 : state[2].is_a?(ArrayNamePrefix) && state[2].exact_length.is_a?(Integer) ? 1+state[2].exact_length : nil)
      elsif rest == 1
        rest_fact = state[1]
        if rest_fact.is_a?(ArrayNamePrefix)
          state[destination] = ArrayNamePrefix.new(token: token,
            has_first: rest_fact.has_first,
            first_names: rest_fact.has_first == true ?
              immutable_symbol_name_fact(rest_fact.first_names) : nil,
            second_present:rest_fact.second_present,second_names:immutable_symbol_name_fact(rest_fact.second_names),exact_length:rest_fact.exact_length)
        else
          state[destination] = ArrayKindFact.new(token: token)
        end
      else
        state[destination] = ArrayNamePrefix.new(token: token,
          has_first: false, first_names: nil,second_present:false,exact_length:0)
      end
    rescue StandardError
      state.delete(args[0]) if args.is_a?(Array) && args[0].is_a?(Integer)
    end

    def merge_name_states(previous, incoming)
      return incoming.transform_values { |value| duplicate_name_fact(value) } unless previous
      merged = {}
      (previous.keys & incoming.keys).each do |register|
        before = previous[register]
        after = incoming[register]
        if scalar_name_fact(before) && scalar_name_fact(after)
          fact = merge_scalar_name_facts(before, after)
          merged[register] = fact if fact
        elsif before.equal?(NIL_NAME_FACT) && after.equal?(NIL_NAME_FACT)
          merged[register] = NIL_NAME_FACT
        elsif before.is_a?(ArrayNamePrefix) && after.is_a?(ArrayNamePrefix)
          has_first = if before.has_first == after.has_first
            before.has_first
          else
            nil
          end
          first_names = if before.has_first == true && after.has_first == true &&
              scalar_name_fact(before.first_names) && scalar_name_fact(after.first_names)
            merge_scalar_name_facts(before.first_names, after.first_names)
          end
          merged[register] = ArrayNamePrefix.new(
            token: before.token == after.token ? before.token : nil,
            has_first: has_first, first_names: first_names,
            second_present:before.second_present==after.second_present ? before.second_present : nil,
            second_names:before.second_present==true && after.second_present==true ?
              merge_scalar_name_facts(before.second_names,after.second_names) : nil,
            exact_length:before.exact_length==after.exact_length ? before.exact_length : nil)
        elsif array_fact?(before) && array_fact?(after)
          token = before.token == after.token ? before.token : nil
          merged[register] = ArrayKindFact.new(token: token)
        end
      end
      merged
    end

    def merge_scalar_name_facts(before, after)
      before_names = name_values(before)
      after_names = name_values(after)
      return nil unless before_names.is_a?(Set) && after_names.is_a?(Set)
      names = before_names | after_names
      return nil if names.empty? || names.length > MAX_FINITE_NAMES
      frozen_names = Set.new(names.to_a.sort.map { |name| name.dup.freeze }).freeze
      if before.is_a?(MethodEntryNameFlow::SymbolNameSet) &&
          after.is_a?(MethodEntryNameFlow::SymbolNameSet)
        MethodEntryNameFlow::SymbolNameSet.new(names: frozen_names).freeze
      else
        frozen_names
      end
    end

    def successors(record, index, by_pc)
      instructions = record.fetch('instructions')
      instruction = instructions.fetch(index)
      op = instruction.fetch('op')
      args = instruction.fetch('args', [])
      return [] if TERMINATORS.include?(op)
      next_index = index + 1 < instructions.length ? [index + 1] : []
      if op == 'ENTER'
        optional = ClosureValues::PositionalEntry.decode(args.fetch(0)).fetch(:optional)
        return next_index if optional.zero?
        table = instructions[(index + 1)..(index + optional + 1)]
        raise ArgumentError, 'malformed ENTER optional jump table' unless
          table && table.length == optional + 1 && table.all? { |row| row['op'] == 'JMP' }
        return (1..(optional + 1)).map { |count| index + count }
      end
      next_pc = instructions[index + 1]&.fetch('pc') || record.fetch('ilen', 0)
      fallthrough = next_index
      return fallthrough unless BRANCHES.include?(op)
      raw = %w[JMP JMPUW].include?(op) ? args[0] : args[1]
      target_index = by_pc[next_pc + (raw >= 32_768 ? raw - 65_536 : raw)]
      raise ArgumentError, 'branch target is not an instruction boundary' unless target_index
      target = target_index >= instructions.length ? [] : [target_index]
      return target if %w[JMP JMPUW].include?(op)
      (target + fallthrough).uniq
    end

    def supported_opcode?(op)
      Chiburu::OPCODES.any? { |name, _| name == op } || %w[CORECALL CORESELF FIXEDCALL FIXEDSELF FIXEDCALLB FIXEDSELFB].include?(op)
    end

    def widen(irep_id, instruction, reason, category: 'unknown_frontier', causal_root: nil)
      event = {'site'=>instruction ? {'irep'=>irep_id,'pc'=>instruction['pc'],'op'=>instruction['op']} : {'irep'=>irep_id},
        'category'=>category,'reason'=>reason}
      if @active_work_context && @active_work_context['id'] == irep_id
        work = @active_work_context
        event['observed_entry_context'] = {
          'captured_name_context'=>name_context_manifest(work['name_context']),
          'first_argument_context'=>first_argument_context_manifest(work['first_argument_context']),
          'block_presence_context'=>work['block_presence_context'] || 'TOP',
          'self_context'=>self_context_manifest(work['self_context']),
          'world_epoch'=>work['world_epoch'],
          'incoming_edge'=>work['incoming_edge'],
          'diagnostic_scope'=>'one actual queued context and its incoming edge; not a complete causal path'}
      end
      event['causal_root'] = causal_root if causal_root
      unless @widen_keys.include?([event['site'], category, reason])
        @widen_events << event
        @widen_keys << [event['site'], category, reason]
      end
      path = causal_root ? [causal_root] : root_path(irep_id)
      @first_widen ||= event.merge('root_path'=>path)
      unless NATIVE_WIDEN_CATEGORIES.include?(category)
        @first_non_native_widen ||= event.merge('root_path'=>path)
      end
      if category == 'dynamic_selector'
        @first_dynamic_widen ||= event.merge('root_path'=>path)
      end
      if category == 'world_mutation'
        disable_owner_refinement!(irep_id: irep_id, instruction: instruction,
          reason: reason)
        # Runtime method/constant mutation can invalidate captured owner and
        # ClassRef facts. The first such edge bumps the world epoch and replays
        # all previously processed bodies with TOP self. The full-catalog
        # fallback below adds mapped bodies that were not reached yet.
      end
      unless @catalog_mappings_retained
        @entries.each do |row|
          id = valid_irep_id(row['target_irep'])
          @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], row['target_irep']],
            'selector'=>row['mapping'].split('#', 2).last,'site'=>event['site'],
            'reason'=>"full-catalog widening: #{reason}"}
          name_context = method_mapping_name_context(row)
          enqueue(id, irep_id, "full-catalog widening: #{reason}", site: event['site'],
            name_context: name_context,
            self_context: @owner_refinement_disabled ? nil :
              @receiver_dispatch_context.for_mapping(row['mapping'])) if id
        end
        @catalog_mappings_retained = true
      end
    end

    def record_fact_invalidation_receipt(domain, record:, instruction:, reason:, lifecycle_context: nil)
      @fact_invalidation_receipts ||= []
      work = @active_work_context
      @fact_invalidation_receipts << {'domain'=>domain,
        'site'=>record && instruction ? site(record, instruction) : {'irep'=>record && record['id']},
        'reason'=>reason, 'incoming_edge'=>work && work['incoming_edge'],
        'root_path'=>root_path(record && record['id']),
        'entry_first_argument_context'=>first_argument_context_manifest(work && work['first_argument_context']),
        'entry_self_context'=>self_context_manifest(work && work['self_context']),
        'entry_block_presence_context'=>work && work['block_presence_context'],
        'queued_world_epoch'=>work && work['world_epoch'],
        'lifecycle_context'=>lifecycle_context,
        'world_epoch_before'=>@world_epoch,
        'constant_facts_invalidated_before'=>@constant_facts_invalidated == true,
        'world_facts_invalidated_before'=>@world_facts_invalidated == true,
        'self_class_result_disabled'=>@self_class_result_disabled == true,
        'selection_authorized'=>false,'retention_authorized'=>false}
    end

    def disable_owner_refinement!(irep_id: nil, instruction: nil, reason: 'reachable method-world mutation', lifecycle_context: nil)
      unless @owner_refinement_disabled && @world_facts_invalidated
        record_fact_invalidation_receipt('owner_and_method_world', record: irep_id && {'id'=>irep_id}, instruction: instruction, reason: reason, lifecycle_context: lifecycle_context)
      end
      @constant_facts_invalidated = true
      owner_changed = !@owner_refinement_disabled
      @owner_refinement_disabled = true
      if !@world_facts_invalidated
        @world_facts_invalidated = true
        @world_epoch += 1
        # ALIAS and UNDEF keep their finite selector dependencies; invalidating
        # these facts alone never requests the full catalog. Replaying every
        # processed context under the new epoch restores dispatches and direct
        # constructor sites seen before the invalidation.
        cause_site = instruction ? site({'id'=>irep_id}, instruction) : {'irep'=>irep_id}
        @processed_work_contexts.each do |work|
          enqueue(work['id'], irep_id,
            "world fact invalidation TOP replay: #{reason}", site: cause_site,
            name_context: work['name_context'], self_context: nil,
            first_argument_context: work['first_argument_context'],
            block_presence_context: work['block_presence_context'],
            ordinary_method_entry:work['ordinary_method_entry'],lexical_super_names: work['lexical_super_names'],
            world_epoch: @world_epoch)
        end
      end
      replay_native_failed_lookup_exclusions(reason)
      # Root-edge filtering has no caller IREP to redispatch during the body
      # replay above. Restore its TOP obligation explicitly when lookup/world
      # assumptions cease to hold.
      if @native_callback_receivers && @native_callback_receivers['enabled'] &&
          !@native_callback_root_replayed
        @native_callback_root_replayed = true
        add_native_selector_root('call', callback_site: {'role'=>'world_invalidation_top_replay'})
      end
      owner_changed || @world_facts_invalidated
    end

    def work_context_key(id, name_context, self_context, world_epoch, first_argument_context = nil,
                         block_presence_context = nil, lexical_super_names = nil, ordinary_method_entry = false)
      key=[id, name_context_signature(name_context), self_context_signature(self_context),
        first_argument_context_signature(first_argument_context), block_presence_context, world_epoch, lexical_super_names]
      ordinary_method_entry == true ? key+['ordinary_method_entry'] : key
    end

    def enqueue_method_entry(id, parent, reason, **options)
      enqueue(id,parent,reason,**options,ordinary_method_entry:true,lexical_super_names:lexical_super_mapping_names(id))
    end

    def enqueue(id, parent, reason, site: nil, root: false, name_context: nil, self_context: nil,
                first_argument_context: nil, block_presence_context: nil, world_epoch: @world_epoch, lexical_super_names: nil, ordinary_method_entry: false)
      id = valid_irep_id(id)
      return unless id
      block_presence_context = nil unless %w[known_nil known_non_nil].include?(block_presence_context)
      lexical_super_names = LexicalSuperContext.normalize(lexical_super_names)
      ordinary_method_entry = ordinary_method_entry == true
      union_group = nil
      if ReceiverArgumentContextUnion.reviewed? && !@shared_context_ireps.include?(id)
        observed = @observed_entry_contexts[id]
        observed << work_context_key(id, name_context, self_context, world_epoch,
          first_argument_context, block_presence_context, lexical_super_names,ordinary_method_entry)
        if observed.length >= ReceiverArgumentContextUnion.declaration.fetch('observed_context_threshold')
          @shared_context_ireps << id
          @receiver_argument_union_stats['activated_by_observed_contexts'] += 1
          @observed_entry_contexts.delete(id)
        end
      end
      if @shared_context_ireps.include?(id)
        union_group = [id, name_context_signature(name_context),
          ReceiverArgumentContextUnion.partition(first_argument_context), block_presence_context, world_epoch, lexical_super_names,ordinary_method_entry,
          self_context.is_a?(ReceiverDispatchContext::Bound) ? self_context.instance_type&.to_h : nil]
        # Refine the existing may-call partition for the new value-local
        # generic environment. Unknown native roots stay independently live;
        # joining them into every typed value would erase all substitutions.
        base_group = union_group
        bucket = 0
        loop do
          union_group = base_group + [bucket]
          previous = @receiver_argument_groups[union_group]
          break if previous.nil? || ReceiverArgumentContextUnion.compatible?(previous[:argument], first_argument_context)
          bucket += 1
        end
        previous = @receiver_argument_groups[union_group]
        if previous
          self_context = @receiver_dispatch_context.union(previous[:self], self_context)
          first_argument_context = ReceiverArgumentContextUnion.join_argument(previous[:argument], first_argument_context)
          @receiver_argument_union_stats['joined_inputs'] += 1
        end
      end
      context_key = work_context_key(id, name_context, self_context, world_epoch,
        first_argument_context, block_presence_context, lexical_super_names,ordinary_method_entry)
      if union_group
        @receiver_argument_groups[union_group] = {key: context_key, self: self_context,
          argument: duplicate_first_argument_context(first_argument_context)}
      end
      unless @edge_parent.key?(id)
        @edge_parent[id] = {'parent_irep'=>root ? nil : parent,'reason'=>reason,'site'=>site,
          'captured_name_context'=>name_context_manifest(name_context),
          'first_argument_context'=>first_argument_context_manifest(first_argument_context),
          'self_context'=>self_context_manifest(self_context)}
      end
      if !@processed_contexts.include?(context_key) && @queued.add?(context_key)
        @queue << {'id'=>id,'name_context'=>name_context,'self_context'=>self_context,
          'union_group'=>union_group,
          'first_argument_context'=>duplicate_first_argument_context(first_argument_context),
          'world_epoch'=>world_epoch, 'block_presence_context'=>block_presence_context,
          'lexical_super_names'=>lexical_super_names,'ordinary_method_entry'=>ordinary_method_entry,
          'incoming_edge'=>{'parent_irep'=>root ? nil : parent, 'reason'=>reason, 'site'=>site}}
      end
    end

    def root_path(id)
      return [] unless id
      path = []
      seen = Set.new
      current = id
      while current && !seen.include?(current)
        seen << current
        edge = @edge_parent[current]
        path << {'irep'=>current,'reason'=>edge ? edge['reason'] : 'execution root',
          'site'=>edge && edge['site'],
          'captured_name_context'=>edge && edge['captured_name_context'],
          'first_argument_context'=>edge && edge['first_argument_context'],
          'self_context'=>edge && edge['self_context']}
        current = edge && edge['parent_irep']
      end
      path.reverse
    end

    def site(record, instruction)
      {'irep'=>record['id'],'pc'=>instruction['pc'],'op'=>instruction['op']}
    end

    def callback_coverage_authorized?
      # NativeRuntimeEdgeAudit is a selector-retention census only. It never
      # authorizes compiler selection or callback-body deletion.
      native_producer_contracts_bound?
    end

    def ruby_reentry_contract_summary
      counts = @ruby_reentry_events.each_with_object(Hash.new(0)) do |event, result|
        result[event['state']] += 1
      end
      operations = @ruby_reentry_events.each_with_object(Hash.new { |hash, key| hash[key] = Hash.new(0) }) do |event, result|
        result[event['operation'] || '<unknown>'][event['state']] += 1
      end
      {'source_authority_available'=>!@ruby_reentry_authority.nil?,
        'site_count'=>@ruby_reentry_events.length,
        'state_counts'=>counts,
        'operation_state_counts'=>operations.transform_values(&:to_h),
        'conformance_verified'=>false,
        'selection_authorized'=>false,
        'callback_body_effects'=>'ordinary selector analysis',
        'semantics'=>'Ruby reentry boundaries only; no exception, heap, world, control, or purity claim',
        'sites'=>@ruby_reentry_events}
    end

    def native_reentry_coverage_authorized?
      native_producer_contracts_bound? && native_producer_closure_summary['complete'] &&
        native_root_obligation_status({})['complete']
    end

    def closure_blockers
      blockers = @widen_events.map { |event| event['reason'] }.uniq
      blockers << 'native callback source-callsite inventory is not complete' unless callback_coverage_authorized?
      blockers << 'native runtime re-entry inventory is not complete' unless native_reentry_coverage_authorized?
      blockers
    end

    def callback_coverage_summary
      audit = @runtime_edge_audit
      {'source_bound'=>@runtime_edge_audit_validation['validated_for_compiler_context'] == true,
        'native_edge_coverage_complete'=>audit ? audit.coverage_complete? : false,
        'complete'=>callback_coverage_authorized?,
        'selection_authorized'=>false,
        'reason'=>audit ? 'source-bound native selector may-call coverage; no type or effect claim' : @runtime_edge_audit_validation['reason']}
    end

    def runtime_edge_inventory_summary
      audit = @runtime_edge_audit
      return {'present'=>@runtime_edge_audit_input_present,'source_bound'=>false,
        'validated_for_compiler_context'=>false,'complete'=>false,
        'reason'=>@runtime_edge_audit_validation['reason']} unless audit
      report = audit.report
      {'present'=>true,'source_bound'=>true,'validated_for_compiler_context'=>true,
        'coverage_complete'=>audit.coverage_complete?,
        'full_mapping_retention_required'=>audit.full_mapping_retention_required?,
        'native_edge_count'=>report.fetch('native_edges', []).length,
        'indirect_edge_count'=>report.fetch('native_indirect_edges', []).length,
        'finite_selector_count'=>report.dig('selector_supersets','finite_names')&.length,
        'selection_authorized'=>false,'retention_authorized'=>false,
        'reason'=>'validated in-process NativeRuntimeEdgeAudit Result; candidate-only may-call input'}
    end

    # Retain every selector any reachable descriptor producer may encode,
    # regardless of which consumer eventually receives it. This closes the
    # selector domain without asserting a receiver type or activation proof.
    def native_producer_contracts_bound?
      return @native_producer_contracts_bound unless @native_producer_contracts_bound.nil?
      @native_producer_contracts_bound = !!(@runtime_edge_audit && @callable_instruction_scope_enabled &&
        @runtime_edge_audit.respond_to?(:producer_retention_contracts_bound?) &&
        @runtime_edge_audit.producer_retention_contracts_bound?(
          generator: @compiler_context, snapshot: @snapshot,
          emitted_wat: @runtime_edge_audit.emitted_wat))
    end

    def initialize_native_producer_closure
      @native_method_metadata_use = NativeMethodMetadataUse.new(@snapshot)
      @native_method_metadata_events = []
      @saved_native_method_gate = SavedNativeMethodDispatch.assess(
        audit:@runtime_edge_audit,compiler_context:@compiler_context,snapshot:@snapshot)
      @native_producer_receiver_events = []
      @native_producer_families = %w[symbol_to_proc_callback enumerator_method_dispatch
        object_send_api_dispatch active_method_super_dispatch method_descriptor_call_dispatch].to_h do |id|
        [id, {'retained_selectors'=>Set.new, 'producers'=>[], 'unresolved'=>[]}]
      end
      @snapshot.fetch('objects', []).each do |object|
        case object['kind']
        when 'NativeProc'
          if object['method'] == 'symbol_send'
            name = @symbol_names[object.dig('receiver', 'symbol')]
            native_producer_fact('symbol_to_proc_callback', name && Set[name],
              {'object_id'=>object['id']}, 'saved Symbol NativeProc')
          elsif object['method'] != '[]' || object['opcode'] != 'GETIDX'
            native_producer_fact('symbol_to_proc_callback', nil, {'object_id'=>object['id']}, 'unknown saved NativeProc')
          end
        when 'Enumerator'
          name = object['method']
          native_producer_fact('enumerator_method_dispatch', selector_name?(name) && Set[name],
            {'object_id'=>object['id']}, 'saved Enumerator')
        end
        descriptor = object['method_value']
        next unless descriptor.is_a?(Hash)
        names = [descriptor['native_target'], descriptor['selector'], descriptor['original_name']].compact
        if valid_irep_id(descriptor['irep']) && names.empty?
          next # Direct IREP descriptors are separately rooted.
        end
        native_producer_fact('method_descriptor_call_dispatch',
          !names.empty? && names.all? { |name| selector_name?(name) } ? names.to_set : nil,
          {'object_id'=>object['id']}, 'saved Method descriptor')
        if @saved_native_method_gate['enabled'] == true && SavedNativeMethodDispatch.native_only?(object)
          @native_producer_families['method_descriptor_call_dispatch']['producers'].last['dispatch_mode']='native_only'
        end
      end
    end

    def native_producer_fact(family, names, source, reason)
      row = @native_producer_families.fetch(family)
      row['producers'] << {'source'=>source, 'reason'=>reason,
        'selectors'=>names.is_a?(Set) ? names.to_a.sort : nil}
      if names.is_a?(Set) && !names.empty? && names.all? { |name| selector_name?(name) }
        row['retained_selectors'].merge(names)
      else
        row['unresolved'] << {'source'=>source, 'reason'=>reason}
      end
    end

    def native_alias_producer_origins(selector, record: nil, instruction: nil,
        receiver_fact: nil, first_argument_fact: nil, argument_count: nil, receiver_bound:nil)
      @snapshot.fetch('method_native_aliases', {}).each do |mapping, descriptor|
        next unless mapping.is_a?(String) && mapping.split('#', 2).last == selector
        if descriptor.is_a?(Hash) && selector_name?(descriptor['name'])
          native_origin_producer(descriptor['name'],receiver_bound:receiver_bound)
          activate_native_copy_callbacks(descriptor['name'],record,instruction,
            "reached native alias #{mapping}")
          if selector != descriptor['name'] && descriptor['name'] == 'new'
            activate_native_lifecycle_for_new(record, instruction,
              "reached native alias #{mapping} targets new",
              receiver_fact: receiver_fact, first_argument_fact: first_argument_fact,
              argument_count: argument_count, producer_kind: 'native_alias_to_new')
          elsif selector != descriptor['name'] && descriptor['name'] == 'exception'
            activate_native_exception_lifecycle(record, instruction,
              "reached native alias #{mapping} targets exception",
              producer_kind: 'native_alias_to_exception')
          end
          if NativeConstantMutationEffects::SELECTORS.include?(descriptor['name']) && constant_mutation_classification_enabled?
            record_constant_mutation(descriptor['name'], record: record, instruction: instruction,
              route: "native_alias:#{mapping}")
          elsif world_mutation_selector?(descriptor['name'])
            widen(record && record['id'], instruction,
              "reached native alias #{mapping} targets method-world mutator #{descriptor['name']}",
              category: 'world_mutation')
          elsif NativeEvalWrapperEffects.wrapper?(descriptor['name'])
            record_native_eval_wrapper_effect_event(descriptor['name'],
              site: record && instruction ? site(record, instruction) : nil,
              route: 'native_alias_origin', alias_mapping: mapping,
              dispatched_selector: selector)
          end
        else
          widen(record && record['id'], instruction,
            "reached native alias #{mapping} has an unknown mutation origin",
            category: 'world_mutation')
          @native_producer_families.each_key do |family|
            native_producer_fact(family, nil, {'mapping'=>mapping}, 'malformed reached native alias origin')
          end
        end
      end
    end

    def native_origin_producer(selector, receiver_bound:nil)
      activate_native_proc_composition(selector, receiver_bound:receiver_bound, reason:'native/descriptor selector producer')
      return unless @native_producer_families
      family = case selector
      when 'to_proc' then 'symbol_to_proc_callback'
      when 'to_enum', 'enum_for' then 'enumerator_method_dispatch'
      when *REFLECTION_NAMED then 'method_descriptor_call_dispatch'
      when *DYNAMIC_SENDS then 'object_send_api_dispatch'
      end
      native_producer_fact(family, nil, {'native_selector'=>selector},
        'native callback producer has no finite operand binding') if family
    end

    def record_native_producer(selector, record, instruction, state,
                               self_context: nil, world_epoch: @world_epoch)
      args = instruction.fetch('args', [])
      argc = dynamic_send_arity(instruction)
      receiver = args[0]
      family = nil
      names = nil
      case selector
      when 'to_proc'
        family = 'symbol_to_proc_callback'
        names = state && name_values(scalar_name_fact(state[receiver]))
      when 'to_enum', 'enum_for'
        family = 'enumerator_method_dispatch'
        names = argc.zero? ? Set['each'] : state && first_name_set(state[receiver + 1])
      when *REFLECTION_NAMED
        family = 'method_descriptor_call_dispatch'
        names = state && first_name_set(state[receiver + 1])
      when *DYNAMIC_SENDS
        family = 'object_send_api_dispatch'
        names = state && first_name_set(state[receiver + 1])
      end
      return unless family
      if DYNAMIC_SENDS.include?(selector) && empty_native_dynamic_invocation?(record,instruction,state)
        record_empty_native_send(record,instruction,selector)
        return
      end
      record_typed_forwarding_candidate(record, instruction, state) if DYNAMIC_SENDS.include?(selector)
      native_producer_fact(family, names, site(record, instruction), 'reachable API selector domain')
      return if family == 'method_descriptor_call_dispatch' &&
        retain_non_escaping_method_metadata(names, record, instruction, world_epoch: world_epoch)
      names&.each do |name|
        native_origin_producer(name) unless DYNAMIC_SENDS.include?(selector) && DYNAMIC_SENDS.include?(name) &&
          dynamic_target_first_argument_context(instruction,state)&.fetch('present',nil)==false && native_empty_send_gate['enabled']==true
        # The existing DSL says a native to_enum/enum_for descriptor stores
        # the producer receiver. Project that relation only for the eager
        # may-call contribution at this exact implicit-self instruction.
        # Catalog/saved-descriptor roots and later consumers remain intact.
        producer_receiver = if family == 'enumerator_method_dispatch'
          enumerator_self_producer_context(selector, record, instruction,
            self_context, world_epoch: world_epoch)
        end
        if DYNAMIC_SENDS.include?(selector)
          contribute_dynamic_target(name, record, instruction, state,
            reason: 'native descriptor producer selector superset',
            missing_reason: 'native descriptor/API producer selector may miss')
        else
          add_selector(name, record, instruction, 'native descriptor producer selector superset',
            receiver_context: producer_receiver, implicit_self: !producer_receiver.nil?)
          add_failed_selector_hook(name, record, instruction,
            'native descriptor/API producer selector may miss',
            receiver_context: producer_receiver, implicit_self: !producer_receiver.nil?)
        end
      end
    end

    def method_value_gate_current?(world_epoch)
      @callable_instruction_scope_enabled && strict_host_owner_gate_current? &&
        @saved_native_method_gate&.dig('enabled') == true && native_producer_contracts_bound? &&
        @fact_effect_runtime_bound == true && fact_effect_runtime_bound? && source_loader_boundary_certified? &&
        world_epoch==@world_epoch && !@world_facts_invalidated && !@constant_facts_invalidated &&
        !@owner_refinement_disabled && @receiver_dispatch_context.metadata_complete? &&
        NativeOpcodeSymbolEffects.unpublished_frame?(@snapshot)
    end

    def native_method_value_operation?(owners,selector)
      return false unless owners.is_a?(Set) && !owners.empty?
      %w[methods core_methods method_native_aliases].each do |field|
        table=@snapshot.fetch(field,{})
        return false unless table.is_a?(Hash)
        return false if table.keys.any? do |key|
          !key.is_a?(String) || (owners.include?(key.split('#',2)[0]) && key.split('#',2)[1]==selector)
        end
      end
      owners.all? do |owner|
        row=@snapshot.fetch('classes')[owner]
        row.is_a?(Hash) && %w[undefined_methods removed_native_methods].all? do |field|
          names=row.fetch(field,[]);names.is_a?(Array) && !names.include?(selector)
        end
      end
    rescue StandardError
      false
    end

    def method_value_flow_for(record,cfg,self_context,classref_sites,world_epoch:)
      return nil if AnalysisDemandSites.query(record,ops:MethodValueFlow::CALLS,selectors:MethodValueFlow::PRODUCERS).empty?
      return nil unless method_value_gate_current?(world_epoch)
      by_pc=record['instructions'].each_with_index.to_h { |r,i|[r['pc'],i] }
      by_pc[record['ilen']]=record['instructions'].length
      producer=lambda do |index,ins,state|
        a=ins['args'];api=record['symbols'][a[1]]
        next unless %w[SEND SSEND].include?(ins['op']) && a.length==3 && a[2]==1 && a[0]>=record['nlocals'] && a[0]>0 &&
          !ins.key?('core_operation') && !ins.key?('core_fixed')
        names=state && first_name_set(state[a[0]+1])
        next unless names.is_a?(Set) && !names.empty?
        classrefs=classref_sites.dig(ins['pc'],'receiver_fact')
        owners=if classrefs&.exact_classrefs?
          @classref_dispatch_context.possible_lookup_owners_for_static_send(classrefs,instruction:ins,
            strict_host_gate:true,semantic_pins_current:true,world_epoch_current:true,owner_refinement_enabled:true)
        elsif ins['op']=='SSEND' && self_context.is_a?(ReceiverDispatchContext::Bound)
          @snapshot['classes'].keys.select { |owner|@receiver_dispatch_context.mapping_owner_possible?(self_context,"#{owner}##{api}") }.to_set
        end
        next unless native_method_value_operation?(owners,api)
        next if api=='instance_method' && !classrefs&.exact_classrefs?
        rows=names.flat_map { |name|@entries_by_selector[name] || [] }.map { |row|row.dup.freeze }.freeze
        MethodValueFlow::Value.new(kind:api=='instance_method' ? :unbound : :method,
          names:names.to_a.sort.freeze,entries:rows,
          receiver:ins['op']=='SSEND' && api!='instance_method' ? self_context : nil,
          lookup_classrefs:classrefs&.classrefs).freeze
      end
      consumer=lambda do |klass,selector|
        @snapshot.dig('classes',klass,'builtin')==true &&
          native_method_value_operation?(@receiver_dispatch_context.send(:owner_closure,klass),selector)
      end
      result=MethodValueFlow.new(@snapshot).analyze(record:record,name_states:cfg[:states],runtime_bound:true,
        successors:->(at) { successors(record,at,by_pc) },producer:producer,native_consumer:consumer,self_bound:self_context)
      {irep:record['id'],result:result}
    rescue StandardError, SystemStackError
      nil
    end

    def contribute_method_value_invocations(record,instruction,block_presence,world_epoch:)
      return unless @active_method_value_flow && @active_method_value_flow[:irep]==record['id'] &&
        method_value_gate_current?(world_epoch)
      uses=@active_method_value_flow[:result].invocations[instruction['pc']] || []
      uses.each do |use|
        value=use[:value];arguments=use[:arguments]
        receiver_fact=@constructor_receiver_flow&.self_fact_for_context(use[:receiver])
        value.names.each do |name|
          entries=value.entries.select { |row|row['mapping'].split('#',2).last==name }
          add_selector(name,record,instruction,'captured Method implementation invoked with consumer arguments',
            captured_entries:entries,normal_receiver_bound:use[:receiver],first_argument_context:arguments,
            lifecycle_receiver_fact:receiver_fact,lifecycle_producer_kind:'captured_method_value',
            block_presence_context:dispatch_block_presence(record,instruction,block_presence,world_epoch:world_epoch))
          add_failed_selector_hook(name,record,instruction,'captured Method missing-proxy candidate',
            normal_receiver_bound:use[:receiver],original_arguments:arguments)
          add_native_callbacks(name,record,instruction)
          if DYNAMIC_SENDS.include?(name)
            selectors=arguments && name_values(arguments['names'])
            native_producer_fact('object_send_api_dispatch',selectors,site(record,instruction),
              'captured native send descriptor joined to consumer arguments')
            unless selectors.is_a?(Set) && !selectors.empty?
              widen(record['id'],instruction,'captured native send has an unknown selector operand',category:'dynamic_selector')
              next
            end
            following=ArgumentPrefixRelations.following(arguments)
            target=following && following.merge('keywords'=>arguments['keywords'],
              'following'=>ArgumentPrefixRelations.slot(nil,nil))
            selectors.each do |selected|
              native_origin_producer(selected)
              add_selector(selected,record,instruction,'finite selector of captured native send',
                normal_receiver_bound:use[:receiver],first_argument_context:target,
                lifecycle_receiver_fact:receiver_fact,lifecycle_producer_kind:'captured_method_native_send')
              add_failed_selector_hook(selected,record,instruction,'captured native send may miss',
                normal_receiver_bound:use[:receiver],original_arguments:target)
            end
          else
            native_origin_producer(name,receiver_bound:use[:receiver])
          end
        end
        (@method_value_events ||= []) << {'site'=>site(record,instruction),'kind'=>value.kind.to_s,
          'selectors'=>value.names,'captured_target_ireps'=>value.entries.map { |r|r['target_irep'] }.uniq.sort,
          'binding_classrefs'=>value.lookup_classrefs,'receiver'=>self_context_manifest(use[:receiver]),
          'arguments'=>first_argument_context_manifest(arguments),'world_epoch'=>world_epoch,
          'scope'=>'captured implementation candidates; ordinary dispatch/effects/exceptions retained'}
      end
    end

    def retain_non_escaping_method_metadata(names, record, instruction, world_epoch:)
      return false unless names.is_a?(Set) && !names.empty? && @native_method_metadata_use
      tracked = @active_method_value_flow && @active_method_value_flow[:irep]==record['id'] &&
        method_value_gate_current?(world_epoch) && @active_method_value_flow[:result].producers[instruction['pc']]
      return !!retain_metadata_method_targets(names,record,instruction,tracked) if tracked
      proof = @native_method_metadata_use.prove(record: record, instruction: instruction,
        runtime_bound: @saved_native_method_gate['enabled'] == true && native_producer_contracts_bound?,
        world_stable: world_epoch == @world_epoch && !@world_facts_invalidated && !@owner_refinement_disabled)
      !!(proof && retain_metadata_method_targets(names, record, instruction, proof))
    end

    def retain_metadata_method_targets(names, record, instruction, proof)
      rows = names.flat_map { |name| @entries_by_selector[name] || [] }
      pending = rows.map { |row| row['target_irep'] }
      retained = Set.new
      until pending.empty?
        id = pending.pop
        return false unless valid_irep_id(id)
        next unless retained.add?(id)
        body = @records.fetch(id)
        children = body['children']
        return false unless children.is_a?(Array)
        pending.concat(children)
        body.fetch('instructions').each do |ins|
          fixed = ins.dig('core_fixed', 'id')
          pending << fixed if fixed
        end
      end
      # Preserve descriptor lookup mappings and their physical code, including
      # nested/fixed bodies, without treating metadata access as execution.
      # Any independently reached invocation still queues these same bodies.
      @retained.merge(retained)
      rows.each do |row|
        @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], row['target_irep']],
          'selector'=>row['mapping'].split('#', 2).last, 'site'=>site(record, instruction),
          'reason'=>'non-escaping native Method metadata; mapping and physical body retained'}
      end
      event = proof.merge('site'=>site(record, instruction),
        'selectors'=>names.to_a.sort, 'retained_body_count'=>retained.length, 'world_epoch'=>@world_epoch)
      @native_method_metadata_events << event unless @native_method_metadata_events.include?(event)
      true
    rescue StandardError
      false
    end

    def enumerator_self_producer_context(selector, record, instruction, context,
                                        world_epoch:)
      binding = NativeReentryActivationContracts.enumerator_self_producer_binding(
        record: record, instruction: instruction, selector: selector)
      reason = if !binding
        'producer instruction is outside the declared implicit-self argument layout'
      elsif !native_producer_contracts_bound? || !receiver_owner_refinement_enabled?
        'current compiler-bound Host audit and reviewed runtime semantics are required'
      elsif world_epoch != @world_epoch || @owner_refinement_disabled || @world_facts_invalidated
        'lookup world changed; producer receiver ancestry is no longer usable'
      elsif !context.is_a?(ReceiverDispatchContext::Bound) || !@receiver_dispatch_context.metadata_complete?
        'producer receiver ancestry is unknown or the class graph is incomplete'
      end
      @native_producer_receiver_events << {
        'site'=>site(record, instruction), 'api_selector'=>selector,
        'world_epoch'=>world_epoch, 'contract'=>binding,
        'status'=>reason ? 'all_selector_owners_retained' : 'producer_self_candidate_projection',
        'reason'=>reason, 'receiver_context'=>self_context_manifest(reason ? nil : context),
        'consumer_receiver_fact'=>'not_supplied',
        'selection_authorized'=>false, 'retention_authorized'=>false}
      reason ? nil : context
    end

    def native_block_conversion_gate
      @native_block_conversion_gate ||= NativeBlockConversion.assess(
        audit:@runtime_edge_audit,compiler_context:@compiler_context,snapshot:@snapshot).tap do |gate|
        gate['enabled'] = false unless native_producer_contracts_bound? && strict_host_owner_gate_current?
      end
    end

    def record_native_block_conversion(record, instruction, constructor_flow, entry_presence, world_epoch:)
      return unless native_block_conversion_gate['enabled']
      result = NativeBlockConversion.adjacent_literal(snapshot:@snapshot,record:record,instruction:instruction)
      constants = world_epoch == @world_epoch && !@world_facts_invalidated ?
        Array(constructor_flow&.noncallback_constant_sites) : []
      result ||= NativeBlockConversion.handler_disjoint_block(snapshot:@snapshot,record:record,
        instruction:instruction,entry_presence:entry_presence,noncallback_constant_sites:constants,
        runtime_bound:call_frame_effect_gate['enabled'] == true)
      unless result
        operand=@block_argument_flow.send(:explicit_block_operand_register,instruction)
        proof=@block_argument_flow.prove(record:record,instruction:instruction,
          operand_register:operand,source_bound_entry:true,
          entry_block_presence:entry_presence,noncallback_constant_sites:constants,
          preserve_callback_locals:call_frame_effect_gate['enabled'] == true)
        result={'kind'=>'nil_or_proc','selectors'=>[]} if proof.supported?
      end
      @native_block_conversion_events << {'site'=>site(record,instruction),
        'result'=>result || {'kind'=>'unknown','reason'=>proof&.reason},
        'entry_presence'=>entry_presence}
      if !result || result['kind'] == 'finite_symbol'
        names=result && result['selectors'].to_set
        native_producer_fact('symbol_to_proc_callback',names,site(record,instruction),
          'native block conversion operand domain')
        names&.each do |name|
          native_origin_producer(name)
          add_selector(name,record,instruction,'Symbol block conversion selector superset')
          add_failed_selector_hook(name,record,instruction,'Symbol block selector may miss')
        end
      end
    end

    def typed_enumerator_flow_gate
      @typed_enumerator_flow_gate ||= NativeTypedEnumeratorFlow.assess(
        audit: @runtime_edge_audit, compiler_context: @compiler_context, snapshot: @snapshot)
    end

    def implicit_native_enumerator_selectors
      return NativeValues::ENUM_METHODS unless native_producer_contracts_bound?
      gate = typed_enumerator_flow_gate
      gate['enabled'] ? gate.fetch('implicit_selectors') : NativeValues::ENUM_METHODS
    end

    def finalize_native_producer_closure
      # Implicit native Enumerator constructors encode only this fixed catalog.
      row = @native_producer_families.fetch('enumerator_method_dispatch')
      row['retained_selectors'].merge(implicit_native_enumerator_selectors)
      @dispatch_events.select { |event| event['selector'] == '<SUPER>' }.each do |event|
        names = event['dynamic_names']
        native_producer_fact('active_method_super_dispatch',
          names.is_a?(Array) && !names.empty? ? names.to_set : nil, event['site'], 'reachable SUPER')
      end
      return unless native_producer_contracts_bound?
      unless native_producer_closure_summary['complete'] && native_root_obligation_status({})['complete']
        widen(nil, nil, 'reachable native descriptor/API producer selector domain is unknown; retain complete catalogs',
          category: 'native_runtime_selector')
        @analysis_failed = true
      end
    end

    def native_producer_closure_summary
      families = (@native_producer_families || {}).transform_values do |row|
        row.merge('retained_selectors'=>row['retained_selectors'].to_a.sort,
          'complete'=>row['unresolved'].empty?)
      end
      {'complete'=>families.length == 5 && families.values.all? { |row| row['complete'] },
        'semantics'=>'selector may-call superset over every producer; consumers need no value narrowing',
        'typed_enumerator_flow'=>typed_enumerator_flow_gate,
        'method_metadata_uses'=>@native_method_metadata_events || [],
        'producer_receiver_projection'=>{
          'scope'=>'eager implicit-self Enumerator producer contribution only; catalogs and consumers unchanged',
          'events'=>@native_producer_receiver_events || [],
          'selection_authorized'=>false, 'retention_authorized'=>false},
        'families'=>families}
    end

    def seed_audited_native_selector_edges
      audit = @runtime_edge_audit
      unless audit
        if @runtime_edge_audit_input_present
          widen(nil, nil, 'supplied native edge inventory failed in-process compiler-context validation',
            category: 'native_runtime_audit')
        end
        return
      end

      unless audit.instance_of?(ChiburuPrototype::NativeRuntimeEdgeAudit::Result) &&
          @runtime_edge_audit_validation['validated_for_compiler_context'] == true
        widen(nil, nil, 'native selector role partition requires the current in-process compiler-bound audit Result; retain all mappings',
          category: 'native_runtime_audit')
        @analysis_failed = true
        return
      end

      report = audit.report
      unless audit.coverage_complete?
        lookup_semantic_gate = current_native_selector_lookup_semantics_gate(audit)
        @native_selector_role_partition_v122 = {
          'status'=>'not_applied_incomplete_native_audit',
          'root_names'=>nil,
          'metadata_obligations'=>[],
          'lookup_semantics_gate'=>lookup_semantic_gate,
          'lookup_body_root_omission_applied'=>false,
          'omission_scope'=>'audit_derived_projection_only',
          'lookup_body_root_omission_scope'=>'audit_derived_projection_only',
          'catalog_reintroduced_names'=>[],
          'catalog_scheduling_compatibility_applied'=>false,
          'legacy_finite_name_order_sha256'=>nil,
          'candidate_only'=>true,
          'selection_authorized'=>false,
          'retention_authorized'=>false
        }
        widen(nil, nil, 'native runtime edge audit has unclassified call sites; retain all mappings',
          category: 'native_runtime_audit')
        @analysis_failed = true if report.fetch('native_indirect_edges', []).any? do |row|
          row['classification'] == 'unclassified_all_irep_retention'
        end || report.fetch('unsupported_call_syntax_sites', []).any?
        return
      end

      lookup_semantic_gate = current_native_selector_lookup_semantics_gate(audit)
      partition = NativeSelectorRolePartitionV122.partition(report,
        emitted_wat: lookup_semantic_gate['supported'] ? audit.emitted_wat : nil,
        emitted_symbol_ids: lookup_semantic_gate['supported'] ? audit.emitted_symbol_ids : nil)
      @native_selector_role_partition_v122 = partition.merge(
        'lookup_semantics_gate'=>lookup_semantic_gate,
        'lookup_body_root_omission_applied'=>false,
        'omission_scope'=>'audit_derived_projection_only',
        'lookup_body_root_omission_scope'=>'audit_derived_projection_only',
        'catalog_reintroduced_names'=>[],
        'catalog_scheduling_compatibility_applied'=>false,
        'legacy_finite_name_order_sha256'=>nil,
        'catalog_reintroduction_reason'=>'not applied before native producer root scheduling',
        'current_in_process_result_bound'=>true,
        'producer_domain_closed'=>false,
        'catalog_roots_changed'=>false
      )

      if audit.full_mapping_retention_required? && !native_producer_contracts_bound?
        @native_selector_role_partition_v122['root_projection_applied'] = false
        @native_selector_role_partition_v122['catalog_reintroduction_reason'] =
          'full mapping retention widening makes catalog root scheduling unnecessary'
        widen(nil, nil, 'native runtime edge audit found a producer-dependent selector; retain all mappings',
          category: 'native_runtime_selector')
      else
        root_schedule = NativeSelectorRolePartitionV122.catalog_root_schedule(
          legacy_names: report.dig('selector_supersets', 'finite_names'),
          projected_root_names: partition['root_names'],
          catalog_roots_bound: native_producer_contracts_bound?,
          catalog_selectors: typed_enumerator_flow_gate['enabled'] == true ? [] : NativeValues::ENUM_METHODS)
        @native_selector_role_partition_v122['catalog_reintroduced_names'] =
          Array(root_schedule['catalog_reintroduced_names']).sort
        @native_selector_role_partition_v122['catalog_scheduling_compatibility_applied'] =
          !Array(root_schedule['catalog_reintroduced_names']).empty?
        legacy_finite_names = report.dig('selector_supersets', 'finite_names')
        @native_selector_role_partition_v122['legacy_finite_name_order_sha256'] =
          Digest::SHA256.hexdigest(JSON.generate(legacy_finite_names)) if
            legacy_finite_names.is_a?(Array)
        @native_selector_role_partition_v122['catalog_reintroduction_reason'] =
          root_schedule['catalog_reintroduction_reason']
        names = root_schedule['scheduled_root_names']
        unless names.is_a?(Array) && names.all? { |name| name.is_a?(String) && name.valid_encoding? }
          widen(nil, nil, 'native selector superset is malformed; retain all mappings',
            category: 'native_runtime_selector')
          return
        end
        @native_selector_role_partition_v122['root_projection_applied'] =
          partition['status'] == 'partitioned_candidate_only'
        @native_selector_role_partition_v122['lookup_body_root_omission_applied'] =
          lookup_semantic_gate['supported'] == true &&
          Array(partition['omitted_lookup_only_names']).any? do |name|
            !Array(root_schedule['catalog_reintroduced_names']).include?(name)
          end
        prepare_native_callback_receiver_roots
        core_push_bound=NativeCallbackReceivers.core_array_push_bound(
          rows:@native_callback_receivers&.dig('core_push_rows'),wat:audit.emitted_wat,snapshot:@snapshot,
          runtime_bound:native_call_callback_covered?)
        names.uniq.each do |name|
          next if AuxiliaryExecutionDependencies.closed?(@auxiliary_execution_dependencies)
          if name == '<<' && core_push_bound
            add_native_selector_root(name,receiver_context:core_push_bound,native_only:true,
              callback_site:{'role'=>'source_guarded_core_array_push'})
            next
          elsif name == 'call' && seed_native_callback_receiver_roots
            next
          elsif native_copy_activation_enabled? && NativeCopyActivationContracts::DEFERRED.include?(name)
            @native_copy_deferred << {'selector'=>name,'status'=>'deferred_until_copy_producer',
              'reason'=>'every current audited copy-hook lookup and helper caller is source-bound'}
          elsif native_lifecycle_activation_enabled? && %w[initialize inherited].include?(name)
            @native_lifecycle_deferred << {'selector'=>name,
              'status'=>'deferred_until_reached_producer',
              'reason'=>'fresh lifecycle inventory replaces only the unconditional audited root with producer-triggered candidate obligations',
              'producers'=>[]}
          elsif name == 'method_missing' && native_method_missing_root_skip_authorized?
            @native_method_missing_root_skipped = true
            record_method_missing_seed_event(nil, nil, nil,
              'exact audited metadata-only selector lookup root omitted after complete consumer gate',
              status:'skipped_metadata_only_lookup_root')
          else
            if name == 'method_missing'
              record_method_missing_seed_event(nil, nil, nil,
                'audited native method_missing selector remains an unbounded entry until every producer route is joined',
                status:'retained_top_native_method_missing_lookup_root')
            end
            add_native_selector_root(name,ordinary_lookup:NativeRubyLookupSuccess.ordinary_finite_selector?(report['native_edges'],name))
          end
        end
      end

      if native_method_missing_source_inventory_valid?(@native_method_missing_inventory || {})
        Array(@native_method_missing_inventory['native_hash_send_implicit_miss_obligations']).each do |row|
          add_native_failed_selector_root(row['failed_selector'],
            "source-bound native Hash send #{row['producer']} obligation") if row.is_a?(Hash)
        end
      end

      if report.fetch('native_indirect_edges', []).any? do |row|
          row['classification'] == 'unclassified_all_irep_retention'
        end
        @analysis_failed = true
        @widen_events << {'site'=>{},'category'=>'native_runtime_reentry',
          'reason'=>'native audit has an unresolved indirect IREP target; retain every IREP candidate'}
      end
    rescue StandardError, SystemStackError => error
      widen(nil, nil, "native runtime edge audit projection failed closed: #{error.class}",
        category: 'native_runtime_audit')
    end

    def native_selector_role_partition_v122_summary
      partition = @native_selector_role_partition_v122
      return {'status'=>'not_available',
        'current_in_process_result_bound'=>@runtime_edge_audit_validation&.fetch('validated_for_compiler_context', false) == true,
        'lookup_semantics_gate'=>{'supported'=>false,
          'conditions'=>{'fresh_host_audit_result_bound'=>false,
            'strict_host_owner_gate_current'=>false,
            'callable_semantic_source_pins_supported'=>false,
            'fact_effect_runtime_bound'=>false},
          'failure_reasons'=>['native selector role partition was not applied in this analysis']},
        'lookup_body_root_omission_applied'=>false,
        'omission_scope'=>'audit_derived_projection_only',
        'lookup_body_root_omission_scope'=>'audit_derived_projection_only',
        'catalog_reintroduced_names'=>[],
        'catalog_scheduling_compatibility_applied'=>false,
        'legacy_finite_name_order_sha256'=>nil,
        'metadata_obligations'=>[], 'candidate_only'=>true,
        'selection_authorized'=>false, 'retention_authorized'=>false} unless partition.is_a?(Hash)

      partition.merge(
        'metadata_obligation_scope'=>'lookup and method-metadata observation; rows are candidate-only and do not themselves execute Ruby bodies',
        'selection_authorized'=>false,
        'retention_authorized'=>false
      )
    end

    def current_native_selector_lookup_semantics_gate(audit)
      pins = CallableScopeSemanticPins.verify(generator: @compiler_context)
      @callable_semantic_source_pins = pins
      fresh_result = audit.instance_of?(ChiburuPrototype::NativeRuntimeEdgeAudit::Result) &&
        @runtime_edge_audit.equal?(audit) &&
        @runtime_edge_audit_validation['validated_for_compiler_context'] == true
      strict_host = fresh_result && strict_host_owner_gate_current?
      coverage_complete = fresh_result && audit.coverage_complete? == true
      pins_supported = pins.is_a?(Hash) && pins['supported'] == true
      fact_effect_bound = @fact_effect_runtime_bound == true &&
        fact_effect_runtime_bound? == true
      conditions = {
        'fresh_host_audit_result_bound'=>fresh_result && audit.entry_contract == 'host_call_json_env',
        'strict_host_owner_gate_current'=>strict_host == true,
        'native_runtime_callsite_coverage_complete'=>coverage_complete == true,
        'callable_semantic_source_pins_supported'=>pins_supported,
        'fact_effect_runtime_bound'=>fact_effect_bound
      }
      failures = []
      failures << 'requires the current in-process host_call_json_env NativeRuntimeEdgeAudit::Result' unless
        conditions['fresh_host_audit_result_bound']
      failures << 'strict_host_owner_gate_current? did not pass' unless conditions['strict_host_owner_gate_current']
      failures << 'native runtime callsite coverage is incomplete' unless
        conditions['native_runtime_callsite_coverage_complete']
      unless pins_supported
        paths = Array(pins.is_a?(Hash) ? pins['mismatches'] : nil).filter_map do |row|
          row['path'] if row.is_a?(Hash) && row['path'].is_a?(String)
        end
        failures << if paths.empty?
          'current CallableScopeSemanticPins verification is unsupported'
        else
          "current CallableScopeSemanticPins verification mismatched: #{paths.sort.uniq.join(', ')}"
        end
      end
      unless fact_effect_bound
        failed_conditions = @fact_effect_runtime_conditions.filter_map do |name, passed|
          name unless passed == true
        end
        failures << if failed_conditions.empty?
          'FactEffects runtime-bound gate is false or failed its current recheck'
        else
          "FactEffects runtime-bound conditions failed: #{failed_conditions.sort.join(', ')}"
        end
      end
      {'supported'=>conditions.values.all? { |value| value == true },
        'conditions'=>conditions,
        'failure_reasons'=>failures,
        'semantic_pin_set_sha256'=>pins.is_a?(Hash) ? pins['pin_set_sha256'] : nil,
        'fact_effect_runtime_conditions'=>@fact_effect_runtime_conditions.dup}
    rescue StandardError, SystemStackError => error
      {'supported'=>false,
        'conditions'=>{'fresh_host_audit_result_bound'=>false,
          'strict_host_owner_gate_current'=>false,
          'native_runtime_callsite_coverage_complete'=>false,
          'callable_semantic_source_pins_supported'=>false,
          'fact_effect_runtime_bound'=>false},
        'failure_reasons'=>["current lookup semantics gate failed closed: #{error.class}"],
        'semantic_pin_set_sha256'=>nil,
        'fact_effect_runtime_conditions'=>{}}
    end

    def prepare_native_callback_receiver_roots
      return if @native_callback_receivers
      @native_callback_receivers = NativeCallbackReceivers.assess(
        audit: @runtime_edge_audit, compiler_context: @compiler_context,
        snapshot: @snapshot, block_gate: native_block_conversion_gate)
      rows = @native_callback_receivers['sites']
      return unless @native_callback_receivers['enabled'] && rows.is_a?(Array) && !rows.empty?
      @native_proc_composition_inventory = NativeProcComposition.inventory(
        plan:@native_callback_receivers, snapshot:@snapshot,
        runtime_bound:native_proc_composition_deferral_enabled?)
      Array(@native_proc_composition_pending&.to_a).each do |selector|
        activate_native_proc_composition(selector,reason:'producer observed before native call inventory')
      end
    end

    def seed_native_callback_receiver_roots
      prepare_native_callback_receiver_roots
      rows=@native_callback_receivers && @native_callback_receivers['sites']
      return false unless native_call_callback_covered?
      deferred=Array(@native_proc_composition_inventory&.dig('sites')).map { |r|r['site_id'] }
      rows.each do |row|
        next if deferred.include?(row['site_id']) && !@native_proc_composition_activated
        add_native_selector_root('call', receiver_context: row['receiver_context'],
          callback_site: row.reject { |key, _| key == 'receiver_context' })
      end
      true
    end

    def native_proc_composition_deferral_enabled?
      native_producer_contracts_bound? && strict_host_owner_gate_current?
    end

    def native_callback_catalog_coverage_reason(selector)
      NativeCallbackCatalog.coverage_reason(selector,
        source_bound: native_call_callback_covered? && !@world_facts_invalidated && !@owner_refinement_disabled,
        untyped_roots:@native_untyped_selector_roots,
        call_receivers:native_call_callback_covered?)
    end

    def record_native_callback_catalog_coverage(producer,selector,coverage,record:nil,instruction:nil)
      @native_callback_catalog_events << {'producer'=>producer,'selector'=>selector,
        'coverage'=>coverage,'site'=>record && instruction ? site(record,instruction) : nil,
        'classification'=>'duplicate candidate obligation covered; no effect or purity claim'}
    end

    def native_call_callback_covered?
      @native_callback_receivers && @native_callback_receivers['enabled'] == true &&
        !Array(@native_callback_receivers['sites']).empty?
    end

    def activate_native_proc_composition(selector, record:nil, instruction:nil, receiver_bound:nil, reason:)
      return unless NativeProcComposition::PRODUCERS.include?(selector)
      unless @native_proc_composition_inventory
        (@native_proc_composition_pending ||= Set.new) << selector
        return
      end
      return unless @native_proc_composition_inventory['enabled'] == true
      if receiver_bound.is_a?(ReceiverDispatchContext::Bound) &&
          receiver_owner_refinement_enabled? && !@owner_refinement_disabled && !@world_facts_invalidated &&
          !@receiver_dispatch_context.mapping_owner_possible?(receiver_bound,'Proc#'+selector)
        @native_proc_composition_events << {'selector'=>selector,'status'=>'receiver_excludes_proc',
          'site'=>record && instruction ? site(record,instruction) : nil,'reason'=>reason}
        return
      end
      return if @native_proc_composition_activated
      @native_proc_composition_activated = true
      @native_proc_composition_events << {'selector'=>selector,'status'=>'activated_top_callable',
        'site'=>record && instruction ? site(record,instruction) : nil,'reason'=>reason}
      add_native_selector_root('call',callback_site:{'role'=>'proc_composition_activation',
        'producer_selector'=>selector,'producer_site'=>record && instruction ? site(record,instruction) : nil})
    end

    def add_native_selector_root(selector, receiver_context: nil, native_only: false, callback_site: nil, ordinary_lookup: false)
      activate_native_copy_callbacks(selector,nil,nil,'compiler-bound native selector root')
      if selector == 'new'
        activate_native_lifecycle_for_new(nil, nil,
          'compiler-bound native selector superset includes new',
          producer_kind: 'native_finite_selector_new')
      elsif selector == 'exception'
        activate_native_exception_lifecycle(nil, nil,
          'compiler-bound native selector superset includes exception',
          producer_kind: 'native_finite_selector_exception')
      end
      if NativeConstantMutationEffects::SELECTORS.include?(selector) && constant_mutation_classification_enabled?
        record_constant_mutation(selector, route: 'audited_native_selector_root')
      elsif world_mutation_selector?(selector)
        widen(nil, nil, "native selector root #{selector} may mutate the method world",
          category: 'world_mutation')
      elsif NativeEvalWrapperEffects.wrapper?(selector)
        record_native_eval_wrapper_effect_event(selector, site: nil,
          route: 'audited_native_selector_root')
      end
      native_alias_producer_origins(selector,receiver_bound:receiver_context)
      native_origin_producer(selector,receiver_bound:receiver_context) unless selector == 'to_proc' && native_block_conversion_gate['enabled']
      targets = []
      typed_root = receiver_context.is_a?(ReceiverDispatchContext::Bound) &&
        receiver_owner_refinement_enabled? && !@owner_refinement_disabled && !@world_facts_invalidated
      (native_only ? [] : (@entries_by_selector[selector] || [])).each do |row|
        next if typed_root && !@receiver_dispatch_context.mapping_owner_possible?(receiver_context, row['mapping'])
        id = valid_irep_id(row['target_irep'])
        next unless id
        targets << id
        @mapping_events << {'mapping_entry'=>[row['source'], row['mapping'], id],
          'selector'=>selector,'site'=>nil,'reason'=>'compiler-bound native selector superset'}
        enqueue_method_entry(id, nil, "audited native selector #{selector}", root: true,
          name_context: method_mapping_name_context(row),
          self_context: typed_root ? receiver_context : @receiver_dispatch_context.for_mapping(row['mapping']))
      end
      @dispatch_events << {'site'=>nil,'selector'=>selector,
        'reason'=>'compiler-bound native selector superset','targets'=>targets.uniq.sort,
        'typed_implicit_receiver'=>typed_root ? self_context_manifest(receiver_context) : nil,
        'dispatch_mode'=>native_only ? 'native_only' : 'ordinary_lookup',
        'native_callback_site'=>callback_site}
      return if native_only # The reviewed fixed Kernel query cannot miss its own selector.
      if selector == 'method_missing'
        record_method_missing_seed_event(nil, nil, nil,
          'native selector producer targets method_missing without a proven implicit failed-selector binding',
          status:'top_native_method_missing_selector_root')
      else
        add_native_failed_selector_root(selector,
          'compiler-bound native selector superset',receiver_context:typed_root ? receiver_context : nil,ordinary_lookup:ordinary_lookup)
      end
      @native_untyped_selector_roots << selector unless typed_root
    end

    def native_runtime_reentry_coverage_summary
      audit = @runtime_edge_audit
      unless audit
        return {'complete'=>false,'selection_authorized'=>false,
          'validated_for_compiler_context'=>false,
          'reason'=>@runtime_edge_audit_validation['reason'],
          'root_obligations'=>{'complete'=>false,'unresolved'=>[
            'native dispatch selectors','direct IREP re-entry targets','runtime root closure']}}
      end

      report = audit.report
      obligations = report.dig('direct_irep_reentry_obligations') || {}
      root_status = native_root_obligation_status(obligations)
      {'complete'=>native_reentry_coverage_authorized?,'selection_authorized'=>false,'retention_authorized'=>false,
        'validated_for_compiler_context'=>true,
        'edge_coverage_complete'=>audit.coverage_complete?,
        'full_mapping_retention_required'=>audit.full_mapping_retention_required?,
        'direct_irep_reentry_count'=>obligations['direct_irep_reentry_count'],
        'root_obligations'=>root_status,
        'reason'=>'source-bound native selector domains plus separately rooted saved callable/child bodies; no type or effect claim'}
    end

    def native_root_obligation_status(obligations)
      objects = @snapshot.fetch('objects', [])
      closures = objects.select { |object| object['kind'] == 'Closure' }
      method_values = objects.filter_map { |object| object['method_value'] if object['method_value'].is_a?(Hash) }
      fixed = @snapshot.fetch('core_fixed_definitions', {})
      source = @snapshot['source_loader'] || {}
      source_roots = source['source_roots'] || {}
      child_refs = @records.values.flat_map { |record| Array(record['children']) }
      checks = {
        'saved_method_descriptor_shapes'=>objects.all? { |object| !object.key?('method_value') || object['method_value'].is_a?(Hash) },
        'saved_closure_descriptors'=>closures.all? { |object| valid_irep_id(object['irep']) } &&
          method_implementation_root_coverage_complete?,
        'saved_method_and_unbound_method_values'=>method_values.all? do |descriptor|
          valid_irep_id(descriptor['irep']) || selector_name?(descriptor['native_target']) ||
            valid_missing_method_proxy_descriptor?(descriptor)
        end,
        'saved_method_closure_descriptors'=>@method_closures.values.all? do |descriptor|
          id = descriptor.is_a?(Hash) ? (descriptor['irep'] || @objects_by_id.dig(descriptor['ref'], 'irep')) : descriptor
          valid_irep_id(id)
        end,
        'fixed_helpers'=>fixed.values.all? do |descriptor|
          valid_irep_id(descriptor.is_a?(Hash) ? descriptor['id'] : descriptor)
        end,
        'native_enumerator_helpers'=>@snapshot.fetch('native_enum_step_definitions', {}).values.all? { |id| valid_irep_id(id) },
        'no_saved_frame_or_continuation_objects'=>objects.none? { |object| %w[Frame Continuation CallFrame].include?(object['kind']) },
        'nested_child_ireps'=>child_refs.all? { |id| valid_irep_id(id) },
        'autoload_roots'=>source_loader_boundary_certified? || Array(source['autoloads']).all? do |descriptor|
          path = descriptor.is_a?(Hash) && descriptor['path']
          id = path && source_roots[path]
          valid_irep_id(id)
        end
      }
      checks['source_bound_host_entry_and_resume_semantics'] = !!native_producer_contracts_bound?
      unresolved = checks.filter_map { |name, valid| name unless valid }
      {'complete'=>unresolved.empty?,'candidate_checks'=>checks,
        'method_implementation_root_coverage'=>{
          'complete'=>method_implementation_root_coverage_complete?,
          'policy'=>'saved callable roots plus source-bound method-table routes for proved table-only method implementation Closures',
          'root_scope_authorized'=>@method_implementation_root_scope&.to_h&.fetch('root_scope_authorized', false) == true,
          'omitted_independent_root_contributions'=>(@method_implementation_root_omissions || {}).transform_values(&:length)},
        'entry_premises'=>[
          'pinned HostCodec input cannot inject callable descriptors or resume frames',
          'pinned snapshot serializer accepts no saved Frame or Continuation object',
          'runtime continuations resume frames of entered bodies; handler-bearing bodies retain all instructions and children',
          'native runtime hook and const_missing selector supersets are seeded by the authenticated edge census',
          'saved Closure values remain independent roots unless fresh source-bound table/consumer proof covers their method implementation role; named dispatch, reflection, world widening, and reachable child routes remain active',
          source_loader_boundary_certified? ?
            'fresh immutable RuntimeSourceLoaderBoundary certificate proves pending source-loader roots cannot execute in this Host emission' :
            'pending autoload roots and source-loader call barriers remain in the closure without a fresh RuntimeSourceLoaderBoundary certificate'],
        'source_loader_boundary_certified'=>source_loader_boundary_certified?,
        'candidate_root_counts'=>{'closures'=>closures.length,'method_values'=>method_values.length,
          'method_closures'=>@method_closures.length,'fixed_helpers'=>fixed.length,
          'nested_child_references'=>child_refs.length,'autoload_descriptors'=>Array(source['autoloads']).length,
          'pending_autoload_targets_omitted'=>source_loader_boundary_certified? ?
            Array(@runtime_source_loader_boundary_report['pending_autoload_target_ireps']).length : 0},
        'required_by_native_audit'=>obligations['required_roots'],
        'unresolved'=>unresolved}
    end

    def valid_missing_method_proxy_descriptor?(descriptor)
      return false unless descriptor.is_a?(Hash) && descriptor['irep'] == -7 &&
        descriptor['missing_proxy'] == true && selector_name?(descriptor['selector']) &&
        [true, false].include?(descriptor['bound'])
      owner = descriptor['owner']
      owner.is_a?(String) && @snapshot.fetch('classes', {}).key?(owner)
    rescue StandardError
      false
    end
  end
end
