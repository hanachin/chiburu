# frozen_string_literal: true
require 'set'
require 'digest'
require 'json'
require_relative '../lib/receiver_facts'
require_relative '../lib/abstract_outcomes'
require_relative '../lib/rack_env_types'
require_relative '../lib/core_operations'
require_relative '../lib/core_native_forwarder_summary'
require_relative '../lib/ruby_conversion_return_contract'
require_relative 'demand_receiver_raise'
require_relative 'demand_receiver_exception_routes'
require_relative 'standard_core_rbs_normal_returns'

module ChiburuPrototype
  # A bounded, diagnostic call-context query. This is deliberately separate
  # from retention authorization: an unfinished query never implies absence.
  class DemandReceiverQuery
    VERSION = 'demand-receiver-query-v45-standard-rbs-native-forwarder-effects'
    DEFAULT_BUDGET = 20_000
    MAX_OUTCOME_VALUES = 128
    MAX_OUTCOME_HEAP_ROWS = 4096
    MAX_ARRAY_CFG_NODES = 2048
    MAX_QUERY_CONTEXTS = 256
    MAX_QUERY_STATES = 1024
    NORMAL_PROJECTION_OUTCOME_CONTRACT = 'status-zero-normal-value-projection-v1'
    # NORMAL upper bounds for the compiler-authored internal-operation catalog.
    # These are type projections only: a type entry never closes heap, world,
    # callback, or exception effects. `:any` deliberately means an unknown
    # NORMAL value (for example a Range endpoint or Hash#[] result).
    CORE_OPERATION_NORMAL_TYPES = {
      '__core_range_begin' => :any, '__core_range_end' => :any,
      '__core_range_exclude' => :boolean, '__core_range_initialize' => :self,
      '__core_mutex_lock' => :self, '__core_mutex_unlock' => :self,
      '__core_mutex_try_lock' => :boolean, '__core_mutex_locked' => :boolean,
      '__core_mutex_owned' => :boolean, '__core_mutex_validate_yield' => :nil,
      '__core_all_symbols' => :array_symbol, '__core_symbol_text' => :string,
      '__core_string_intern' => :symbol, '__core_string_encode' => :string,
      '__core_string_split_regexp' => :array_string, '__core_regexp_options' => :integer,
      '__core_array_length' => :nonnegative_integer, '__core_array_get' => :any,
      '__core_array_set' => :arg1, '__core_array_push' => :self,
      '__core_array_replace' => :self, '__core_array_join' => :string,
      '__core_hash_size' => :nonnegative_integer, '__core_hash_get' => :any,
      '__core_hash_set' => :arg1, '__core_hash_keys' => :array,
      '__core_hash_has_key' => :boolean, '__core_hash_delete' => :any,
      '__core_identity' => :boolean, '__core_nil' => :boolean,
      '__core_type' => :boolean, '__core_frozen' => :boolean,
      '__core_block_given' => :boolean,
      '__core_string_succ_info' => :array_succ_info,
      '__core_string_unicode_case' => :string,
      '__core_string_bytesize' => :nonnegative_integer,
      '__core_string_char_slice' => :string_or_nil,
      '__core_string_codepoint' => :integer,
      '__core_string_utf8_chr' => :string,
      '__core_string_binary_copy' => :string,
      '__core_string_binary?' => :boolean,
      '__core_string_ascii?' => :boolean,
      '__core_string_force_encoding' => :self,
      '__core_string_decode' => :array_integer,
      '__core_string_length' => :nonnegative_integer,
      '__core_string_byte' => :integer_or_nil,
      '__core_string_setbyte' => :arg1,
      '__core_string_slice' => :string_or_nil,
      '__core_string_replace' => :self,
      '__core_string_mutable' => :self,
      '__core_string_add' => :string,
      '__core_string_chr' => :string,
      '__core_string_float' => :float,
      '__core_string_empty' => :boolean
    }.freeze
    # Result constructors always allocate a base header on their NORMAL arm.
    # Record that fact without manufacturing an object/allocation identity.
    CORE_OPERATION_NORMAL_FRESH = %w[
      __core_all_symbols __core_symbol_text __core_string_encode
      __core_string_split_regexp __core_array_join __core_hash_keys
      __core_string_succ_info __core_string_unicode_case __core_string_char_slice
      __core_string_utf8_chr __core_string_binary_copy __core_string_decode
      __core_string_slice __core_string_add __core_string_chr
    ].freeze
    CORE_OPERATION_INDEXED_FLOW_READS = %w[__core_string_bytesize __core_string_byte].freeze
    # These primitives can unwind on their ordinary native validation/storage
    # paths. Their RAISE arm is recorded independently of the NORMAL projection.
    CORE_OPERATION_OPEN_RAISE = %w[
      __core_range_begin __core_range_end __core_range_exclude __core_range_initialize
      __core_mutex_lock __core_mutex_unlock __core_mutex_try_lock __core_mutex_validate_yield
      __core_all_symbols __core_symbol_text __core_string_intern __core_string_encode
      __core_string_split_regexp __core_regexp_options __core_array_get __core_array_set
      __core_array_push __core_array_replace __core_array_join __core_hash_get __core_hash_set
      __core_hash_keys __core_hash_has_key __core_hash_delete __core_type
      __core_string_succ_info __core_string_unicode_case __core_string_char_slice
      __core_string_codepoint __core_string_utf8_chr __core_string_binary_copy
      __core_string_force_encoding __core_string_decode __core_string_setbyte
      __core_string_slice __core_string_replace __core_string_mutable __core_string_add
      __core_string_chr __core_string_float
    ].freeze
    CORE_OPERATION_HEAP_WRITES = %w[
      __core_range_initialize __core_mutex_lock __core_mutex_unlock __core_mutex_try_lock
      __core_array_set __core_array_push __core_array_replace __core_hash_set
      __core_hash_delete __core_string_force_encoding __core_string_setbyte
      __core_string_replace
    ].freeze
    # Symbol interning mutates the runtime's dynamic-symbol registry (which is
    # visible to __core_all_symbols), but it does not alter method/constant
    # lookup tables represented by this query's dispatch-world fact.
    CORE_OPERATION_SYMBOL_TABLE_WRITES = %w[__core_string_intern].freeze
    # String#split(regexp) updates the current backreference as part of its
    # full-direct native path, even though its returned Array is well-typed.
    CORE_OPERATION_WORLD_WRITES = %w[__core_string_intern __core_string_split_regexp].freeze
    DYNAMIC_SENDS = %w[send __send__ public_send].freeze
    # These Array methods have native full-direct implementations in
    # GuestCoreDefinitions' fixed method-presence catalog. Some snapshots omit
    # that catalog from class rows, so the query combines this source-level
    # owner list with saved lookup/barrier metadata below.
    NATIVE_ARRAY_METHODS = %w[[] size length first last <<].freeze
    # GuestHost.put's successful JSON value constructors. This bounded union
    # carries no key-presence or child facts.
    HOST_JSON_CODEC_CLASSES = %w[NilClass FalseClass TrueClass Integer String Array Hash].freeze
    # Exact lookup owners from vm_object_parity.rb's source-emitted native
    # barriers. NATIVE_DEFINITION_METHODS is only a method-presence catalog;
    # do not infer runtime inspect barriers for Array/Hash/String from it.
    HOST_CODEC_TREE_NATIVE_BARRIERS = {
      'Object' => %w[inspect to_s], 'Integer' => %w[inspect to_s],
      'String' => %w[to_s], 'Array' => %w[to_s], 'Hash' => %w[to_s],
      'NilClass' => %w[to_s], 'TrueClass' => %w[to_s], 'FalseClass' => %w[to_s]
    }.freeze
    WORLD_BARRIERS = %w[eval class_eval module_eval instance_eval instance_exec class_exec module_exec
      const_get const_set remove_const autoload require load require_relative define_method
      define_singleton_method alias_method remove_method undef_method include prepend extend
      attr_reader attr_writer attr_accessor module_function class_variable_set remove_class_variable].freeze
    METHOD_VALUE_NATIVE_ENTRIES = {'Kernel' => %w[method block_given? class catch], 'Method' => %w[call [] to_proc], 'Proc' => %w[call []]}.freeze
    MRBC_CAPTURE_AUDIT_OPCODES = %w[NOP MOVE LOADL LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADSELF LOADTRUE LOADFALSE GETGV SETGV GETSV SETSV GETIV SETIV GETCV SETCV GETCONST SETCONST GETMCNST SETMCNST GETUPVAR SETUPVAR GETIDX GETIDX0 SETIDX JMP JMPIF JMPNOT JMPNIL JMPUW EXCEPT RESCUE RAISEIF MATCHERR SSEND SSEND0 SSENDB SEND SEND0 SENDB CALL BLKCALL SUPER ARGARY ENTER KEY_P KEYEND RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE BREAK BLKPUSH ADD ADDI SUB SUBI ADDILV SUBILV MUL DIV EQ LT LE GT GE ARRAY ARRAY2 ARYCAT ARYPUSH ARYSPLAT AREF ASET APOST INTERN SYMBOL STRING STRCAT HASH HASHADD HASHCAT LAMBDA BLOCK METHOD RANGE_INC RANGE_EXC OCLASS CLASS MODULE EXEC DEF TDEF SDEF ALIAS UNDEF SCLASS TCLASS DEBUG ERR EXT1 EXT2 EXT3 STOP].freeze
    MRBC_CAPTURE_AUDIT_ARITY = {'NOP' => 0, 'MOVE' => 2, 'LOADL' => 2, 'LOADI8' => 2, 'LOADINEG' => 2,
      'LOADI__1' => 1, 'LOADI_0' => 1, 'LOADI_1' => 1, 'LOADI_2' => 1, 'LOADI_3' => 1, 'LOADI_4' => 1,
      'LOADI_5' => 1, 'LOADI_6' => 1, 'LOADI_7' => 1, 'LOADI16' => 2, 'LOADI32' => 3, 'LOADSYM' => 2,
      'LOADNIL' => 1, 'LOADSELF' => 1, 'LOADTRUE' => 1, 'LOADFALSE' => 1, 'GETGV' => 2, 'SETGV' => 2,
      'GETSV' => 2, 'SETSV' => 2, 'GETIV' => 2, 'SETIV' => 2, 'GETCV' => 2, 'SETCV' => 2,
      'GETCONST' => 2, 'SETCONST' => 2, 'GETMCNST' => 2, 'SETMCNST' => 2, 'GETUPVAR' => 3,
      'SETUPVAR' => 3, 'GETIDX' => 1, 'GETIDX0' => 2, 'SETIDX' => 1, 'JMP' => 1, 'JMPIF' => 2,
      'JMPNOT' => 2, 'JMPNIL' => 2, 'JMPUW' => 1, 'EXCEPT' => 1, 'RESCUE' => 2, 'RAISEIF' => 1,
      'MATCHERR' => 1, 'SSEND' => 3, 'SSEND0' => 2, 'SSENDB' => 3, 'SEND' => 3, 'SEND0' => 2,
      'SENDB' => 3, 'CALL' => 0, 'BLKCALL' => 2, 'SUPER' => 2, 'ARGARY' => 2, 'ENTER' => 1,
      'KEY_P' => 2, 'KEYEND' => 0, 'RETURN' => 1, 'RETURN_BLK' => 1, 'RETSELF' => 0, 'RETNIL' => 0,
      'RETTRUE' => 0, 'RETFALSE' => 0, 'BREAK' => 1, 'BLKPUSH' => 2, 'ADD' => 1, 'ADDI' => 2,
      'SUB' => 1, 'SUBI' => 2, 'ADDILV' => 3, 'SUBILV' => 3, 'MUL' => 1, 'DIV' => 1, 'EQ' => 1,
      'LT' => 1, 'LE' => 1, 'GT' => 1, 'GE' => 1, 'ARRAY' => 2, 'ARRAY2' => 3, 'ARYCAT' => 1,
      'ARYPUSH' => 2, 'ARYSPLAT' => 1, 'AREF' => 3, 'ASET' => 3, 'APOST' => 3, 'INTERN' => 1,
      'SYMBOL' => 2, 'STRING' => 2, 'STRCAT' => 1, 'HASH' => 2, 'HASHADD' => 2, 'HASHCAT' => 1,
      'LAMBDA' => 2, 'BLOCK' => 2, 'METHOD' => 2, 'RANGE_INC' => 1, 'RANGE_EXC' => 1, 'OCLASS' => 1,
      'CLASS' => 2, 'MODULE' => 2, 'EXEC' => 2, 'DEF' => 2, 'TDEF' => 3, 'SDEF' => 3, 'ALIAS' => 2,
      'UNDEF' => 1, 'SCLASS' => 1, 'TCLASS' => 1, 'DEBUG' => 3, 'ERR' => 1, 'EXT1' => 0,
      'EXT2' => 0, 'EXT3' => 0, 'STOP' => 0}.freeze

    def initialize(snapshot, entry:, root_object_id:, step_budget: DEFAULT_BUDGET, max_depth: 12, input_contract: nil)
      @snapshot = snapshot
      @entry = entry
      @root_object_id = root_object_id
      @step_budget = step_budget
      @max_depth = max_depth
      @input_contract = input_contract
      @core_rbs_catalog = StandardCoreRbsNormalReturns.catalog
      @core_rbs_catalog_sha256 = if File.file?(StandardCoreRbsNormalReturns::CATALOG_PATH)
        Digest::SHA256.file(StandardCoreRbsNormalReturns::CATALOG_PATH).hexdigest
      end
      requested_core_body_mode = ENV.fetch('CHIBURU_RBS_CORE_BODY_MODE', 'boundary')
      @core_body_mode = %w[boundary analyze].include?(requested_core_body_mode) ? requested_core_body_mode : 'boundary'
      @native_forwarder_summary = CoreNativeForwarderSummary.new(snapshot)
      @core_rbs_metrics = {'boundary_contracts_applied' => 0, 'saved_bodies_skipped' => 0,
        'saved_bodies_analyzed' => 0, 'normal_type_mismatches' => 0,
        'exact_dispatch_contract_sites' => 0, 'dispatch_unresolved_contract_sites' => 0,
        'nominal_receiver_contract_sites' => 0, 'unsupported_shape_contract_sites' => 0}
      @core_rbs_diagnostics = []
      @classes = snapshot.fetch('classes', {})
      object_rows = snapshot.fetch('objects', [])
      @objects = object_rows.to_h { |o| [o['id'], o] }
      @duplicate_object_ids = object_rows.group_by { |o| o['id'] }.select { |_id, rows| rows.length > 1 }.keys.to_set
      @records = snapshot.fetch('ireps', []).to_h { |r| [r['id'], r] }
      # `methods` is the saved normalized mapping table. `core_methods` is a
      # separate inventory and must not overwrite an app definition.
      @methods = snapshot.fetch('methods', {})
      @core_methods = snapshot.fetch('core_methods', {})
      @dispatch_methods = @core_methods.merge(@methods)
      @by_selector = @dispatch_methods.group_by { |key, _| key.split('#', 2).last }
      @steps = 0
      @contexts = {}
      @sites = []
      @unknowns = []
      @active = Set.new
      # Reuse the production CFG successor and register-join helpers without
      # constructing a full-program ReceiverFacts analysis.
      @cfg_adapter = ReceiverFacts.allocate
      @cfg_adapter.instance_variable_set(:@snapshot, snapshot)
      @cfg_adapter.instance_variable_set(:@objects, @objects)
      @cfg_adapter.instance_variable_set(:@classes, @classes)
      @site_index = {}
      @site_outcome_closed = {}
      # The receiver snapshot is fixed for this query instance, so SCC cache
      # entries are keyed by the exact normalized record object.
      @array_cfg_cache = {}
      @control_outcomes = {}
      @rescue_checks = []
      @conversion_return_contracts = []
      @query_outcome_algebra = OutcomeAlgebra.new(
        copy_state: ->(state) { Marshal.load(Marshal.dump(state)) },
        join_state: ->(left, right) { {'world' => query_join(left['world'], right['world']), 'heap' => heap_join(left['heap'], right['heap'])} },
        join_values: ->(left, right) { query_join(left, right) },
        join_effects: ->(left, right) { query_join(left, right) })
      @raise_helper = DemandReceiverRaise.new(snapshot)
      @exception_routes = DemandReceiverExceptionRoutes.new
    end

    def analyze
      root = @objects[@root_object_id]
      return result('missing-root-object') unless root
      unless root['kind'] == 'Instance'
        @query_fallback = "root object kind #{root['kind'].inspect} is unsupported; only saved normal instances are modeled"
        return result(@query_fallback)
      end
      self_fact = known([{'class' => root['class'], 'kind' => 'instance', 'object_id' => root['id']}])
      argument, input_heap = external_input_fact
      invoke(@entry, {0 => self_fact, 1 => argument, -1 => known([{'class' => 'NilClass', 'kind' => 'instance'}])}, [], 0, known([{'world' => 'snapshot'}]), heap: input_heap)
      result(@query_fallback)
    rescue BudgetExceeded => error
      reason = error.message.empty? ? 'query step budget exhausted; partial facts are diagnostic only' : error.message
      @query_fallback ||= reason
      @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => 'query budget'}
      result(@query_fallback)
    end

    private

    class BudgetExceeded < StandardError; end

    def closed_normal_summary(value, world, heap, proof)
      {'family' => 'NORMAL', 'closed' => true, 'value' => value, 'world' => world,
        'heap' => heap_copy(heap), 'effects' => {'dispatch_world' => 'preserved', 'heap' => 'preserved', 'proof' => proof}}
    end

    # First saved-body tier is intentionally tiny: an exact zero-argument
    # saved mapping whose entire body is ENTER(0); RETSELF or RETURN_BLK. The
    # latter is only closed at invocation time in an ordinary method frame.
    def closed_simple_saved_body?(record)
      return false unless record.is_a?(Hash) && Array(record['catch_handlers']).empty?
      instructions = record['instructions']
      return false unless instructions.is_a?(Array) && instructions.length == 2
      enter, finish = instructions
      return false unless record['nregs'].is_a?(Integer) && record['nregs'] >= 1
      return false unless enter && finish && enter['op'] == 'ENTER' && enter.fetch('args', []) == [0]
      return true if finish['op'] == 'RETSELF' && finish.fetch('args', []).empty?
      finish['op'] == 'RETURN_BLK' && finish.fetch('args', []).length == 1 &&
        finish['args'][0].is_a?(Integer) && finish['args'][0] >= 0 && finish['args'][0] < record['nregs']
    end

    def closed_simple_saved_mapping?(key, target_id, argc:, block_send:)
      return false unless argc == 0 && !block_send && key.is_a?(String) && target_id.is_a?(Integer)
      return false unless @dispatch_methods[key] == target_id && !@snapshot.fetch('method_closures', {}).key?(key)
      return false if @snapshot.fetch('aot_lookup_methods', {}).key?(key)
      owner, selector = key.split('#', 2)
      return false unless owner && selector && public_dispatch_entry?(owner, selector)
      closed_simple_saved_body?(@records[target_id])
    end

    def closed_plain_method_context?(record, chain, block_context, loose_block)
      return false unless block_context.nil? && !loose_block
      active_key = chain.last&.fetch('target', nil)
      if active_key
        @dispatch_methods[active_key] == record['id'] && !@snapshot.fetch('method_closures', {}).key?(active_key)
      else
        @methods.count { |key, mapped| mapped == record['id'] && !@snapshot.fetch('method_closures', {}).key?(key) } == 1
      end
    end

    def closed_return_blk_context?(record, ins, chain, block_context, loose_block, pending)
      return false unless block_context.nil? && !loose_block && (pending.nil? || pending.empty?)
      return false if select_query_handler(record, ins['pc'], 6)
      active_key = chain.last&.fetch('target', nil)
      if active_key
        return false unless @dispatch_methods[active_key] == record['id'] && !@snapshot.fetch('method_closures', {}).key?(active_key)
      else
        matches = @methods.filter_map { |key, mapped| key if mapped == record['id'] && !@snapshot.fetch('method_closures', {}).key?(key) }
        return false unless matches.one?
      end
      true
    end

    # A core_fixed call is a direct runtime edge, not ordinary selector
    # lookup. Accept only the exact compiler annotation recorded in the
    # snapshot and only when every possible receiver dispatch class is known
    # to descend from the declared owner. The target body is still analyzed
    # normally by invoke; this helper proves only the edge.
    def fixed_core_target(record, ins, receiver, world, argc:, block_send:)
      target = ins['core_fixed']
      return nil unless target.is_a?(Hash) && !block_send && argc.is_a?(Integer)
      return nil unless world['unknowns'].empty? && receiver['unknowns'].empty? && receiver['values'].any?
      owner = target['owner']; name = target['name']; id = target['id']
      return nil unless owner.is_a?(String) && name.is_a?(String) && id.is_a?(Integer)
      return nil unless @classes.key?(owner) && @records.key?(id)
      definition = @snapshot.fetch('core_fixed_definitions', {})[name]
      return nil unless definition == {'id' => id, 'owner' => owner, 'name' => name}
      return nil unless call_selector(record, ins) == name
      receiver['values'].each do |value|
        return nil unless value['kind'].is_a?(String) && %w[instance string array hash].include?(value['kind'])
        return nil unless value['class'].is_a?(String) && value['class_upper_bound'] != true
        return nil if value.key?('object_id') && !value['object_id'].nil? && !value['object_id'].is_a?(Integer)
        object = nil
        if value['object_id'].is_a?(Integer)
          return nil unless value['object_id'].positive? && !@duplicate_object_ids.include?(value['object_id'])
          object = @objects[value['object_id']]
          return nil unless object && fixed_core_object_matches_fact?(object, value)
        end
        dispatch_class = object && object['singleton_class'] || value['class']
        ancestry, error = validated_vm_parent_chain(dispatch_class)
        return nil if error || !ancestry.include?(owner)
        if object && object['singleton_class']
          return nil unless object['singleton_class'].is_a?(String) && ancestry.include?(value['class'])
        elsif object && (Array(object['singleton_methods']).any? || Array(object['singleton_prepend']).any?)
          return nil
        end
      end
      [owner + '#' + name, id]
    end

    # FIXEDCALL executes the annotated body directly after vm_class_descendant
    # follows vm_parent from vm_object_dispatch_class. It does not perform
    # selector lookup, so singleton overrides do not invalidate this edge;
    # they matter only insofar as the saved singleton class ancestry must pass
    # that same superclass-only guard. Mixin lookup ancestry is intentionally
    # not used here.
    def validated_vm_parent_chain(owner, active = [], output = [])
      return [nil, 'fixed core class parent cycle'] if active.include?(owner)
      row = @classes[owner]
      return [nil, "fixed core class metadata is missing for #{owner}"] unless row.is_a?(Hash)
      id = row['id']
      return [nil, "fixed core class id is invalid for #{owner}"] unless id.is_a?(Integer) && id.between?(1, 0xffff_ffff)
      names = @classes.select { |_candidate, metadata| metadata.is_a?(Hash) && metadata['id'] == id }.keys
      return [nil, "fixed core class id is ambiguous for #{owner}"] unless names == [owner]
      return [nil, 'fixed core class parent chain repeats an owner'] if output.include?(owner)
      output = output + [owner]
      parent_id = row['super']
      return [output, nil] if parent_id.nil?
      return [nil, "fixed core superclass id is invalid for #{owner}"] unless parent_id.is_a?(Integer) && parent_id.between?(1, 0xffff_ffff)
      parents = @classes.select { |_candidate, metadata| metadata.is_a?(Hash) && metadata['id'] == parent_id }.keys
      return [nil, "fixed core superclass id is ambiguous for #{owner}"] unless parents.one?
      validated_vm_parent_chain(parents.first, active + [owner], output)
    rescue StandardError => error
      [nil, "fixed core class ancestry is malformed (#{error.class})"]
    end

    def fixed_core_object_matches_fact?(object, value)
      return false unless object.is_a?(Hash)
      expected_kind, default_class = case value['kind']
      when 'string' then ['String', 'String']
      when 'array' then ['Array', 'Array']
      when 'hash' then ['Hash', 'Hash']
      when 'instance' then ['Instance', nil]
      else return false
      end
      object_class = object['class'] || default_class
      object['kind'] == expected_kind && object_class == value['class']
    end

    def known(values) = {'values' => values.uniq, 'unknowns' => []}
    def unknown(kind, reason) = {'values' => [], 'unknowns' => [{'kind' => kind, 'reason' => reason}]}
    def conversion_contract_subtype?(actual, expected)
      return true if actual == expected
      return nil unless actual.is_a?(String) && expected.is_a?(String) && @classes.key?(actual)
      ancestry, error = validated_lookup_ancestry(actual)
      return nil if error || !ancestry
      ancestry.include?(expected)
    rescue StandardError
      nil
    end

    # This constrains only the possible NORMAL return value at one call site.
    # It deliberately does not alter the site's dispatch, control, world,
    # heap, or callback facts.
    def apply_conversion_return_contract(selector, fact, site, id, pc,
      active_dispatch_mapping: nil, callee_return_pcs: nil)
      result = RubyConversionReturnContract.apply(selector: selector, fact: fact,
        subtype_of: method(:conversion_contract_subtype?))
      return fact if result['status'] == 'not_applicable' && result['reason'] == 'selector has no authorized return-type contract'
      row = {'irep' => id, 'pc' => pc, 'selector' => selector,
        'status' => result['status'], 'reason' => result['reason']}
      row['active_dispatch_mapping'] = active_dispatch_mapping if active_dispatch_mapping
      row['callee_return_pcs'] = callee_return_pcs if callee_return_pcs
      row['normal_return_projection_only'] = true if active_dispatch_mapping
      row['return_class'] = result['return_class'] if result['return_class']
      row['assumption'] = result['assumption'] if result['assumption']
      row['conflicting_values'] = result['conflicting_values'] if result['conflicting_values']
      @conversion_return_contracts << row
      site['conversion_return_contract'] = row if site
      if result['status'] == 'contract_violation'
        location = if active_dispatch_mapping
          "IREP #{id} normal return PC(s) #{Array(callee_return_pcs).join(',')} via #{active_dispatch_mapping}"
        else
          "IREP #{id} pc #{pc}"
        end
        reason = "#{location}: #{selector} NORMAL return violates the authorized #{result['return_class']} contract"
        @query_fallback ||= reason
        @unknowns << {'kind' => 'type', 'reason' => reason, 'at' => "IREP #{id} pc #{pc}"}
        return fact
      end
      result['fact']
    end

    def heap_empty = {'fields' => {}, 'hashes' => {}, 'arrays' => {}, 'fresh_nil_ivars' => {}, 'codec_trees' => {}, 'unknown' => false}
    def heap_unknown(reason)
      {'fields' => {}, 'hashes' => {}, 'arrays' => {}, 'fresh_nil_ivars' => {}, 'codec_trees' => {}, 'unknown' => true, 'reason' => reason}
    end
    def heap_join(left, right)
      return heap_unknown('heap state missing on a control-flow predecessor') unless left && right
      return heap_unknown(left['reason'] || right['reason'] || 'heap state unknown on a predecessor') if left['unknown'] || right['unknown']
      row_count = %w[fields hashes arrays fresh_nil_ivars codec_trees].sum do |key|
        left.fetch(key, {}).length + right.fetch(key, {}).length
      end
      if row_count > MAX_OUTCOME_HEAP_ROWS
        reason = "heap join exceeded the #{MAX_OUTCOME_HEAP_ROWS}-row widening bound"
        @query_fallback ||= reason
        @unknowns << {'kind' => 'heap', 'reason' => reason, 'at' => 'heap join'}
        return heap_unknown(reason)
      end
      fields = {}
      (left['fields'].keys | right['fields'].keys).each do |key|
        l = left['fields'][key]; r = right['fields'][key]
        identity, = key
        l ||= known([{'class' => 'NilClass', 'kind' => 'instance'}]) if left.fetch('fresh_nil_ivars', {}).key?(identity)
        r ||= known([{'class' => 'NilClass', 'kind' => 'instance'}]) if right.fetch('fresh_nil_ivars', {}).key?(identity)
        fields[key] = if l && r
          query_join(l, r)
        else
          unknown('heap', "field #{key.join('.')} absent on one CFG predecessor")
        end
      end
      hashes = {}
      (left.fetch('hashes', {}).keys | right.fetch('hashes', {}).keys).each do |identity|
        l = left.fetch('hashes', {})[identity]; r = right.fetch('hashes', {})[identity]
        hashes[identity] = l && r ? hash_shape_join(l, r) : {'unknown' => true}
      end
      arrays = {}
      (left.fetch('arrays', {}).keys | right.fetch('arrays', {}).keys).each do |identity|
        l = left.fetch('arrays', {})[identity]; r = right.fetch('arrays', {})[identity]
        if l && !r
          # Allocation identities absent from a predecessor cannot alias a
          # different value alternative; preserve this site's own shape.
          arrays[identity] = Marshal.load(Marshal.dump(l))
        elsif r && !l
          arrays[identity] = Marshal.load(Marshal.dump(r))
        elsif l && r && !l['unknown'] && !r['unknown'] && l['fields'].is_a?(Array) && r['fields'].is_a?(Array) && l['fields'].length == r['fields'].length
          arrays[identity] = {'unknown' => false, 'fields' => l['fields'].zip(r['fields']).map { |x, y| query_join(x, y) }}
        elsif l && r && l['element_fact'] && r['element_fact']
          arrays[identity] = {'unknown' => true, 'element_fact' => query_join(l['element_fact'], r['element_fact']),
            'element_fact_closed' => l['element_fact_closed'] == true && r['element_fact_closed'] == true,
            'length_fact' => l['length_fact'] && r['length_fact'] ? query_join(l['length_fact'], r['length_fact']) : nil}
        else
          arrays[identity] = {'unknown' => true}
        end
      end
      fresh_nil_ivars = left.fetch('fresh_nil_ivars', {}).select { |identity, _| right.fetch('fresh_nil_ivars', {}).key?(identity) }
      left_trees = left.fetch('codec_trees', {})
      right_trees = right.fetch('codec_trees', {})
      codec_trees = (left_trees.keys | right_trees.keys).to_h do |token|
        [token, left_trees[token] == true && right_trees[token] == true]
      end
      {'fields' => fields, 'hashes' => hashes, 'arrays' => arrays, 'fresh_nil_ivars' => fresh_nil_ivars,
       'codec_trees' => codec_trees, 'unknown' => false}
    end
    def heap_accumulate(left, right) = left ? heap_join(left, right) : heap_copy(right)
    def heap_copy(heap) = Marshal.load(Marshal.dump(heap || heap_empty))
    def heap_identity(value)
      return "class:#{value['class']}" if value['kind'] == 'class' && value['class'].is_a?(String)
      return "snapshot:#{value['object_id']}" if value['object_id'].is_a?(Integer)
      return "allocation:#{value['allocation_id']}" if value['allocation_id'].is_a?(String)
      nil
    end
    def hash_shape_join(left, right)
      return {'unknown' => true} if left['unknown'] || right['unknown']
      required = {}
      (left.fetch('required_fields', {}).keys | right.fetch('required_fields', {}).keys).each do |key|
        l = left.fetch('required_fields', {})[key]; r = right.fetch('required_fields', {})[key]
        required[key] = l && r ? query_join(l, r) : nil
      end
      required.compact!
      left_key_set = left.fetch('required_fields', {}).keys
      right_key_set = right.fetch('required_fields', {}).keys
      same_exact_key_set = left_key_set.length == right_key_set.length && left_key_set.all? { |key| right_key_set.include?(key) }
      joined = {'unknown' => false, 'required_fields' => required,
       'optional_fields' => left.fetch('optional_fields', {}).merge(right.fetch('optional_fields', {})),
       'value_fact' => query_join(left['value_fact'], right['value_fact']),
       'default_nil' => left['default_nil'] == true && right['default_nil'] == true,
       'default_proc_nil' => left['default_proc_nil'] == true && right['default_proc_nil'] == true,
       'fresh_literal_hash' => left['fresh_literal_hash'] == true && right['fresh_literal_hash'] == true && same_exact_key_set,
       'string_keys' => left['string_keys'] == true && right['string_keys'] == true}
      token = left['codec_tree_token']
      joined['codec_tree_token'] = token if token.is_a?(String) && token == right['codec_tree_token']
      joined
    end
    def external_input_fact
      contract = @input_contract
      return [unknown('type', 'external app_call argument has no closed input contract'), heap_empty] unless contract.is_a?(Hash)
      profile = contract['profile']
      shape = contract['shape']
      if profile == 'rack_env' || profile == 'host_call_json_env'
        supplied_shape = shape
        if profile == 'host_call_json_env' && contract.key?('shape') &&
            (!supplied_shape.is_a?(Hash) || supplied_shape['kind'] != 'hash' || supplied_shape['class'] != 'Hash')
          reason = 'host codec and selected RBS input shape are incompatible or unresolved'
          @query_fallback ||= reason
          return [unknown('type', reason), heap_empty]
        end
        rack_env_contract = profile == 'rack_env' || contract['rack_env_types'] == true
        required = rack_env_contract ? ChiburuPrototype::RackEnvTypes::REQUIRED_STRING : []
        optional_fields = if rack_env_contract
          ChiburuPrototype::RackEnvTypes::OPTIONAL_STRING.to_h do |key|
            [key, {'kind' => 'union', 'types' => [{'kind' => 'class', 'class' => 'String'}, {'kind' => 'class', 'class' => 'NilClass'}]}]
          end
        elsif profile == 'host_call_json_env'
          {}
        else
          {}
        end
        base_shape = {'kind' => 'hash', 'class' => 'Hash', 'key_type' => {'kind' => 'class', 'class' => 'String'},
          'value_type' => {'kind' => 'unknown'},
          'required_fields' => required.to_h { |key| [key, {'kind' => 'class', 'class' => 'String'}] },
          'optional_fields' => optional_fields}
        shape = if profile == 'host_call_json_env' && supplied_shape.is_a?(Hash) && supplied_shape['kind'] == 'hash' && supplied_shape['class'] == 'Hash'
          if rbs_key_shape_conflicts_with_codec?(supplied_shape['key_type'])
            return [unknown('type', 'host codec String keys conflict with the selected RBS Hash key type'), heap_empty]
          end
          supplied_required = supplied_shape.fetch('required_fields', {})
          base_shape['required_fields'].each do |field, expected|
            actual = supplied_required[field]
            next unless actual
            expected_fact = input_type_fact(expected)
            actual_fact = input_type_fact(actual)
            if expected_fact['unknowns'].empty? && actual_fact['unknowns'].empty? &&
                (expected_fact['values'].map { |value| value['class'] }.uniq & actual_fact['values'].map { |value| value['class'] }.uniq).empty?
              reason = "host/Rack input contract conflicts with RBS required field #{field}"
              @query_fallback ||= reason
              return [unknown('type', reason), heap_empty]
            end
          end
          required_fields = base_shape['required_fields'].merge(supplied_required)
          optional_fields = base_shape['optional_fields'].merge(supplied_shape.fetch('optional_fields', {}))
          required_fields.each_key { |key| optional_fields.delete(key) }
          base_shape.merge(supplied_shape).merge('required_fields' => required_fields, 'optional_fields' => optional_fields)
        else
          base_shape
        end
        contract = contract.merge('default_nil' => profile == 'host_call_json_env',
          'default_proc_nil' => profile == 'host_call_json_env', 'string_keys' => true,
          'exact_runtime_class' => profile == 'host_call_json_env',
          'exact_codec_primitives' => profile == 'host_call_json_env')
      end
      unless shape.is_a?(Hash) && shape['kind'] == 'hash' && shape['class'] == 'Hash'
        return [unknown('type', 'input contract does not prove an exact Hash argument'), heap_empty]
      end
      key_shape = shape['key_type']
      string_keys = contract['string_keys'] == true || (key_shape.is_a?(Hash) && key_shape['kind'] == 'class' && key_shape['class'] == 'String')
      identity = "entry:#{@entry}:arg1"
      exact_class = contract['exact_runtime_class'] == true
      exact_codec_primitives = profile == 'host_call_json_env' && contract['exact_codec_primitives'] == true
      generic_host_codec_values = profile == 'host_call_json_env' && !contract.key?('shape')
      codec_tree_token = if generic_host_codec_values && host_codec_tree_root_metadata_valid?
        Digest::SHA256.hexdigest(['host-json-codec-tree-v1', @entry, @root_object_id,
          HOST_JSON_CODEC_CLASSES.map { |klass| [klass, @classes.dig(klass, 'id')] }].to_json)[0, 24]
      end
      required = shape.fetch('required_fields', {}).each_with_object({}) do |(key, field_shape), facts|
        next unless key.is_a?(String) && string_keys
        facts[key] = input_type_fact(field_shape, exact_codec: exact_codec_primitives)
      end
      optional = shape.fetch('optional_fields', {}).each_with_object({}) do |(key, field_shape), facts|
        next unless key.is_a?(String) && string_keys
        facts[key] = input_type_fact(field_shape, exact_codec: exact_codec_primitives)
      end
      value_fact = if generic_host_codec_values
        host_json_codec_value_fact(tree_token: codec_tree_token)
      else
        input_type_fact(shape['value_type'])
      end
      shape_fact = {'unknown' => false, 'required_fields' => required, 'optional_fields' => optional,
        'value_fact' => value_fact, 'default_nil' => contract['default_nil'] == true,
        'default_proc_nil' => contract['default_proc_nil'] == true,
        'string_keys' => string_keys}
      shape_fact['codec_tree_token'] = codec_tree_token if codec_tree_token
      provenance = contract['provenance'] || [profile || 'explicit']
      fact = if exact_class
        root_value = {'class' => 'Hash', 'kind' => 'hash', 'allocation_id' => identity,
          'input_contract_provenance' => provenance, 'codec_tree_root' => true}
        root_value['codec_tree_token'] = codec_tree_token if codec_tree_token
        known([root_value])
      else
        unknown('type', "input contract #{provenance.join(',')} gives Hash only as a nominal upper bound; runtime receiver class is unresolved")
      end
      heap = heap_empty
      heap['hashes']["allocation:#{identity}"] = shape_fact
      if codec_tree_token
        @host_codec_tree_token = codec_tree_token
        heap['codec_trees'][codec_tree_token] = true
      end
      [fact, heap]
    end
    def rbs_key_shape_conflicts_with_codec?(shape)
      return false unless shape.is_a?(Hash)
      case shape['kind']
      when 'class'
        klass = shape['class']
        klass.is_a?(String) && !%w[String Object BasicObject].include?(klass)
      when 'union'
        Array(shape['types']).any? { |member| rbs_key_shape_conflicts_with_codec?(member) }
      else
        false
      end
    end
    def host_json_codec_metadata_valid?
      ids = []
      valid_rows = HOST_JSON_CODEC_CLASSES.all? do |klass|
        row = @classes[klass]
        valid = row.is_a?(Hash) && row['builtin'] == true && row['module'] != true && row['id'].is_a?(Integer)
        ids << row['id'] if valid
        valid
      end
      valid_rows && ids.uniq.length == HOST_JSON_CODEC_CLASSES.length
    end
    def host_codec_tree_class_id_unambiguous?(name)
      row = @classes[name]
      id = row.is_a?(Hash) && row['id']
      id.is_a?(Integer) && id.between?(1, 0xffff_ffff) &&
        @classes.count { |_other_name, other| other.is_a?(Hash) && other['id'] == id } == 1
    end
    def host_codec_tree_root_metadata_valid?
      host_json_codec_metadata_valid? && HOST_JSON_CODEC_CLASSES.all? do |name|
        row = @classes[name]
        row.is_a?(Hash) && !row.key?('native_base') && host_codec_tree_class_id_unambiguous?(name)
      end
    end
    def host_json_codec_value_fact(tree_token: nil)
      unless host_json_codec_metadata_valid?
        return unknown('type', 'host JSON codec builtin class metadata is incomplete or ambiguous')
      end
      known(HOST_JSON_CODEC_CLASSES.map do |klass|
        value = {'class' => klass, 'kind' => {'Array' => 'array', 'Hash' => 'hash', 'String' => 'string'}.fetch(klass, 'instance'),
          'host_json_codec_class' => klass}
        value['codec_tree_token'] = tree_token if tree_token
        value['codec_primitive'] = true if %w[NilClass FalseClass TrueClass Integer String].include?(klass)
        value['immediate_integer'] = true if klass == 'Integer'
        value['host_codec_string_bytes_unknown'] = true if klass == 'String'
        value['host_codec_container'] = true if %w[Array Hash].include?(klass)
        value
      end)
    end
    def input_type_fact(shape, exact_codec: false)
      return unknown('type', 'input contract value type is untyped or unsupported') unless shape.is_a?(Hash)
      case shape['kind']
      when 'class'
        klass = shape['class']
        return unknown('type', 'input contract class is unsupported') unless klass.is_a?(String)
        if exact_codec && %w[String NilClass TrueClass FalseClass Integer].include?(klass)
          return known([{'class' => klass, 'kind' => klass == 'String' ? 'string' : 'instance', 'codec_primitive' => true}])
        end
        known([{'class' => klass, 'kind' => klass == 'Hash' ? 'hash' : klass == 'Array' ? 'array' : klass == 'String' ? 'string' : 'instance', 'class_upper_bound' => true}])
      when 'union'
        rows = Array(shape['types']).map { |member| input_type_fact(member, exact_codec: exact_codec) }
        rows.reduce { |left, right| query_join(left, right) } || unknown('type', 'empty input union')
      when 'hash'
        unknown('type', 'nested Hash input values have no element identity')
      else
        unknown('type', 'input contract value type is untyped or unsupported')
      end
    end
    def snapshot_string_literal(record, pool_index)
      entry = record.fetch('pool', [])[pool_index]
      return unless entry.is_a?(Hash) && entry['type'] == 0 && entry['bytes'].is_a?(String) && entry['bytes'].match?(/\A(?:[0-9a-fA-F]{2})*\z/)
      bytes = [entry['bytes']].pack('H*').force_encoding(Encoding::UTF_8)
      bytes if bytes.valid_encoding?
    end
    def saved_string_key_literal(value, heap, world)
      return unless heap && !heap['unknown'] && world && world['unknowns'].empty?
      return unless value['class'] == 'String' && value['kind'] == 'string' && value['class_upper_bound'] != true
      object_id = value['object_id']
      return unless object_id.is_a?(Integer)
      object = @objects[object_id]
      return unless object && object['kind'] == 'String' && (object['class'].nil? || object['class'] == 'String')
      return if object['singleton_class'] || Array(object['singleton_methods']).any? || Array(object['singleton_prepend']).any?
      bytes_hex = object['bytes']
      return unless bytes_hex.is_a?(String) && bytes_hex.match?(/\A(?:[0-9a-fA-F]{2})*\z/)
      literal = [bytes_hex].pack('H*').force_encoding(Encoding::UTF_8)
      literal if literal.valid_encoding?
    end
    def snapshot_hash_shape(value)
      object_id = value['object_id']
      return [nil, nil] unless object_id.is_a?(Integer)
      rows = @snapshot.fetch('objects', []).select { |object| object['id'] == object_id }
      return [nil, 'snapshot Hash object id is missing or duplicated'] unless rows.length == 1
      object = rows.first
      return [nil, nil] unless object['kind'] == 'Hash'
      return [nil, 'snapshot Hash receiver is not exact builtin Hash'] unless (object['class'] || 'Hash') == 'Hash' && @classes.dig('Hash', 'builtin') == true
      return [nil, 'snapshot Hash has singleton dispatch metadata'] if object['singleton_class'] || Array(object['singleton_methods']).any? || Array(object['singleton_prepend']).any?
      return [nil, 'snapshot Hash identity lookup is unsupported'] unless object['compare_by_identity'] == false
      return [nil, 'snapshot Hash entries/default metadata are incomplete'] unless object['entries'].is_a?(Array) && object.key?('default') && object.key?('default_proc') && object.key?('default_mode')
      return [nil, 'snapshot Hash key hash table is missing or malformed'] unless object['key_hashes'].is_a?(Array) && object['key_hashes'].length == object['entries'].length && object['key_hashes'].all? { |code| code.is_a?(Integer) && code >= 0 && code < (1 << 60) }
      return [nil, 'snapshot Hash default callback/state is unsupported'] unless object['default_mode'] == 'value' && object['default_proc'].nil?
      default_fact = snapshot_field_fact(object['default'])
      default_nil = object['default'].nil?
      fields = {}
      object['entries'].each_with_index do |entry, index|
        return [nil, 'snapshot Hash entry is malformed'] unless entry.is_a?(Array) && entry.length == 2
        encoded_key, encoded_value = entry
        return [nil, 'snapshot Hash contains a non-String key'] unless encoded_key.is_a?(Hash) && encoded_key.keys == ['ref'] && encoded_key['ref'].is_a?(Integer)
        key_rows = @snapshot.fetch('objects', []).select { |row| row['id'] == encoded_key['ref'] }
        return [nil, 'snapshot Hash String key id is missing or duplicated'] unless key_rows.length == 1
        key_object = key_rows.first
        return [nil, 'snapshot Hash key is not a frozen base String'] unless key_object['kind'] == 'String' && (key_object['class'].nil? || key_object['class'] == 'String') && key_object['frozen'] == true && !key_object['singleton_class'] && Array(key_object['singleton_methods']).empty? && Array(key_object['singleton_prepend']).empty?
        bytes_hex = key_object['bytes']
        return [nil, 'snapshot Hash key bytes are invalid'] unless bytes_hex.is_a?(String) && bytes_hex.match?(/\A(?:[0-9a-fA-F]{2})*\z/)
        bytes = [bytes_hex].pack('H*')
        literal = bytes.dup.force_encoding(Encoding::UTF_8)
        return [nil, 'snapshot Hash key is not valid UTF-8'] unless literal.valid_encoding?
        code = bytes.each_byte.reduce(2_166_136_261) { |hash, byte| ((hash ^ byte) * 16_777_619) & ((1 << 60) - 1) }
        return [nil, 'snapshot Hash cached key hash disagrees with String bytes'] unless object['key_hashes'][index] == code
        return [nil, 'snapshot Hash contains duplicate String keys'] if fields.key?(literal)
        fields[literal] = snapshot_field_fact(encoded_value)
      end
      [ {'unknown' => false, 'snapshot_hash' => true, 'required_fields' => fields, 'optional_fields' => {},
          'value_fact' => unknown('type', 'snapshot Hash value type is unknown'), 'default_fact' => default_fact,
          'default_nil' => default_nil, 'default_proc_nil' => true, 'default_mode' => 'value',
          'string_keys' => true, 'compare_by_identity' => false}, nil ]
    end
    def immediate_integer(op, args)
      if op == 'LOADI__1' && args.length == 1
        -1
      elsif op =~ /\ALOADI_([0-7])\z/ && args.length == 1
        Regexp.last_match(1).to_i
      elsif op == 'LOADI8' && args.length == 2 && args[1].is_a?(Integer) && args[1].between?(0, 0xff)
        args[1]
      elsif op == 'LOADINEG' && args.length == 2 && args[1].is_a?(Integer) && args[1].between?(0, 0xff)
        -args[1]
      elsif op == 'LOADI16' && args.length == 2 && args[1].is_a?(Integer) && args[1].between?(-0x8000, 0xffff)
        value = args[1] & 0xffff
        value >= 0x8000 ? value - 0x10000 : value
      elsif op == 'LOADI32' && args.length == 3 && args[1].is_a?(Integer) && args[2].is_a?(Integer) &&
          args[1].between?(-0x8000, 0xffff) && args[2].between?(-0x8000, 0xffff)
        value = ((args[1] & 0xffff) << 16) | (args[2] & 0xffff)
        value >= 0x80000000 ? value - 0x100000000 : value
      end
    end
    # AREF is an assignment-destructuring storage read, not Array#[] dispatch.
    # vm_collection_parity.wat::$vm_assignment_ref branches on the runtime
    # array tag, calls app_array_get for that arm, and otherwise returns the
    # source only for index zero (Nil for every other index). Keep source
    # arrays open unless their current heap row or immutable captured row
    # proves the selected element.
    def assignment_ref_result(source, index, heap, id, ins)
      values = []
      unknowns = Array(source['unknowns']).dup
      nil_fact = known([{'class' => 'NilClass', 'kind' => 'instance'}])
      source_values = Array(source['values'])
      if source_values.empty? && unknowns.empty?
        unknowns << {'kind' => 'type', 'reason' => "IREP #{id} pc #{ins['pc']}: AREF source has no exact value alternatives"}
      end

      source_values.each do |value|
        unless exact_assignment_ref_source?(value)
          unknowns << {'kind' => 'type', 'reason' => "IREP #{id} pc #{ins['pc']}: AREF source class/tag identity is not exact"}
          next
        end

        unless value['kind'] == 'array'
          selected = index.zero? ? known([value]) : nil_fact
          values.concat(selected['values'])
          unknowns.concat(selected['unknowns'])
          next
        end

        unless heap.is_a?(Hash) && heap['unknown'] != true
          unknowns << {'kind' => 'type', 'reason' => "IREP #{id} pc #{ins['pc']}: AREF array heap state is unknown"}
          next
        end
        identity = heap_identity(value)
        shape = identity && heap.fetch('arrays', {})[identity]
        selected = nil
        if shape
          selected = assignment_ref_array_shape_fact(shape, index, nil_fact)
        elsif host_codec_tree_pristine?(value, heap)
          # Successful Host JSON arrays contain only descendants of the same
          # recursively bounded codec tree. Their element identities and
          # lengths remain unknown; include Nil for the unsigned AREF miss arm.
          selected = query_join(host_json_codec_value_fact(tree_token: value['codec_tree_token']), nil_fact)
        elsif value['object_id'].is_a?(Integer)
          shape, = snapshot_array_shape(value)
          selected = shape && assignment_ref_array_shape_fact(shape, index, nil_fact)
        end
        if selected
          values.concat(selected['values'])
          unknowns.concat(selected['unknowns'])
        else
          unknowns << {'kind' => 'type', 'reason' => "IREP #{id} pc #{ins['pc']}: AREF Array element shape is not closed for this receiver"}
        end
      end

      {'values' => values.uniq, 'unknowns' => unknowns.uniq}
    rescue StandardError => error
      unknown('type', "IREP #{id} pc #{ins['pc']}: AREF proof failed safely (#{error.class})")
    end

    def assignment_ref_array_shape_fact(shape, index, nil_fact)
      return unless shape.is_a?(Hash)
      fields = shape['fields']
      if shape['unknown'] != true && fields.is_a?(Array)
        return unless fields.all? { |field| field.is_a?(Hash) && field['values'].is_a?(Array) && field['unknowns'].is_a?(Array) }
        return index < fields.length ? fields[index] : nil_fact
      end
      element = shape['element_fact']
      if shape['element_fact_closed'] == true && element.is_a?(Hash) &&
          element['values'].is_a?(Array) && !element['values'].empty? && element['unknowns'] == []
        return query_join(element, nil_fact)
      end
      nil
    end

    def exact_assignment_ref_source?(value)
      return false unless value.is_a?(Hash) && value['class'].is_a?(String) &&
        value['class_upper_bound'] != true && @classes[value['class']].is_a?(Hash)
      klass = value['class']
      kind = value['kind']
      expected = {'Array' => 'array', 'Hash' => 'hash', 'String' => 'string'}[klass]
      if expected
        return false unless kind == expected || (klass == 'String' && kind == 'instance')
      elsif kind == 'array' || kind == 'hash' || kind == 'string'
        return false
      end
      return false unless %w[array hash string instance class method_value method_proc].include?(kind)
      if kind == 'instance'
        return false unless assignment_ref_array_subclass?(klass) == false
      end

      if value.key?('host_json_codec_class')
        return false unless value['host_json_codec_class'] == klass && host_json_codec_metadata_valid? &&
          host_codec_value_fact?(value)
      elsif %w[NilClass TrueClass FalseClass].include?(klass)
        return false unless kind == 'instance' && !%w[object_id allocation_id fresh_instance].any? { |field| value.key?(field) }
      elsif klass == 'Integer'
        return false unless kind == 'instance' && immediate_integer_fact?(value)
      elsif klass == 'Array'
        row = @classes['Array']
        # AREF reads the VM Array storage tag directly; it does not dispatch
        # Array#[] or Array#to_ary. Reopening the base class can change those
        # selectors without changing an exact base Array object's physical
        # storage. Keep the builtin/tag/object-id checks, but do not reject an
        # otherwise exact storage source merely because its method table was
        # reopened.
        return false unless row['builtin'] == true && row['module'] != true && !row.key?('native_base')
      end

      if value.key?('object_id')
        object_id = value['object_id']
        return false unless object_id.is_a?(Integer) && !@duplicate_object_ids.include?(object_id)
        object = @objects[object_id]
        return false unless object.is_a?(Hash) && object['id'] == object_id
        if kind == 'class'
          return false unless object['kind'] == 'ClassRef' && object['name'] == klass
        else
          expected_object_kind = {'string' => 'String', 'array' => 'Array', 'hash' => 'Hash'}.fetch(kind, 'Instance')
          object_class = object['class'] || {'String' => 'String', 'Array' => 'Array', 'Hash' => 'Hash'}[expected_object_kind]
          return false unless object['kind'] == expected_object_kind && object_class == klass
        end
      end
      return false if kind == 'array' && klass != 'Array'
      true
    rescue StandardError
      false
    end

    # Array subclasses can carry the runtime Array storage tag even when a
    # snapshot path supplied a generic Instance fact. Refuse that ambiguous
    # scalar arm unless the class's superclass chain proves it is not Array.
    def assignment_ref_array_subclass?(klass)
      current = klass
      seen = Set.new
      loop do
        return true if current == 'Array'
        return nil unless current.is_a?(String) && seen.add?(current)
        row = @classes[current]
        return nil unless row.is_a?(Hash)
        parent_id = row['super']
        return false unless parent_id
        parents = @classes.filter_map { |name, metadata| name if metadata['id'] == parent_id }
        return nil unless parents.one?
        current = parents.first
      end
    rescue StandardError
      nil
    end

    def snapshot_array_shape(value)
      object_id = value['object_id']
      return [nil, 'snapshot Array object id is missing or duplicated'] unless object_id.is_a?(Integer) && !@duplicate_object_ids.include?(object_id)
      object = @objects[object_id]
      return [nil, 'snapshot Array object identity is missing or malformed'] unless object.is_a?(Hash) && object['id'] == object_id
      return [nil, nil] unless object['kind'] == 'Array'
      return [nil, 'snapshot Array class is not exact base Array'] unless (object['class'].nil? || object['class'] == 'Array') &&
        @classes.dig('Array', 'builtin') == true
      elements = object['elements']
      return [nil, 'snapshot Array elements are missing or exceed the shape bound'] unless elements.is_a?(Array) && elements.length <= MAX_OUTCOME_HEAP_ROWS
      fields = elements.map { |encoded| snapshot_field_fact(encoded) }
      return [nil, 'snapshot Array fields contain malformed value facts'] unless fields.all? do |field|
        field.is_a?(Hash) && field['values'].is_a?(Array) && field['unknowns'].is_a?(Array)
      end
      [{'unknown' => false, 'snapshot_array' => true, 'fields' => fields}, nil]
    rescue StandardError
      [nil, 'snapshot Array shape validation failed safely']
    end

    def query_index_get(receiver, key_fact, heap, id, ins, world)
      reason = "IREP #{id} pc #{ins['pc']}: GETIDX input does not have a proven hash lookup fact"
      unknown_world = unknown('dispatch_world', reason)
      unless receiver['unknowns'].empty? && receiver['values'].one? && key_fact['unknowns'].empty? && key_fact['values'].one? &&
          heap && !heap['unknown']
        site = {'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
          'receiver_unknowns' => receiver['unknowns'], 'candidate_target_mappings' => [],
          'dispatch_unknowns' => [{'kind' => 'dispatch_world', 'reason' => reason}], 'world_in' => world,
          'world_effect' => unknown_world, 'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], receiver, world].to_json)[0, 16],
          'lookup_path' => 'GETIDX unsupported receiver/key or unknown world'}
        record_site(site)
        return {'value' => unknown('type', reason), 'world' => unknown_world, 'unknown' => true, 'reason' => reason, 'unknown_kind' => 'dispatch_world', 'heap_unknown' => true}
      end
      value = receiver['values'].first
      key_value = key_fact['values'].first
      if key_value['kind'] == 'string' && !key_value['literal'].is_a?(String)
        saved_literal = saved_string_key_literal(key_value, heap, world)
        key_value = key_value.merge('literal' => saved_literal) if saved_literal
      end
      if value['kind'] == 'array' && key_value['class'] == 'Integer' && immediate_integer_fact?(key_value)
        unless native_array_index_selected?(receiver, key_fact, world, argc: 1)
          reason = "IREP #{id} pc #{ins['pc']}: Array GETIDX cannot use the native Array#[] result arm without exact lookup selection"
          record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
            'receiver_unknowns' => [], 'candidate_target_mappings' => [],
            'dispatch_unknowns' => [{'kind' => 'dispatch_world', 'reason' => reason}], 'world_in' => world,
            'world_out' => unknown_world, 'world_effect' => unknown_world,
            'lookup_path' => 'Array GETIDX requires the selected native Array#[] lookup arm',
            'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], value, key_value, world].to_json)[0, 16]})
          return {'value' => unknown('type', reason), 'world' => unknown_world, 'unknown' => true,
            'reason' => reason, 'unknown_kind' => 'dispatch_world', 'heap_unknown' => true}
        end
        identity = heap_identity(value)
        array = identity && heap.fetch('arrays', {})[identity]
        index = key_value['integer_literal']
        if array && array['element_fact'] && array['element_fact']['unknowns'].empty?
          element = array['element_fact']
          # The dynamic length may place an exact nonnegative index past the
          # end, where Array#[] returns nil. Preserve both normal result types.
          value_fact = query_join(element, known([{'class' => 'NilClass', 'kind' => 'instance'}]))
          record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
            'receiver_unknowns' => [], 'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world,
            'world_out' => world, 'world_effect' => world, 'lookup_path' => 'Array dynamic element summary',
            'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, index, world].to_json)[0, 16]})
          return {'value' => value_fact, 'world' => world, 'unknown' => false}
        end
        if array && !array['unknown'] && array['fields'].is_a?(Array) && index.is_a?(Integer)
          normalized = index.negative? ? array['fields'].length + index : index
          if normalized >= 0 && normalized < array['fields'].length
            record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
              'receiver_unknowns' => [], 'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world,
              'world_out' => world, 'world_effect' => world, 'lookup_path' => 'Array immediate integer index',
              'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, index, world].to_json)[0, 16]})
            return {'value' => array['fields'][normalized], 'world' => world, 'unknown' => false}
          end
          return {'value' => known([{'class' => 'NilClass', 'kind' => 'instance'}]), 'world' => world, 'unknown' => false}
        end
        if array && !array['unknown'] && array['fields'].is_a?(Array)
          slots = array['fields'].dup
          slots << known([{'class' => 'NilClass', 'kind' => 'instance'}])
          value_fact = slots.reduce { |left, right| query_join(left, right) } || known([{'class' => 'NilClass', 'kind' => 'instance'}])
          record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
            'receiver_unknowns' => [], 'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world,
            'world_out' => world, 'world_effect' => world, 'lookup_path' => 'Array immediate Integer index with finite shape',
            'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, key_value, world].to_json)[0, 16]})
          return {'value' => value_fact, 'world' => world, 'unknown' => false}
        end
        if (projection_fact = array_projection_index_result(value, key_value))
          record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
            'receiver_unknowns' => [], 'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world,
            'world_out' => world, 'world_effect' => world, 'lookup_path' => 'Array compiler NORMAL element upper bound',
            'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], value, key_value, world].to_json)[0, 16]})
          return {'value' => projection_fact, 'world' => world, 'unknown' => false}
        end
        reason = "IREP #{id} pc #{ins['pc']}: Array element shape is unknown"
        record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
          'receiver_unknowns' => [], 'candidate_target_mappings' => [],
          'dispatch_unknowns' => [{'kind' => 'heap', 'reason' => reason}], 'world_in' => world,
          'world_out' => unknown_world, 'world_effect' => unknown_world, 'lookup_path' => 'Array immediate integer index with unknown element shape',
          'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], value, key_value, world].to_json)[0, 16]})
        return {'value' => unknown('heap', reason), 'world' => unknown_world, 'unknown' => true, 'reason' => reason,
          'unknown_kind' => 'heap', 'heap_unknown' => true}
      end
      unless value['kind'] == 'hash' && value['class'] == 'Hash' && value['class_upper_bound'] != true &&
          key_value['class'] == 'String' && %w[instance string].include?(key_value['kind']) &&
          key_value['class_upper_bound'] != true && key_value['literal'].is_a?(String)
        reason = "IREP #{id} pc #{ins['pc']}: GETIDX receiver/key kind is unsupported"
        record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
          'receiver_unknowns' => receiver['unknowns'], 'candidate_target_mappings' => [],
          'dispatch_unknowns' => [{'kind' => 'dispatch_world', 'reason' => reason}], 'world_in' => world,
          'world_out' => unknown_world, 'world_effect' => unknown_world, 'lookup_path' => 'GETIDX unsupported receiver/key kind',
          'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], receiver, key_fact, world].to_json)[0, 16]})
        return {'value' => unknown('type', reason), 'world' => unknown_world, 'unknown' => true, 'reason' => reason, 'unknown_kind' => 'dispatch_world', 'heap_unknown' => true}
      end
      identity = heap_identity(value)
      shape = identity && heap.fetch('hashes', {})[identity]
      if !shape && identity && value['object_id'].is_a?(Integer)
        saved_object = @objects[value['object_id']]
        if saved_object && saved_object['kind'] == 'Hash'
          shape, snapshot_error = snapshot_hash_shape(value)
          unless shape
            reason = "IREP #{id} pc #{ins['pc']}: #{snapshot_error || 'saved Hash shape is unavailable'}"
            record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
              'receiver_unknowns' => [], 'candidate_target_mappings' => [],
              'dispatch_unknowns' => [{'kind' => 'heap', 'reason' => reason}], 'world_in' => world,
              'world_out' => unknown('dispatch_world', reason), 'world_effect' => unknown('dispatch_world', reason),
              'lookup_path' => 'saved Hash shape rejected',
              'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, key_value, world].to_json)[0, 16]})
            return {'value' => unknown('heap', reason), 'world' => unknown('dispatch_world', reason), 'unknown' => true,
              'reason' => reason, 'unknown_kind' => 'heap', 'heap_unknown' => true}
          end
          # Seed this context-local heap once. An unknown joined/mutated shape
          # remains present and is never reconstructed from the saved row.
          heap['hashes'][identity] = shape
        end
      end
      key = key_value['literal']
      field_fact = shape && !shape['unknown'] && shape.fetch('required_fields', {})[key]
      # Full-direct Hash lookup hashes/equates physical String keys with the
      # runtime byte helpers, bypassing Ruby String#hash/eql? dispatch.
      native_keys = world['unknowns'].empty? && shape && shape['string_keys'] &&
        %w[instance string].include?(key_value['kind']) && key_value['class'] == 'String' && key_value['class_upper_bound'] != true &&
        (key_value['kind'] == 'string' || key_value['literal'].is_a?(String))
      if native_keys && shape && shape['snapshot_hash'] == true && !field_fact && native_hash_default_selected?(value, shape, world)
        result_fact = shape.fetch('default_fact', known([{'class' => 'NilClass', 'kind' => 'instance'}]))
        record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
          'receiver_unknowns' => [], 'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world,
          'world_out' => world, 'world_effect' => world, 'lookup_path' => 'saved Hash exact String-key miss with nil value default',
          'result_values' => result_fact['values'], 'result_unknowns' => result_fact['unknowns'],
          'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, key, world].to_json)[0, 16]})
        return {'value' => result_fact, 'world' => world, 'unknown' => false}
      end
      if native_keys && shape && shape['fresh_literal_hash'] == true && !field_fact && native_hash_default_selected?(value, shape, world)
        # A fresh one-pair literal has an exact key set. If this exact String
        # literal is absent, Hash#[] takes the known nil default without a
        # Ruby callback; do not join in the sole stored value as a possible hit.
        result_fact = shape.fetch('default_fact', known([{'class' => 'NilClass', 'kind' => 'instance'}]))
        record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
          'receiver_unknowns' => [], 'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world,
          'world_out' => world, 'world_effect' => world, 'lookup_path' => 'fresh literal Hash exact String-key miss with nil value default',
          'result_values' => result_fact['values'], 'result_unknowns' => result_fact['unknowns'],
          'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, key, world].to_json)[0, 16]})
        return {'value' => result_fact, 'world' => world, 'unknown' => false}
      end
      if field_fact && native_keys
        record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
          'receiver_unknowns' => [], 'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world,
          'world_out' => world, 'world_effect' => world, 'lookup_path' => 'Hash native key hit (required input field)',
          'result_values' => field_fact['values'], 'result_unknowns' => field_fact['unknowns'],
          'input_contract_provenance' => value['input_contract_provenance'],
          'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, key, world].to_json)[0, 16]})
        return {'value' => field_fact, 'world' => world, 'unknown' => false}
      end
      if native_keys && shape && !shape['unknown'] && native_hash_default_selected?(value, shape, world)
        hit_fact = shape.fetch('optional_fields', {})[key] || shape['value_fact'] || unknown('type', 'Hash value type is untyped')
        result_fact = query_join(hit_fact, known([{'class' => 'NilClass', 'kind' => 'instance'}]))
        record_site({'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
          'receiver_unknowns' => [], 'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world,
          'world_out' => world, 'world_effect' => world,
          'lookup_path' => 'Hash native key hit fact joined with stored nil default on possible miss',
          'result_values' => result_fact['values'], 'result_unknowns' => result_fact['unknowns'],
          'input_contract_provenance' => value['input_contract_provenance'],
          'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, key, world].to_json)[0, 16]})
        return {'value' => result_fact, 'world' => world, 'unknown' => false}
      end
      if !native_keys
        reason = "IREP #{id} pc #{ins['pc']}: String hash/eql? path for native Hash lookup is not proven"
      elsif !field_fact && native_keys && shape && !shape['unknown'] && !native_hash_default_selected?(value, shape, world)
        reason = "IREP #{id} pc #{ins['pc']}: Hash#default dispatch or nil-default state is not proven"
      elsif !field_fact
        reason = "IREP #{id} pc #{ins['pc']}: key #{key.inspect} is not proven present; Hash#default/miss dispatch is unresolved"
      else
        reason = "IREP #{id} pc #{ins['pc']}: Hash input shape is unavailable"
      end
      site = {'irep' => id, 'pc' => ins['pc'], 'method' => '[]', 'receiver_values' => receiver['values'],
        'receiver_unknowns' => [], 'candidate_target_mappings' => [],
        'dispatch_unknowns' => [{'kind' => 'dispatch_world', 'reason' => reason}], 'world_in' => world,
        'world_effect' => unknown('dispatch_world', reason), 'lookup_path' => 'Hash native get may miss and call default',
        'input_contract_provenance' => value['input_contract_provenance'],
        'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], identity, key, world].to_json)[0, 16]}
      record_site(site)
      {'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason), 'unknown' => true,
       'reason' => reason, 'unknown_kind' => 'dispatch_world', 'heap_unknown' => true}
    end
    def heap_read(heap, receiver, field, id, pc)
      unless heap && !heap['unknown'] && receiver['unknowns'].empty? && !receiver['values'].empty?
        return unknown('heap', "IREP #{id} pc #{pc}: ivar receiver or heap state is unknown")
      end
      facts = receiver['values'].map do |value|
        identity = heap_identity(value)
        next unknown('heap', "IREP #{id} pc #{pc}: receiver identity is unavailable for #{field}") unless identity
        key = [identity, field]
        next heap['fields'][key] if heap['fields'].key?(key)
        next known([{'class' => 'NilClass', 'kind' => 'instance'}]) if heap.fetch('fresh_nil_ivars', {}).key?(identity)
        object = value['object_id'].is_a?(Integer) && @objects[value['object_id']]
        if value['kind'] == 'class'
          snapshot_class_ivar_fact(value, field, id, pc)
        else
          ivars = object && object['ivars']
          if ivars.is_a?(Hash) && ivars.key?(field)
            snapshot_field_fact(ivars[field])
          elsif saved_instance_has_complete_ivars?(value, object)
            # MRuby GETIV returns nil when an instance has no entry for the
            # requested ivar.  Only use that default when the receiver resolves
            # to one unambiguous saved guest Instance with an explicit ivar
            # map and a normal, non-native class layout.
            known([{'class' => 'NilClass', 'kind' => 'instance'}])
          else
            unknown('heap', "IREP #{id} pc #{pc}: #{identity}.#{field} has no saved or written fact")
          end
        end
      end
      facts.reduce { |left, right| query_join(left, right) } || unknown('heap', "IREP #{id} pc #{pc}: empty ivar receiver set")
    end
    def saved_instance_has_complete_ivars?(value, object)
      return false unless value['kind'] == 'instance' && value['class'].is_a?(String) &&
        value['class_upper_bound'] != true && value['object_id'].is_a?(Integer)
      return false if @duplicate_object_ids.include?(value['object_id'])
      return false unless object.is_a?(Hash) && object['id'] == value['object_id'] &&
        object['kind'] == 'Instance' && object['class'] == value['class']
      ivars = object['ivars']
      return false unless ivars.is_a?(Hash) && ivars.keys.all? { |name| name.is_a?(String) && name.start_with?('@') }
      metadata = @classes[value['class']]
      metadata.is_a?(Hash) && metadata['builtin'] != true && metadata['module'] != true &&
        metadata['reopened'] != true && !metadata.key?('native_base')
    end
    def query_hash_allocation_repeats?(id, chain)
      ([id] + chain.filter_map { |frame| frame['irep'] }).any? { |irep| irep_has_backedge?(irep) }
    end
    def closed_single_string_hash_literal_shape(key_fact, value_fact, world, heap)
      return unless world.is_a?(Hash) && world['unknowns'] == [] && world['values'].is_a?(Array) && !world['values'].empty?
      return unless heap.is_a?(Hash) && heap['unknown'] == false &&
        %w[fields hashes arrays fresh_nil_ivars].all? { |name| heap[name].is_a?(Hash) }
      return unless key_fact.is_a?(Hash) && key_fact['unknowns'] == [] && key_fact['values'].is_a?(Array) && key_fact['values'].one?
      key = key_fact['values'].first
      return unless key.is_a?(Hash) && key['class'] == 'String' && key['kind'] == 'instance' &&
        key['class_upper_bound'] != true && key['literal'].is_a?(String) && key['string_mode'] == 'utf8' &&
        !%w[object_id allocation_id fresh_string].any? { |name| key.key?(name) }
      return unless closed_hash_string_key_callback?(key, 'hash') && closed_hash_string_key_callback?(key, 'eql?')
      hash_class = @classes['Hash']
      return unless hash_class.is_a?(Hash) && hash_class['builtin'] == true &&
        hash_class['reopened'] != true && hash_class['module'] != true
      return unless value_fact.is_a?(Hash) && value_fact['values'].is_a?(Array) && value_fact['unknowns'].is_a?(Array)
      nil_fact = known([{'class' => 'NilClass', 'kind' => 'instance'}])
      {'unknown' => false, 'fresh_literal_hash' => true,
       'required_fields' => {key['literal'] => value_fact}, 'optional_fields' => {},
       'value_fact' => value_fact, 'default_fact' => nil_fact,
       'default_nil' => true, 'default_proc_nil' => true, 'default_mode' => 'value',
       'string_keys' => true, 'compare_by_identity' => false}
    rescue StandardError
      nil
    end

    # Only compiler-owned NORMAL projections create this metadata. It records
    # element type/known fixed length, never a storage identity. Use it only
    # while the heap is known (the caller checks that first), so any possible
    # intervening mutation invalidates the read.
    def array_projection_index_result(value, key_value)
      element = array_projection_element_fact(value)
      return nil unless element && key_value.is_a?(Hash) && immediate_integer_fact?(key_value)

      length = value['array_length_literal']
      index = key_value['integer_literal']
      if length.is_a?(Integer) && length >= 0 && index.is_a?(Integer)
        normalized = index.negative? ? length + index : index
        return normalized >= 0 && normalized < length ? element : known([{'class' => 'NilClass', 'kind' => 'instance'}])
      end

      query_join(element, known([{'class' => 'NilClass', 'kind' => 'instance'}]))
    rescue StandardError
      nil
    end

    def array_projection_element_fact(value)
      return nil unless value.is_a?(Hash) && value['class'] == 'Array' && value['kind'] == 'array' &&
        value['class_upper_bound'] != true && value['fresh_instance'] == true
      types = value['array_element_upper_bound']
      return nil unless types.is_a?(String) && !types.empty?
      classes = types.split('|', -1)
      return nil unless classes.uniq.length == classes.length && classes.all? do |klass|
        %w[Boolean Integer String Symbol NilClass].include?(klass)
      end
      facts = classes.flat_map do |klass|
        case klass
        when 'Boolean' then %w[TrueClass FalseClass].map { |name| {'class' => name, 'kind' => 'instance'} }
        when 'Integer' then [{'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true}]
        when 'String' then [{'class' => 'String', 'kind' => 'string'}]
        when 'Symbol' then [{'class' => 'Symbol', 'kind' => 'instance'}]
        when 'NilClass' then [{'class' => 'NilClass', 'kind' => 'instance'}]
        end
      end
      known(facts)
    rescue StandardError
      nil
    end
    def closed_hash_string_key_callback?(value, selector)
      return false unless @snapshot['builtin_semantics'] == 'sealed-core-v1' &&
        NativeEquality::OWNERS.fetch(selector, []).include?('String')
      metadata = @classes['String']
      return false unless metadata.is_a?(Hash) && metadata['builtin'] == true &&
        metadata['reopened'] != true && metadata['module'] != true && !metadata.key?('native_base')
      ancestry, error = validated_lookup_ancestry('String')
      return false if error || ancestry.empty? || ancestry.first != 'String'
      return false unless lookup_receiver(value, selector) == []
      ancestry.each do |owner|
        row = @classes[owner] || {}
        key = "#{owner}##{selector}"
        return false unless public_dispatch_entry?(owner, selector)
        return false if row['reopened'] == true || !Array(row['prepends']).empty?
        return false if @methods.key?(key) || @core_methods.key?(key) ||
          @snapshot.fetch('method_closures', {}).key?(key) ||
          @snapshot.fetch('aot_lookup_methods', @methods).key?(key) ||
          @snapshot.fetch('method_native_aliases', {}).key?(key)
        return false if Array(row['undefined_methods']).include?(selector) ||
          Array(row['removed_native_methods']).include?(selector)
      end
      true
    rescue StandardError
      false
    end
    def snapshot_field_fact(encoded)
      case encoded
      when Integer
        fact = {'class' => 'Integer', 'kind' => 'instance'}
        if encoded.between?(-(1 << 60), (1 << 60) - 1)
          fact['integer_literal'] = encoded
          fact['immediate_integer'] = true
        end
        known([fact])
      when NilClass then known([{'class' => 'NilClass', 'kind' => 'instance'}])
      when TrueClass then known([{'class' => 'TrueClass', 'kind' => 'instance'}])
      when FalseClass then known([{'class' => 'FalseClass', 'kind' => 'instance'}])
      when Hash
        if encoded.key?('symbol') && encoded['symbol'].is_a?(Integer)
          name = @snapshot.fetch('symbols', []).find { |entry| entry['id'] == encoded['symbol'] }&.fetch('name', nil)
          name ? known([{'class' => 'Symbol', 'kind' => 'instance', 'literal' => name}]) : unknown('heap', 'saved ivar symbol is absent')
        elsif encoded.key?('ref') && (object = @objects[encoded['ref']])
          if object['kind'] == 'ClassRef' && object['name'] && @classes.key?(object['name'])
            known([{'class' => object['name'], 'kind' => 'class', 'object_id' => object['id']}])
          elsif %w[Instance Hash Array String].include?(object['kind'])
            klass = object['class'] || object['kind']
            object_kind = object['kind'] == 'Instance' ? 'instance' : object['kind'].downcase
            known([{'class' => klass, 'kind' => object_kind, 'object_id' => object['id']}])
          else
            unknown('heap', "saved ivar references unsupported object kind #{object['kind']}")
          end
        else
          unknown('heap', 'saved ivar value encoding is unsupported')
        end
      else
        unknown('heap', "saved ivar value class #{encoded.class} is unsupported")
      end
    end
    def snapshot_class_ivar_fact(value, field, id, pc)
      name = value['class']
      klass = @classes[name]
      return unknown('heap', "IREP #{id} pc #{pc}: ClassRef metadata for #{name} is missing") unless klass
      class_id = klass['id']
      descriptors = @classes.select { |_class_name, descriptor| descriptor['id'] == class_id }
      unless class_id.is_a?(Integer) && descriptors.keys == [name]
        return unknown('heap', "IREP #{id} pc #{pc}: ClassRef class-id/name mapping for #{name} is ambiguous")
      end
      refs = @objects.values.select { |object| object['kind'] == 'ClassRef' && object['name'] == name }
      descriptor_ivars = klass.fetch('ivars', {})
      descriptor_has_field = descriptor_ivars.key?(field)
      refs.each do |object|
        ivars = object.fetch('ivars', {})
        next unless ivars.key?(field)
        unless descriptor_has_field && ivars[field].to_json == descriptor_ivars[field].to_json
          return unknown('heap', "IREP #{id} pc #{pc}: ClassRef row conflicts with class descriptor for #{name}.#{field}")
        end
      end
      return unknown('heap', "IREP #{id} pc #{pc}: #{name}.#{field} has no saved class-descriptor ivar fact") unless descriptor_has_field
      snapshot_field_fact(descriptor_ivars[field])
    end
    def heap_write(heap, receiver, field, value, id, pc)
      unless field.is_a?(String) && field.match?(/\A@[A-Za-z_]\w*\z/) && !heap['unknown'] && receiver['unknowns'].empty? && receiver['values'].one? && %w[instance hash array string class].include?(receiver['values'].first['kind']) && (identity = heap_identity(receiver['values'].first))
        reason = "IREP #{id} pc #{pc}: SETIV receiver is not one exact object identity"
        @query_fallback ||= reason
        return heap_unknown(reason)
      end
      value_record = receiver['values'].first
      saved_object = value_record['object_id'].is_a?(Integer) && @objects[value_record['object_id']]
      class_metadata = value_record['kind'] == 'class' && @classes[value_record['class']]
      if value_record['kind'] == 'class' && (!class_metadata || saved_object && (saved_object['kind'] != 'ClassRef' || saved_object['name'] != value_record['class']))
        reason = "IREP #{id} pc #{pc}: ClassRef identity metadata is ambiguous"
        @query_fallback ||= reason
        return heap_unknown(reason)
      end
      frozen = value_record.key?('frozen') ? value_record['frozen'] : saved_object&.fetch('frozen', nil)
      frozen = class_metadata['frozen'] if frozen.nil? && class_metadata && class_metadata.key?('frozen')
      unless frozen == false
        reason = "IREP #{id} pc #{pc}: SETIV frozen/mutability state is not proven false"
        @query_fallback ||= reason
        return heap_unknown(reason)
      end
      updated = heap_copy(heap)
      updated['fields'][[identity, field]] = value
      if %w[fields hashes arrays fresh_nil_ivars codec_trees].sum { |key| updated.fetch(key, {}).length } > MAX_OUTCOME_HEAP_ROWS
        reason = "IREP #{id} pc #{pc}: heap write exceeded the #{MAX_OUTCOME_HEAP_ROWS}-row widening bound"
        @query_fallback ||= reason
        @unknowns << {'kind' => 'heap', 'reason' => reason, 'at' => 'heap write'}
        return heap_unknown(reason)
      end
      updated
    end
    def heap_mark_unknown(heap, reason)
      heap_unknown(reason)
    end
    def join(left, right)
      {'values' => (left['values'] + right['values']).uniq,
       'unknowns' => (left['unknowns'] + right['unknowns']).uniq}
    end
    def fact_key(fact) = [fact['values'].sort_by(&:to_s), fact['unknowns'].sort_by(&:to_s)]
    def result(fallback)
      fallback ||= @query_fallback
      if fallback.nil?
        unresolved_context = @contexts.values.any? do |context|
          Array(context['outcomes']).any? do |outcome|
            outcome['family'] == 'UNKNOWN' ||
              (outcome['family'] == 'NORMAL' &&
                (outcome.dig('value', 'unknowns')&.any? || outcome.dig('world', 'unknowns')&.any? || outcome.dig('heap', 'unknown') == true)) ||
              (outcome['family'] == 'RAISE' &&
                (outcome.dig('value', 'unknowns')&.any? || outcome.dig('world', 'unknowns')&.any? || outcome.dig('heap', 'unknown') == true))
          end
        end
        fallback = 'one or more reachable contexts retain unresolved value, world, heap, or control outcomes' if unresolved_context
      end
      receiver_known = @sites.count { |site| site['receiver_unknowns'].empty? }
      dispatch_resolved = @sites.count { |site| site['dispatch_unknowns'].empty? }
      precise = @sites.count { |site| site['receiver_unknowns'].empty? && site['dispatch_unknowns'].empty? }
      {'version' => VERSION, 'query_finished' => fallback.nil?, 'fallback' => fallback,
       'retention_authorized' => false,
       'pruning_fallback' => 'retain all mappings and bodies; candidate targets are diagnostic only',
       'metrics' => {'contexts' => @contexts.length, 'queried_sites' => @sites.length,
         'receiver_known_sites' => receiver_known, 'dispatch_resolved_sites' => dispatch_resolved,
         'precise_sites' => precise, 'unknown_sites' => @sites.length - precise,
         'steps_used' => @steps, 'step_budget' => @step_budget},
       'unknowns' => @unknowns.uniq, 'sites' => @sites,
       'control_outcomes' => @control_outcomes.values.map(&:to_h),
       'rescue_checks' => @rescue_checks,
       'conversion_return_contracts' => @conversion_return_contracts.uniq,
       'standard_core_rbs' => {'status' => @core_rbs_catalog ? 'loaded' : 'unavailable',
         'version' => @core_rbs_catalog && @core_rbs_catalog['rbs_version'],
         'source_sha256' => @core_rbs_catalog && @core_rbs_catalog['source_sha256'],
         'catalog_sha256' => @core_rbs_catalog_sha256,
         'summary' => @core_rbs_catalog && @core_rbs_catalog['summary'],
         'body_mode' => @core_body_mode, 'retention_authorized' => false,
         'metrics' => @core_rbs_metrics, 'diagnostics' => @core_rbs_diagnostics.uniq}}
    end

    # Stage one treats the pinned standard-core RBS row as a NORMAL-return
    # boundary contract. This is independent of body/effect proof: only an
    # exact saved core mapping can supply the RBS owner, while current-world
    # selection remains a separate diagnostic. Unknown world/heap/control
    # outcomes are always kept open by the boundary transfer below.
    def saved_core_rbs_contract_for_call(receiver, selector, argc, arguments, block_send:,
      call_layout_supported:, op:, intrinsic_tagged:, fixed_annotation:, raise_proof:, targets:,
      dispatch_lookup_unknown:, dispatch_partial:, world:)
      return nil unless @core_rbs_catalog && selector.is_a?(String) &&
        !DYNAMIC_SENDS.include?(selector) && !WORLD_BARRIERS.include?(selector)
      return nil unless call_layout_supported && argc.is_a?(Integer) && argc >= 0
      return nil if intrinsic_tagged || fixed_annotation || raise_proof
      return nil unless %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(op)
      return nil unless receiver.is_a?(Hash) && receiver['unknowns'] == [] &&
        receiver['values'].is_a?(Array) && !receiver['values'].empty?

      per_owner = {}
      receiver['values'].each do |value|
        return nil unless value.is_a?(Hash) && value['class'].is_a?(String)
        selected = lookup_receiver(value, selector)
        return nil unless selected.is_a?(Array) && selected.one?
        key = selected.first
        return nil unless key.is_a?(String) && key.end_with?("##{selector}")
        owner = key.delete_suffix("##{selector}")
        target_id = @core_methods[key]
        return nil unless target_id.is_a?(Integer) && @dispatch_methods[key] == target_id &&
          (!@methods.key?(key) || @methods[key] == target_id) && @records.key?(target_id)
        return nil if @snapshot.fetch('method_closures', {}).key?(key) ||
          @snapshot.fetch('aot_lookup_methods', {}).key?(key) ||
          @snapshot.fetch('method_native_aliases', {}).key?(key)
        recorded_name = saved_method_original_name(key)
        return nil if recorded_name && recorded_name != selector
        recorded_owner = @snapshot.fetch('irep_owners', {})[target_id.to_s]
        return nil if recorded_owner && recorded_owner != owner
        return nil unless public_dispatch_entry?(owner, selector)
        owner_class = owner.sub(/\ASingletonClass:/, '')
        owner_metadata = @classes[owner_class]
        return nil unless @snapshot['builtin_semantics'] == 'sealed-core-v1' &&
          owner_metadata.is_a?(Hash) && owner_metadata['builtin'] == true
        return nil if Array(owner_metadata['undefined_methods']).include?(selector) ||
          Array(owner_metadata['removed_native_methods']).include?(selector)
        return nil unless core_mapping_available?(key)
        contract = @core_rbs_catalog.fetch('contracts', {})[key]
        return nil unless contract.is_a?(Hash)
        signature_types = saved_core_rbs_signature_return_types(contract, argc, arguments, block_send: block_send)
        selected_type = if signature_types && !signature_types.empty?
          rbs_shape_union(signature_types)
        else
          {'kind' => 'unknown'}
        end
        per_owner[key] ||= {'key' => key, 'target_id' => target_id, 'owner' => owner,
          'normal_type' => selected_type, 'sources' => contract['sources'],
          'signature_count' => contract['signature_count'], 'receivers' => []}
        per_owner[key]['receivers'] << value
      end

      entries = per_owner.values
      return nil if entries.empty?
      inferred_fact = standard_rbs_fact_union(entries.map do |entry|
        standard_rbs_fact(entry['normal_type'], entry['receivers'])
      end)
      supported_normal_type = query_fact_known?(inferred_fact)
      fact = if supported_normal_type
        inferred_fact
      else
        unknown('type', 'standard core RBS row has an untyped or unsupported NORMAL return shape')
      end
      exact_snapshot_lookup = world.is_a?(Hash) && world['unknowns'] == [] &&
        receiver['values'].none? { |value| value['class_upper_bound'] == true } &&
        !dispatch_lookup_unknown && !dispatch_partial &&
        targets.map(&:first).sort == entries.map { |entry| entry['key'] }.sort &&
        targets.all? { |key, target_id| per_owner[key] && per_owner[key]['target_id'] == target_id }
      {
        'normal_fact' => fact, 'normal_type' => rbs_shape_union(entries.map { |entry| entry['normal_type'] }),
        'supported_normal_type' => supported_normal_type,
        'entries' => entries, 'exact_snapshot_lookup' => exact_snapshot_lookup,
        'world_known' => world.is_a?(Hash) && world['unknowns'] == [],
        'nominal_receiver' => receiver['values'].any? { |value| value['class_upper_bound'] == true },
        'catalog_sha256' => @core_rbs_catalog_sha256,
        'source_sha256' => @core_rbs_catalog['source_sha256'],
        'rbs_version' => @core_rbs_catalog['rbs_version'],
        'provenance' => {'schema' => @core_rbs_catalog['schema'],
          'rbs_version' => @core_rbs_catalog['rbs_version'],
          'source_sha256' => @core_rbs_catalog['source_sha256'],
          'catalog_sha256' => @core_rbs_catalog_sha256,
          'entries' => entries.map do |entry|
            {'owner' => entry['owner'], 'selector' => selector, 'target_irep' => entry['target_id'],
              'normal_type' => entry['normal_type'], 'signature_count' => entry['signature_count'],
              'sources' => entry['sources']}
          end}
      }
    rescue StandardError
      nil
    end

    # Attach a native effect/control summary to an RBS boundary only when the
    # saved mapping is the current compiler's exact canonical native forwarder
    # and the existing query selector proves its native dispatch conditions.
    # RBS supplies the NORMAL upper bound; it supplies none of these effects.
    def saved_core_rbs_native_forwarder_for_call(contract, receiver, world, heap,
      argc:, block_send:, call_layout_unknown:)
      return nil unless contract.is_a?(Hash) && contract['supported_normal_type'] == true &&
        contract['exact_snapshot_lookup'] == true && contract['world_known'] == true &&
        contract['nominal_receiver'] == false
      return nil unless argc == 0 && block_send == false && call_layout_unknown == false
      entries = contract['entries']
      return nil unless entries.is_a?(Array) && entries.one?
      entry = entries.first
      return nil unless entry.is_a?(Hash) && entry['key'].is_a?(String) && entry['target_id'].is_a?(Integer)

      proof = @native_forwarder_summary.for_mapping(entry['key'], entry['target_id'])
      return nil unless proof
      target_record = @records[proof['target_irep']]
      target_instruction = target_record && Array(target_record['instructions'])[proof['operation_instruction_index']]
      return nil unless target_record && target_instruction && receiver.is_a?(Hash) &&
        receiver['unknowns'] == [] && receiver['values'].is_a?(Array) && !receiver['values'].empty?
      native_facts = receiver['values'].map do |value|
        value_fact = known([value])
        return nil unless core_string_operation_selected?(target_record, target_instruction,
          value_fact, world, argc: 0)
        core_string_operation_result(value_fact, proof['operation'], heap, world)
      end

      operation = proof['operation']
      return nil unless core_operation_effect_kind(operation) == :preserve
      return nil if CORE_OPERATION_OPEN_RAISE.include?(operation)

      native_fact = standard_rbs_fact_union(native_facts)
      return nil unless query_fact_known?(native_fact)
      {
        'proof' => proof,
        'operation' => operation,
        'normal_fact' => native_fact,
        'rbs_compatible' => saved_core_rbs_fact_satisfies?(native_fact, contract['normal_type'])
      }
    rescue StandardError
      nil
    end

    def saved_core_rbs_native_normal_fact(contract, native_forwarder, caller_id, pc, selector)
      compatible = native_forwarder.is_a?(Hash) && native_forwarder['rbs_compatible'] == true
      return {'fact' => native_forwarder['normal_fact'], 'compatible' => true,
        'projection_kind' => 'standard-rbs-compatible-native-fact'} if compatible

      @core_rbs_metrics['normal_type_mismatches'] += 1
      @core_rbs_diagnostics << {'kind' => 'rbs_normal_type_mismatch', 'irep' => caller_id,
        'pc' => pc, 'method' => selector,
        'expected' => contract['normal_type'], 'actual' => native_forwarder['normal_fact'],
        'applied_contract_anyway' => true, 'native_forwarder' => native_forwarder['proof']}
      {'fact' => contract['normal_fact'], 'compatible' => false,
        'projection_kind' => 'standard-rbs-mismatch-priority'}
    end

    def saved_core_rbs_signature_return_types(contract, argc, arguments, block_send:)
      signatures = Array(contract['signatures']).select do |signature|
        saved_core_rbs_signature_arity_compatible?(signature, argc, block_send: block_send)
      end
      return nil if signatures.empty?
      # Known arguments may rule out an overload, but an unknown or unsupported
      # argument shape never blocks the whole API contract: all remaining
      # arity-compatible returns are unioned conservatively.
      unless arguments.length == argc && arguments.all? { |fact| query_fact_known?(fact) }
        return signatures.map { |signature| signature['normal_type'] }
      end
      possible = signatures.reject do |signature|
        params = saved_core_rbs_signature_positionals(signature, argc)
        params && params.length == argc && arguments.zip(params).any? do |fact, expected|
          saved_core_rbs_fact_type_relation(fact, expected) == :no
        end
      end
      return nil if possible.empty?
      possible.map { |signature| signature['normal_type'] }
    end

    def saved_core_rbs_signature_arity_compatible?(signature, argc, block_send:)
      return false unless signature.is_a?(Hash) && !signature['signature_unhandled']
      return false if Array(signature['required_keywords']).any? || signature['rest_keywords'] == true
      required = Array(signature['required_positionals']).length + Array(signature['trailing_positionals']).length
      optional = Array(signature['optional_positionals']).length
      rest = signature['rest_positionals']
      return false if argc < required
      return false if rest.nil? && argc > required + optional
      return false if signature['block_required'] == true && !block_send
      true
    end

    def saved_core_rbs_signature_positionals(signature, argc)
      required = Array(signature['required_positionals'])
      optional = Array(signature['optional_positionals'])
      trailing = Array(signature['trailing_positionals'])
      rest = signature['rest_positionals']
      middle = argc - required.length - trailing.length
      return nil if middle.negative?
      optional_count = [middle, optional.length].min
      rest_count = middle - optional_count
      return nil if rest_count.positive? && rest.nil?
      required + optional.first(optional_count) + Array.new(rest_count, rest) + trailing
    rescue StandardError
      nil
    end

    def saved_core_rbs_fact_type_relation(fact, expected)
      return :unknown unless query_fact_known?(fact) && expected.is_a?(Hash)
      return :unknown if expected['kind'] == 'unknown' || expected['kind'] == 'self'
      values = fact['values']
      return :unknown if values.empty?
      relations = values.map do |value|
        saved_core_rbs_value_type_relation(value, expected)
      end
      return :yes if relations.all? { |relation| relation == :yes }
      return :no if relations.all? { |relation| relation == :no } &&
        values.none? { |value| value['class_upper_bound'] == true }
      :unknown
    rescue StandardError
      :unknown
    end

    def saved_core_rbs_value_type_relation(value, expected)
      case expected['kind']
      when 'boolean'
        %w[TrueClass FalseClass].include?(value['class']) ? :yes : :no
      when 'union'
        alternatives = Array(expected['members']).map do |member|
          saved_core_rbs_value_type_relation(value, member)
        end
        return :yes if alternatives.include?(:yes)
        return :no if alternatives.all? { |relation| relation == :no }
        :unknown
      when 'class'
        return :unknown unless expected['name'].is_a?(String) && value['class'].is_a?(String)
        if value['kind'] == 'class'
          return expected['name'] == 'Class' ? :yes : :no
        end
        relation = conversion_contract_subtype?(value['class'], expected['name'])
        return :yes if relation == true
        return :unknown if value['class_upper_bound'] == true || relation.nil?
        :no
      when 'self'
        :unknown
      else
        :unknown
      end
    end

    def rbs_shape_union(shapes)
      flattened = Array(shapes).flat_map do |shape|
        shape.is_a?(Hash) && shape['kind'] == 'union' ? Array(shape['members']) : [shape]
      end.uniq
      return {'kind' => 'unknown'} if flattened.empty? || flattened.any? do |shape|
        !shape.is_a?(Hash) || shape['kind'] == 'unknown'
      end
      return flattened.first if flattened.one?
      {'kind' => 'union', 'members' => flattened.sort_by(&:to_json)}
    rescue StandardError
      {'kind' => 'unknown'}
    end

    def standard_rbs_fact_union(facts)
      values = []
      Array(facts).each do |fact|
        return nil unless query_fact_known?(fact)
        values.concat(fact['values'])
      end
      return nil if values.empty?
      known(values)
    rescue StandardError
      nil
    end

    def standard_rbs_fact(shape, receivers)
      return nil unless shape.is_a?(Hash)
      case shape['kind']
      when 'boolean'
        boolean_fact([true, false])
      when 'class'
        klass = shape['name']
        return nil unless klass.is_a?(String)
        kind = case klass
        when 'NilClass', 'TrueClass', 'FalseClass' then 'instance'
        when 'String' then 'string'
        when 'Array' then 'array'
        when 'Hash' then 'hash'
        when 'Class' then 'class'
        else 'instance'
        end
        upper_bound = !%w[NilClass TrueClass FalseClass].include?(klass)
        known([{'class' => klass, 'kind' => kind, 'class_upper_bound' => upper_bound}])
      when 'self'
        values = Array(receivers).filter_map do |receiver|
          klass = receiver.is_a?(Hash) && receiver['class']
          next unless klass.is_a?(String)
          if receiver['kind'] == 'class'
            next {'class' => 'Class', 'kind' => 'class', 'class_upper_bound' => true}
          end
          kind = case klass
          when 'String' then 'string'
          when 'Array' then 'array'
          when 'Hash' then 'hash'
          else 'instance'
          end
          {'class' => klass, 'kind' => kind, 'class_upper_bound' => true}
        end
        values.empty? ? nil : known(values)
      when 'union'
        parts = Array(shape['members']).map { |member| standard_rbs_fact(member, receivers) }
        standard_rbs_fact_union(parts)
      else
        nil
      end
    rescue StandardError
      nil
    end

    def saved_core_rbs_boundary_outcomes(contract, reason)
      fact = contract.fetch('normal_fact')
      open_world = unknown('dispatch_world', reason)
      open_heap = heap_unknown(reason)
      projection = fact.dup
      [
        {'family' => 'NORMAL', 'value' => fact, 'world' => open_world, 'heap' => heap_copy(open_heap)},
        {'family' => 'UNKNOWN', 'may_normal' => true, 'may_nonlocal_return' => true,
          'normal_value_projection' => projection,
          'normal_projection_contract' => NORMAL_PROJECTION_OUTCOME_CONTRACT,
          'reason' => reason, 'value' => unknown('type', reason),
          'world' => open_world, 'heap' => heap_copy(open_heap)},
        {'family' => 'RAISE', 'status' => 1, 'value' => unknown('type', "#{reason}: exception value unmodeled"),
          'world' => open_world, 'heap' => heap_copy(open_heap)}
      ]
    end

    def apply_saved_core_rbs_contract_to_invocation(out, contract, site, caller_id, pc, callee_id:)
      return out unless out.is_a?(Hash) && contract.is_a?(Hash)
      return out unless contract['supported_normal_type'] == true
      expected = contract['normal_fact']
      outcomes = Array(out['outcomes']).map do |outcome|
        next outcome unless outcome.is_a?(Hash)
        if outcome['family'] == 'NORMAL'
          actual = outcome['value']
          if query_fact_known?(actual) && !saved_core_rbs_fact_satisfies?(actual, contract['normal_type'])
            @core_rbs_metrics['normal_type_mismatches'] += 1
            @core_rbs_diagnostics << {'kind' => 'rbs_normal_type_mismatch', 'irep' => caller_id,
              'pc' => pc, 'method' => site['method'], 'expected' => contract['normal_type'],
              'actual' => actual, 'applied_contract_anyway' => true}
          end
          outcome.merge('value' => expected)
        elsif status_zero_normal_projection?(outcome) ||
            (outcome['family'] == 'UNKNOWN' && outcome['may_normal'] == true &&
              saved_core_rbs_unknowns_are_status_zero_only?(out, callee_id))
          outcome.merge('normal_value_projection' => expected)
            .merge('normal_projection_contract' => NORMAL_PROJECTION_OUTCOME_CONTRACT)
        else
          outcome
        end
      end
      out = out.merge('outcomes' => outcomes)
      out = out.merge('value' => expected) if outcomes.any? { |outcome| outcome['family'] == 'NORMAL' }
      site['normal_return_projection'] = expected if outcomes.any? { |outcome| outcome['family'] == 'NORMAL' }
      site['normal_type_projection_kind'] = 'standard-rbs'
      site['standard_core_rbs_contract'] = contract['provenance']
      site['standard_core_rbs_body_analysis'] = 'analyzed; RBS NORMAL type applied after body inference'
      out
    rescue StandardError
      out
    end

    def saved_core_rbs_unknowns_are_status_zero_only?(out, id)
      return false unless out.is_a?(Hash) && out['normal_return_reached'] == true &&
        out['unknown_terminal_seen'] != true && out['normal_path_only'] != true
      record = @records[id]
      return false unless record.is_a?(Hash) && Array(record['catch_handlers']).empty?
      instructions = Array(record['instructions'])
      # These instructions can produce a nonlocal return/break or invoke a
      # block/callback. In that case a callee's RBS return type cannot be
      # attached to the arbitrary control payload carried by UNKNOWN.
      !instructions.any? do |instruction|
        %w[RETURN_BLK BREAK JMPUW BLKCALL SENDB SSENDB CALL SUPER].include?(instruction['op'])
      end
    rescue StandardError
      false
    end

    def saved_core_rbs_fact_satisfies?(fact, shape)
      return false unless query_fact_known?(fact)
      fact['values'].all? do |value|
        saved_core_rbs_value_type_relation(value, shape) == :yes
      end
    rescue StandardError
      false
    end

    def invoke(id, incoming, chain, depth, world, block_context = nil, loose_block: false, heap: nil)
      heap = heap_copy(heap)
      unless @records[id]
        reason = "IREP #{id}: missing IREP"
        @query_fallback ||= reason
        return {'value' => unknown('heap', reason), 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason), 'outcomes' => [{'family' => 'UNKNOWN', 'reason' => reason, 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}]}
      end
      if depth > @max_depth
        reason = "IREP #{id}: maximum call depth reached"
        @query_fallback ||= reason
        return {'value' => unknown('dispatch_world', reason), 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason), 'outcomes' => [{'family' => 'UNKNOWN', 'reason' => reason, 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}]}
      end
      record = @records.fetch(id)
      has_catch_handlers = !Array(record['catch_handlers']).empty?
      # A catch table alone does not make its protected normal path unknown.
      # Open callees, malformed RESCUE operands, and unsupported cleanup still
      # produce explicit UNKNOWN outcomes at their own instruction sites.
      normal_path_only = chain.any? { |frame| frame['normal_path_only'] }
      inherited_normal_only = normal_path_only
      incoming = incoming.transform_values { |fact| chain.empty? ? fact : forget_hash_shapes(fact) }
      incoming[-1] ||= if block_context
        unknown('type', 'closure current-block relation is not modeled')
      else
        known([{'class' => 'NilClass', 'kind' => 'instance'}])
      end
      if loose_block
        incoming, layout_error = normalize_loose_block_arguments(record, incoming)
        if layout_error
          reason = "IREP #{id}: #{layout_error}"
          @query_fallback ||= reason
          return {'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason), 'outcomes' => [{'family' => 'UNKNOWN', 'reason' => reason, 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}]}
        end
      end
      context_key = [id, chain, incoming.sort_by { |slot, _| slot.to_s }.map { |slot, fact| [slot, fact_key(fact)] }, fact_key(world), heap, block_context_key(block_context), loose_block]
      if @active.include?(context_key)
        reason = "IREP #{id}: recursive call context cut"
        @query_fallback ||= reason
        return {'value' => unknown('dispatch_world', reason), 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason), 'normal_return_reached' => false, 'outcomes' => [{'family' => 'UNKNOWN', 'reason' => reason, 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}]}
      end
      return @contexts[context_key] if @contexts.key?(context_key)
      if @contexts.length >= MAX_QUERY_CONTEXTS
        raise BudgetExceeded, "query context budget exceeded (#{MAX_QUERY_CONTEXTS}) at IREP #{id}"
      end
      @contexts[context_key] = {'value' => unknown('type', 'return not reached'),
        'world' => unknown('dispatch_world', 'world output not reached'), 'heap' => heap_unknown('heap output not reached'), 'normal_return_reached' => false}
      @active << context_key
      instructions = record.fetch('instructions', [])
      index_by_pc = instructions.each_with_index.to_h { |instruction, index| [instruction['pc'], index] }
      loop_join_edges = query_cfg_loop_join_edges(record)
      entry_key = [0, nil]
      states = {entry_key => {'regs' => incoming.dup, 'world' => world, 'heap' => heap_copy(heap), 'pending' => {},
        'flow' => initial_query_flow_state(incoming)}}
      worklist = [entry_key]
      returned_value = nil
      returned_world = nil
      returned_heap = nil
      raise_outcomes = []
      unknown_outcomes = []
      normal_return_pcs = []
      normal_exit_reached = false
      unknown_terminal_seen = false
      updates = 0
      max_updates = [instructions.length * 128, 256].max
      until worklist.empty?
        state_key = worklist.shift
        pc_index, pending_key = state_key
        state = states.fetch(state_key)
        ins = instructions[pc_index]
        unless ins
          reason = "IREP #{id}: CFG successor is outside IREP"
          @query_fallback ||= reason
          returned_value = query_join(returned_value, unknown('type', reason))
          returned_world = query_join(returned_world, unknown('dispatch_world', reason))
          returned_heap = heap_accumulate(returned_heap, heap_unknown(reason))
          next
        end
        regs = state['regs'].dup
        regs_before = regs.dup
        world_out = state['world']
        heap_out = heap_copy(state['heap'])
        pending = state['pending']
        flow_before = query_flow_copy(state['flow'])
        flow_out = query_flow_copy(flow_before)
        op = ins['op']; args = ins.fetch('args', []); a = args[0]
        terminal = false
        routed_control = false
        abrupt_terminal = false
        normal_terminal = false
        terminal_value = nil
        terminal_world = world_out
        forced_edges = nil
        native_core_array = false
        core_array_range_proof = nil
        native_core_string_index = false
        core_string_byte_range_proof = nil
        native_opcode_pure = false
        flow_call_readonly = false
        @steps += 1
        if @steps > @step_budget
          reason = "query step budget exhausted at IREP #{id} pc #{ins['pc']}"
          @query_fallback ||= reason
          raise BudgetExceeded, reason
        else
          case op
          when 'MOVE'
            regs[a] = regs.fetch(args[1]) { unknown('type', "IREP #{id} pc #{ins['pc']}: MOVE source missing") }
          when 'LOADNIL' then regs[a] = known([{'class' => 'NilClass', 'kind' => 'instance'}])
          when 'LOADTRUE' then regs[a] = known([{'class' => 'TrueClass', 'kind' => 'instance'}])
          when 'LOADFALSE' then regs[a] = known([{'class' => 'FalseClass', 'kind' => 'instance'}])
          when 'LOADSELF' then regs[a] = regs.fetch(0) { unknown('type', "IREP #{id} pc #{ins['pc']}: self register missing") }
          when 'LOADSYM'
            symbol = record.fetch('symbols', [])[args[1]]
            regs[a] = symbol ? known([{'class' => 'Symbol', 'kind' => 'instance', 'literal' => symbol}]) : unknown('type', "IREP #{id} pc #{ins['pc']}: symbol operand is invalid")
          when 'STRING'
            literal = snapshot_string_literal(record, args[1])
            regs[a] = literal ? known([{'class' => 'String', 'kind' => 'instance', 'literal' => literal,
              'string_mode' => 'utf8', 'mrbc_string_literal' => true}]) : unknown('type', "IREP #{id} pc #{ins['pc']}: STRING pool literal is unavailable or invalid UTF-8")
          when 'ARRAY', 'ARRAY2'
            first = op == 'ARRAY2' ? args[1] : a
            count = op == 'ARRAY2' ? args[2] : args[1]
            if first.is_a?(Integer) && count.is_a?(Integer) && count >= 0 && (first...(first + count)).all? { |slot| regs.key?(slot) }
              repeated_site = array_allocation_context_repeats?(id, ins['pc'], chain,
                block_context: block_context, loose_block: loose_block)
              array = {'class' => 'Array', 'kind' => 'array', 'fresh_instance' => true, 'frozen' => false}
              unless repeated_site
                allocation = Digest::SHA256.hexdigest([id, ins['pc'], chain].to_json)[0, 20]
                array['allocation_id'] = allocation
                heap_out['arrays']["allocation:#{allocation}"] = {'unknown' => false,
                  'fields' => (first...(first + count)).map { |slot| regs.fetch(slot) }}
              else
                array['array_shape'] = 'unknown'
              end
              regs[a] = known([array])
            else
              reason = "IREP #{id} pc #{ins['pc']}: ARRAY element register/count metadata is invalid"
              @query_fallback ||= reason
              regs[a] = unknown('heap', reason)
              terminal = true; terminal_value = regs[a]; terminal_world = unknown('dispatch_world', reason)
            end
          when 'HASH'
            token = "hash:#{Digest::SHA256.hexdigest([id, ins['pc'], chain, context_key].to_json)[0, 16]}"
            pair_count = args[1]
            key_fact = pair_count == 1 ? regs.fetch(a) { unknown('type', 'HASH key register is absent') } : nil
            value_fact = pair_count == 1 ? regs.fetch(a + 1) { unknown('type', 'HASH value register is absent') } : nil
            regs[a] = known([{'class' => 'Hash', 'kind' => 'instance', 'hash_shape_token' => token,
              'hash_shape' => pair_count == 0 ? 'empty' : 'unknown'}])
            if pair_count == 0
              nil
            else
              literal_shape = if pair_count == 1 && !query_hash_allocation_repeats?(id, chain)
                closed_single_string_hash_literal_shape(key_fact, value_fact, world_out, heap_out)
              end
              if literal_shape && heap_out.fetch('hashes', {}).length < MAX_OUTCOME_HEAP_ROWS
                heap_out['hashes']["allocation:#{token}"] = literal_shape
                regs[a] = known([{'class' => 'Hash', 'kind' => 'hash', 'allocation_id' => token,
                  'hash_shape_token' => token, 'hash_shape' => 'literal'}])
              else
                reason = literal_shape ?
                  "IREP #{id} pc #{ins['pc']}: nonempty Hash literal exceeds the heap-shape bound" :
                  "IREP #{id} pc #{ins['pc']}: nonempty Hash may invoke key hash/eql? callbacks"
                @query_fallback ||= reason
                world_out = unknown('dispatch_world', reason)
                heap_out = heap_unknown(reason)
                merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
                  'value' => regs[a], 'world' => world_out, 'heap' => heap_out}, irep_id: id)
                enqueue_query_exception_routes(record, ins['pc'], regs, world_out, heap_out, states, worklist, pending)
              end
            end
          when 'BLOCK', 'LAMBDA'
            child = record.fetch('children', [])[args[1]]
            if child && @records[child]
              lexical_abi = block_context ? block_context[:lexical_abi] : lexical_block_abi(record, incoming)
              lexical_block = block_context ? block_context[:lexical_block] : incoming.fetch(-1)
              lexical_depth = block_context ? block_context[:lexical_depth].to_i + 1 : 1
              audit = block_capture_audit(child, record, pc_index, regs, block_context,
                lexical_abi: lexical_abi, lexical_block: lexical_block, lexical_depth: lexical_depth,
                incoming: incoming)
              capture = audit.fetch('captured_env', {})
              invalidate_hash_shapes!(regs, capture.values)
              regs[a] = known([{'class' => 'Proc', 'kind' => 'instance', 'block_irep' => child,
                'block_self' => regs.fetch(0) { unknown('type', 'block defining self is missing') },
                'captured_env' => capture, 'block_lambda' => op == 'LAMBDA',
                'capture_unknown' => audit['status'] != 'exact', 'capture_audit' => audit,
                'capture_sources' => audit.fetch('capture_sources', {}),
                'lexical_block' => lexical_block,
                'lexical_abi' => lexical_abi,
                'lexical_depth' => lexical_depth}])
            else
              regs[a] = unknown('type', "IREP #{id} pc #{ins['pc']}: closure child IREP is missing")
            end
          when 'GETUPVAR'
            depth_up = args[2]
            regs[a] = if depth_up.is_a?(Integer) && depth_up >= 0 && block_context
              capture_key = block_capture_env_key(depth_up, args[1])
              block_context.fetch(:captured_env, {}).fetch(capture_key) do
                unknown('heap', "IREP #{id} pc #{ins['pc']}: uncaptured upvar depth #{depth_up} slot #{args[1]}")
              end
            else
              unknown('heap', "IREP #{id} pc #{ins['pc']}: upvar depth #{depth_up.inspect} is unsupported")
            end
          when 'GETGV'
            name = args.length == 2 && args[1].is_a?(Integer) ? record.fetch('symbols', [])[args[1]] : nil
            if name == '$~' && a.is_a?(Integer) && a >= 0
              reason = "IREP #{id} pc #{ins['pc']}: GETGV $~ reads frame-scoped backref state that the query does not model"
              regs[a] = unknown('type', reason)
              @query_fallback ||= reason
              @unknowns << {'kind' => 'type', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
            else
              reason = "IREP #{id} pc #{ins['pc']}: unsupported opcode GETGV"
              @query_fallback ||= reason
              terminal = true; terminal_value = unknown('dispatch_world', reason); terminal_world = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id}"}
              method = nil
            end
          when 'BLKPUSH'
            packed = args[1]
            depth_up = packed.is_a?(Integer) ? packed & 15 : nil
            block_abi = if depth_up == 0
              lexical_block_abi(record, incoming)
            elsif depth_up && block_context
              block_context[:lexical_abi]
            end
            current_lane_reason = if depth_up == 0 && block_abi && block_abi['exact'] == true &&
                args.length == 2 && packed.is_a?(Integer) && packed.between?(0, 65_535) &&
                (packed >> 4) == block_abi['ainfo']
              block_push_lane_stability_reason(record, pc_index, block_abi)
            end
            block_value = if !a.is_a?(Integer) || a.negative? || a >= record.fetch('nregs', 0) ||
                args.length != 2 || !packed.is_a?(Integer) || packed.negative? || packed > 65_535 || !block_abi ||
                block_abi['exact'] != true || (packed >> 4) != block_abi['ainfo']
              unknown('type', "IREP #{id} pc #{ins['pc']}: BLKPUSH packed metadata or register window is malformed")
            elsif current_lane_reason
              reason = "IREP #{id} pc #{ins['pc']}: BLKPUSH current block lane is not stable: #{current_lane_reason}"
              @query_fallback ||= reason
              unknown('type', reason)
            elsif depth_up == 0
              current_block = incoming.fetch(-1) { unknown('type', "IREP #{id} pc #{ins['pc']}: current block is unknown") }
              current_block
            elsif depth_up && block_context && depth_up == block_context[:lexical_depth] &&
              block_context[:lexical_abi].is_a?(Hash)
              block_context[:lexical_block] || unknown('type', "IREP #{id} pc #{ins['pc']}: lexical block fact is absent")
            else
              unknown('type', "IREP #{id} pc #{ins['pc']}: block depth #{depth_up.inspect} has no exact lexical block provenance")
            end
            if definitely_nil?(block_value)
              reason = "IREP #{id} pc #{ins['pc']}: BLKPUSH on nil block raises LocalJumpError"
              @query_fallback ||= reason
              @unknowns << {'kind' => 'control', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
              world_out = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              terminal = true; terminal_value = reason; terminal_world = world_out
              enqueue_query_exception_routes(record, ins['pc'], regs, world_out, heap_out,
                states, worklist, pending)
              regs[a] = unknown('type', reason) if a.is_a?(Integer)
            else
              regs[a] = block_value if a.is_a?(Integer)
            end
          when 'ENTER'
            enter = args[0]
            enter_status = enter_status(enter, incoming)
            if enter_status != :supported
              reason = "IREP #{id} pc #{ins['pc']}: #{enter_status}"
              @query_fallback ||= reason
              terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason)
            else
              optional = (enter >> 13) & 31
              supplied = incoming.keys.count { |slot| slot.is_a?(Integer) && slot.positive? } - ((enter >> 18) & 31)
              if (enter & 1) != 0
                block_slot = 1 + ((enter >> 18) & 31) + optional + ((enter >> 12) & 1) + ((enter >> 7) & 31)
                regs[block_slot] = incoming.fetch(-1) { unknown('type', 'block formal has no incoming block fact') }
              end
              if optional.positive?
                table = instructions[1 + supplied]
                destination = table && @cfg_adapter.send(:successors, record, 1 + supplied).first
                unless destination
                  reason = "IREP #{id} pc #{ins['pc']}: optional ENTER destination table is malformed"
                  @query_fallback ||= reason
                  terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason)
                else
                  forced_edges = [destination]
                end
              end
            end
          when 'STRCAT'
            left = regs.fetch(a) { unknown('type', "IREP #{id} pc #{ins['pc']}: STRCAT left register is missing") }
            right = regs.fetch(a + 1) { unknown('type', "IREP #{id} pc #{ins['pc']}: STRCAT right register is missing") }
            converted = strcat_result(record, left, right, heap_out, world_out, id, ins, depth, chain)
            if converted
              record_site({'irep' => id, 'pc' => ins['pc'], 'method' => 'to_s', 'receiver_values' => right['values'],
                'receiver_unknowns' => right['unknowns'], 'candidate_target_mappings' => Array(converted['target']).compact, 'dispatch_unknowns' => [],
                'world_in' => world_out, 'world_out' => world_out, 'world_effect' => world_out,
                'native_operation' => converted['native_operation'], 'lookup_path' => converted['lookup_path'],
                'outcome_summary' => converted['outcome_summary'],
                'result_values' => converted['value']['values'], 'result_unknowns' => converted['value']['unknowns'], 'call_context_id' =>
                  Digest::SHA256.hexdigest([id, ins['pc'], fact_key(right), fact_key(world_out)].to_json)[0, 16]})
              regs[a] = converted['value']
            else
              reason = "IREP #{id} pc #{ins['pc']}: STRCAT conversion or exact String concatenation is not proven"
              @query_fallback ||= reason
              @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
              regs[a] = unknown('type', reason)
              world_out = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                value: regs[a], states: states, worklist: worklist, pending: pending)
            end
          when 'ADD', 'SUB'
            left = regs.fetch(a) { unknown('type', "IREP #{id} pc #{ins['pc']}: #{op} left register is missing") }
            right = regs.fetch(a + 1) { unknown('type', "IREP #{id} pc #{ins['pc']}: #{op} right register is missing") }
            selector = op == 'ADD' ? '+' : '-'
            arithmetic = args.length == 1 ? native_integer_binary_arithmetic_result(left, right, selector, world_out) : nil
            if arithmetic && arithmetic['normal_possible']
              regs[a] = arithmetic['value']
              native_opcode_pure = true
              proof = "vm_send selected native Integer##{selector} for two immediate Integer operands"
              site = {'irep' => id, 'pc' => ins['pc'], 'method' => selector,
                'call_context' => chain, 'receiver_values' => left['values'], 'receiver_unknowns' => [],
                'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world_out,
                'world_out' => world_out, 'world_effect' => world_out,
                'native_operation' => "Integer##{selector} (#{op})",
                'lookup_path' => "#{op} selected the direct Integer native arm after exact immediate-tag and owner checks",
                'result_values' => regs[a]['values'], 'result_unknowns' => [],
                'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], chain,
                  fact_key(left), fact_key(right), fact_key(world_out)].to_json)[0, 16]}
              site['outcome_summary'] = closed_normal_summary(regs[a], world_out, heap_out, proof)
              record_site(site)
            else
              reason = "IREP #{id} pc #{ins['pc']}: #{op} exact immediate Integer operands/native #{selector} semantics are not proven"
              @query_fallback ||= reason
              regs[a] = unknown('type', reason)
              world_out = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                value: regs[a], states: states, worklist: worklist, pending: pending)
              @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
            end
          when 'ADDI', 'SUBI', 'ADDILV', 'SUBILV'
            receiver = regs.fetch(a) { unknown('type', "IREP #{id} pc #{ins['pc']}: #{op} receiver register is missing") }
            immediate = op.end_with?('ILV') ? args[2] : args[1]
            selector = op.start_with?('ADD') ? '+' : '-'
            expected_arity = op.end_with?('ILV') ? 3 : 2
            if args.length == expected_arity && immediate.is_a?(Integer) && immediate.between?(0, 255) &&
                native_integer_arithmetic_selected?(receiver, selector, world_out)
              value = receiver['values'].first
              literal = value['integer_literal']
              result_literal = literal.is_a?(Integer) ? wrap_int61(literal + (selector == '+' ? immediate : -immediate)) : nil
              result = {'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true}
              result['integer_literal'] = result_literal if result_literal
              regs[a] = known([result])
              native_opcode_pure = true
              proof = "vm_send selected native Integer##{selector} integer/integer arm; signed int61 result wraps"
              record_site({'irep' => id, 'pc' => ins['pc'], 'method' => selector,
                'call_context' => chain, 'receiver_values' => receiver['values'], 'receiver_unknowns' => [],
                'candidate_target_mappings' => [], 'dispatch_unknowns' => [], 'world_in' => world_out,
                'world_out' => world_out, 'world_effect' => world_out, 'native_operation' => "Integer##{selector} (#{op})",
                'lookup_path' => "#{op} lowering to vm_send with tagged immediate in operand #{op.end_with?('ILV') ? 'c' : 'b'}; guarded vm_native_send Integer numeric arm",
                'result_values' => regs[a]['values'], 'result_unknowns' => [],
                'outcome_summary' => closed_normal_summary(regs[a], world_out, heap_out, proof),
                'call_context_id' => Digest::SHA256.hexdigest([id, ins['pc'], chain, fact_key(receiver), fact_key(world_out)].to_json)[0, 16]})
            else
              reason = "IREP #{id} pc #{ins['pc']}: #{op} exact Integer operand/native #{selector} semantics are not proven"
              @query_fallback ||= reason
              regs[a] = unknown('type', reason)
              world_out = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                value: regs[a], states: states, worklist: worklist, pending: pending)
              @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
            end
          when 'EQ', 'LT', 'LE', 'GT', 'GE'
            left = regs.fetch(a) { unknown('type', "IREP #{id} pc #{ins['pc']}: EQ left register missing") }
            right = regs.fetch(a + 1) { unknown('type', "IREP #{id} pc #{ins['pc']}: EQ right register missing") }
            selector = {'EQ' => '==', 'LT' => '<', 'LE' => '<=', 'GT' => '>', 'GE' => '>='}.fetch(op)
            comparison = op == 'EQ' ? native_symbol_equal(left, right, world_out) : nil
            comparison ||= native_integer_comparison(selector, left, right, world_out)
            comparison ||= native_utf8_string_equal(left, right, world_out, heap_out) if op == 'EQ'
            if comparison
              regs[a] = comparison
              native_opcode_pure = true
            else
              reason = "IREP #{id} pc #{ins['pc']}: #{op} operands or native Integer##{selector} dispatch are not proven"
              @query_fallback ||= reason
              regs[a] = unknown('type', reason)
              world_out = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                value: regs[a], states: states, worklist: worklist, pending: pending)
              @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
            end
          when 'NOP', 'DEBUG' then nil
          when 'JMP', 'JMPUW'
            forced_edges, edge_error = validated_successors(record, pc_index)
            if edge_error
              reason = "IREP #{id} pc #{ins['pc']}: #{edge_error}"
              @query_fallback ||= reason
              terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason)
            elsif op == 'JMPUW'
              target_index = forced_edges.first
              target_pc = instructions.fetch(target_index).fetch('pc')
              ensure_handler = select_query_handler(record, ins['pc'], 5, target: target_pc)
              if ensure_handler
                handler_index = index_by_pc[ensure_handler['target']]
                if handler_index
                  routed = {'status' => 5, 'value' => unknown('type', 'JMPUW pending break payload is not modeled'),
                    'target' => target_pc, 'handler' => query_handler_identity(id, ensure_handler),
                    'slot' => query_pending_slot(record, ensure_handler['target'], op: 'EXCEPT'), 'origin_pc' => ins['pc']}
                  enqueue_query_state(states, worklist, handler_index, regs, world_out, heap_out,
                    pending_with_event(pending, routed))
                  record_query_pending_outcome(id, ins['pc'], routed, world_out, heap_out)
                  terminal = true; routed_control = true
                else
                  reason = "IREP #{id} pc #{ins['pc']}: JMPUW ensure target is invalid"
                  @query_fallback ||= reason
                  terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason); heap_out = heap_unknown(reason)
                end
              end
            end
          when 'JMPIF', 'JMPNOT', 'JMPNIL'
            raw_edges, edge_error = validated_successors(record, pc_index)
            forced_edges = conditional_successors(record, pc_index, regs, raw_edges) unless edge_error
            if edge_error || forced_edges.empty?
              reason = "IREP #{id} pc #{ins['pc']}: #{edge_error || 'conditional jump targets are malformed'}"
              @query_fallback ||= reason
              terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason)
            end
          when 'GETCONST', 'GETMCNST'
            name = record.fetch('symbols', [])[args[1]]
            fact = snapshot_constant(id, op, name, regs, ins, world_out, chain)
            regs[a] = fact
            if fact['unknowns'].any?
              reason = fact['unknowns'][0]['reason']
              @query_fallback ||= reason
              world_out = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                value: fact, states: states, worklist: worklist, pending: pending)
              # A type-unknown constant value can still flow through RESCUE's
              # condition and branch to either body; do not erase handler coverage.
            end
          when 'GETCV'
            reason = "IREP #{id} pc #{ins['pc']}: class-variable heap is not modeled"
            regs[a] = unknown('heap', reason)
            world_out = unknown('dispatch_world', reason)
            heap_out = heap_unknown(reason)
            record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
              value: regs[a], states: states, worklist: worklist, pending: pending)
          when 'OCLASS'
            if @classes.key?('Object') && @classes.key?('Class')
              regs[a] = known([{'class' => 'Object', 'kind' => 'class'}])
            else
              reason = "IREP #{id} pc #{ins['pc']}: fixed Object ClassRef metadata is incomplete"
              @query_fallback ||= reason
              regs[a] = unknown('type', reason)
              terminal = true; terminal_value = regs[a]; terminal_world = world_out
            end
          when 'GETIDX', 'GETIDX0'
            receiver_reg = op == 'GETIDX0' ? args[1] : a
            receiver_fact = regs.fetch(receiver_reg) { unknown('type', "IREP #{id} pc #{ins['pc']}: GETIDX receiver register is absent") }
            key_fact = if op == 'GETIDX0'
              known([{'class' => 'Integer', 'kind' => 'instance', 'integer_literal' => 0}])
            else
              regs.fetch(a + 1) { unknown('type', "IREP #{id} pc #{ins['pc']}: GETIDX key register is absent") }
            end
            indexed = query_index_get(receiver_fact, key_fact, heap_out, id, ins, world_out)
            regs[a] = indexed['value']
            if indexed['unknown']
              reason = indexed['reason']
              @query_fallback ||= reason
              world_out = indexed['world']
              heap_out = heap_unknown(reason) if indexed['heap_unknown']
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, indexed['world'], heap_out, reason,
                value: indexed['value'], states: states, worklist: worklist, pending: pending)
              @unknowns << {'kind' => indexed['unknown_kind'] || 'type', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
            end
          when 'AREF'
            source_reg = args[1]
            source = source_reg.is_a?(Integer) ? regs.fetch(source_reg) { unknown('type', "IREP #{id} pc #{ins['pc']}: AREF source register is absent") } :
              unknown('type', "IREP #{id} pc #{ins['pc']}: AREF source register operand is invalid")
            index = args[2]
            nregs = record['nregs']
            valid_register = ->(register) { register.is_a?(Integer) && nregs.is_a?(Integer) && register >= 0 && register < nregs }
            if args.length == 3 && valid_register.call(a) && valid_register.call(source_reg) &&
                index.is_a?(Integer) && index.between?(0, 255)
              regs[a] = assignment_ref_result(source, index, heap_out, id, ins)
            else
              reason = "IREP #{id} pc #{ins['pc']}: AREF operands are malformed"
              regs[a] = unknown('type', reason) if valid_register.call(a)
              @query_fallback ||= reason
              @unknowns << {'kind' => 'type', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
            end
            if valid_register.call(a) && regs[a]['unknowns'].any?
              reason = regs[a]['unknowns'].first['reason']
              @query_fallback ||= reason
              @unknowns << {'kind' => 'type', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
            end
          when 'GETIV'
            field = record.fetch('symbols', [])[args[1]]
            regs[a] = field ? heap_read(heap_out, regs.fetch(0) { unknown('heap', 'GETIV self is absent') }, field, id, ins['pc']) : unknown('heap', "IREP #{id} pc #{ins['pc']}: GETIV symbol operand is invalid")
            if regs[a]['unknowns'].any?
              @query_fallback ||= regs[a]['unknowns'].first['reason']
            end
          when 'SUPER'
            super_regs_before = regs.dup
            outcome = invoke_super(record, ins, regs, incoming, chain, depth, world_out, heap_out, context_key,
              normal_path_only || inherited_normal_only)
            if outcome['site']
              record_site(outcome['site'])
              record_unknown_control_outcome(record, ins, world_out, heap_out) if normal_path_only
            end
            if outcome['unknown']
              reason = outcome['reason']
              regs[a] = unknown('type', reason)
              world_out = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, super_regs_before, world_out, heap_out, reason,
                value: regs[a], states: states, worklist: worklist, pending: pending)
            else
              variants = Array(outcome['outcomes'])
              normal = variants.select { |variant| variant['family'] == 'NORMAL' }
              if normal.any?
                regs[a] = normal.map { |variant| variant['value'] }.reduce { |left, right| query_join(left, right) }
                world_out = normal.map { |variant| variant['world'] }.reduce { |left, right| query_join(left, right) }
                heap_out = normal.map { |variant| variant['heap'] }.reduce { |left, right| heap_accumulate(left, right) }
              end
              super_unknown = variants.select { |variant| variant['family'] == 'UNKNOWN' }
              super_unknown.each do |variant|
                merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'reason' => variant['reason'] || 'SUPER outcome unresolved',
                  'may_normal' => variant['may_normal'] == true,
                  'world' => variant['world'] || unknown('dispatch_world', 'SUPER UNKNOWN world missing'),
                  'heap' => variant['heap'] || heap_unknown('SUPER UNKNOWN heap missing')}, irep_id: id)
              end
              super_may_normal = super_unknown.any? { |variant| variant['may_normal'] }
              if normal.any? && super_may_normal
                reason = 'SUPER UNKNOWN alternative may resume normally with arbitrary value/state'
                regs[a] = query_join(regs[a], unknown('type', reason))
                world_out = unknown('dispatch_world', reason)
                heap_out = heap_unknown(reason)
              elsif normal.empty? && super_may_normal
                reason = 'SUPER UNKNOWN alternative may resume normally with arbitrary value/state'
                regs[a] = unknown('type', reason)
                world_out = unknown('dispatch_world', reason)
                heap_out = heap_unknown(reason)
              end
              variants.select { |variant| variant['family'] == 'RAISE' }.each do |variant|
                routed_any = false
                @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE').each do |route|
                  next unless %w[rescue ensure].include?(route['action'])
                  handler = route['handler']; destination = index_by_pc[handler['target']]
                  next unless destination
                  routed = {'status' => 1, 'value' => variant['value'], 'target' => nil,
                    'handler' => query_handler_identity(id, handler),
                    'slot' => query_pending_slot(record, handler['target'], op: 'EXCEPT'), 'origin_pc' => ins['pc']}
                  enqueue_query_state(states, worklist, destination, super_regs_before,
                    variant['world'], variant['heap'], pending_with_event(pending, routed))
                  record_query_pending_outcome(id, ins['pc'], routed, variant['world'], variant['heap'])
                  routed_any = true
                end
                unless routed_any
                  merge_query_outcome!(raise_outcomes, {'family' => 'RAISE', 'value' => variant['value'],
                    'world' => variant['world'], 'heap' => variant['heap'], 'status' => 1}, irep_id: id)
                end
              end
              if normal.empty? && !super_may_normal && variants.any? { |variant| %w[RAISE UNKNOWN].include?(variant['family']) }
                terminal = true
                routed_control = (variants.any? { |variant| variant['family'] == 'RAISE' } &&
                  @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE').any? { |route| %w[rescue ensure].include?(route['action']) }) ||
                  (super_unknown.any? && @exception_routes.routes(record: record, pc: ins['pc'], family: 'UNKNOWN').any? { |route| %w[rescue ensure].include?(route['action']) })
                abrupt_terminal = !routed_control
              end
            end
            if !outcome['unknown'] && Array(outcome['outcomes']).any? { |variant| variant['family'] == 'UNKNOWN' }
              enqueue_query_exception_routes(record, ins['pc'], super_regs_before, world_out, heap_out, states, worklist, pending)
            end
          when 'SETIV'
            field = record.fetch('symbols', [])[args[1]]
            stored = regs.fetch(a) { unknown('heap', 'missing stored value') }
            heap_out = field ? heap_write(heap_out, regs.fetch(0) { unknown('heap', 'SETIV self is absent') }, field, stored, id, ins['pc']) : heap_unknown("IREP #{id} pc #{ins['pc']}: SETIV symbol operand is invalid")
            invalidate_hash_shapes!(regs, [stored])
            if heap_out['unknown']
              reason = heap_out['reason'] || "IREP #{id} pc #{ins['pc']}: SETIV outcome is unknown"
              @query_fallback ||= reason
              world_out = unknown('dispatch_world', reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                states: states, worklist: worklist, pending: pending)
              if reason.include?('SETIV frozen/mutability state is not proven false')
                # The failed proof may mean frozen-state rejection. Keep the
                # UNKNOWN may-normal outcome and all catch routes, but do not
                # analyze a specific local successor as if the write worked.
                terminal = true
                terminal_value = unknown('heap', reason)
                terminal_world = world_out
              end
            end
          when 'SETCONST', 'SETMCNST', 'SETCV', 'CLASS', 'MODULE', 'EXEC', 'TCLASS', 'SCLASS', 'DEF', 'TDEF', 'SDEF', 'ALIAS', 'UNDEF'
            reason = "IREP #{id} pc #{ins['pc']}: #{op} may mutate dispatch world or unwind"
            @query_fallback ||= reason
            world_out = unknown('dispatch_world', reason)
            heap_out = heap_unknown(reason)
            record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
              states: states, worklist: worklist, pending: pending)
          when /^LOADI/
            literal = immediate_integer(op, args)
            if literal.nil?
              reason = "IREP #{id} pc #{ins['pc']}: #{op} operands do not match the MRBC immediate encoding"
              @query_fallback ||= reason
              regs[a] = unknown('type', reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                value: regs[a], states: states, worklist: worklist, pending: pending)
            else
              regs[a] = known([{'class' => 'Integer', 'kind' => 'instance', 'integer_literal' => literal}])
            end
          when 'RETURN', 'RETSELF', 'RETNIL', 'RETTRUE', 'RETFALSE'
            return_value = case op
            when 'RETURN' then regs.fetch(a) { unknown('type', "IREP #{id} return register missing") }
            when 'RETSELF' then regs.fetch(0) { unknown('type', "IREP #{id} self register missing") }
            when 'RETNIL' then known([{'class' => 'NilClass', 'kind' => 'instance'}])
            when 'RETTRUE' then known([{'class' => 'TrueClass', 'kind' => 'instance'}])
            else known([{'class' => 'FalseClass', 'kind' => 'instance'}])
            end
            ensure_handler = select_query_handler(record, ins['pc'], 6, target: nil)
            if ensure_handler
              handler_index = index_by_pc[ensure_handler['target']]
              if handler_index
                routed = {'status' => 6, 'value' => return_value, 'target' => nil,
                  'handler' => query_handler_identity(id, ensure_handler),
                  'slot' => query_pending_slot(record, ensure_handler['target'], op: 'EXCEPT'), 'origin_pc' => ins['pc']}
                enqueue_query_state(states, worklist, handler_index, regs, world_out, heap_out,
                  pending_with_event(pending, routed))
                record_query_pending_outcome(id, ins['pc'], routed, world_out, heap_out)
                terminal = true; routed_control = true
              else
                reason = "IREP #{id} pc #{ins['pc']}: nested/invalid return ensure routing is unsupported"
                @query_fallback ||= reason
                terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason); heap_out = heap_unknown(reason)
              end
            else
              # A return from cleanup replaces any pending raise or return.
              # If no outer ensure covers this PC, it is the method's result.
              terminal = true
              normal_terminal = true
              normal_exit_reached = true
              terminal_value = return_value
            end
          when 'EXCEPT'
            except_slot = query_pending_slot(record, ins['pc'], op: 'EXCEPT')
            slot_pending = pending[except_slot]
            if pending.key?('_unknown')
              reason = "IREP #{id} pc #{ins['pc']}: EXCEPT cannot identify pending frame slot"
              @query_fallback ||= reason
              terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason); heap_out = heap_unknown(reason)
            elsif slot_pending
              regs[a] = slot_pending['value'] || unknown('type', 'pending outcome has no payload')
              pending = pending_without_slot(pending, except_slot) if slot_pending['status'] == 1
            else
              # New frames start with zeroed pending slots. The full-direct
              # EXCEPT lowering maps status 0 to nil; no pending outcome is
              # therefore a known nil value, without implying anything about
              # nonzero or otherwise unknown pending states.
              regs[a] = known([{'class' => 'NilClass', 'kind' => 'instance'}])
            end
          when 'RAISEIF'
            pending_slot = query_pending_slot(record, ins['pc'], register: a, op: 'RAISEIF')
            slot_pending = pending[pending_slot]
            if pending.key?('_unknown')
              reason = "IREP #{id} pc #{ins['pc']}: RAISEIF cannot identify pending frame slot"
              @query_fallback ||= reason
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                value: regs.fetch(a) { unknown('type', reason) }, states: states, worklist: worklist, pending: pending)
            elsif slot_pending && slot_pending['status'] == 5
              target_pc = slot_pending['target']
              outer = select_query_handler(record, ins['pc'], 5, target: target_pc)
              if outer
                outer_index = index_by_pc[outer['target']]
                if outer_index
                  resumed = slot_pending.merge('handler' => query_handler_identity(id, outer),
                    'slot' => query_pending_slot(record, outer['target'], op: 'EXCEPT'))
                  resumed_pending = pending_with_event(pending_without_slot(pending, pending_slot), resumed)
                  enqueue_query_state(states, worklist, outer_index, regs, world_out, heap_out, resumed_pending)
                  record_query_pending_outcome(id, ins['pc'], resumed, world_out, heap_out)
                  terminal = true; routed_control = true
                else
                  reason = "IREP #{id} pc #{ins['pc']}: outer JMPUW ensure target is invalid"
                  @query_fallback ||= reason
                  terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason); heap_out = heap_unknown(reason)
                end
              else
                target_index = target_pc.is_a?(Integer) ? index_by_pc[target_pc] : nil
                if target_index
                  enqueue_query_state(states, worklist, target_index, regs, world_out, heap_out,
                    pending_without_slot(pending, pending_slot))
                  terminal = true; routed_control = true
                else
                  reason = "IREP #{id} pc #{ins['pc']}: pending JMPUW target is invalid"
                  @query_fallback ||= reason
                  terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason); heap_out = heap_unknown(reason)
                end
              end
            elsif slot_pending && slot_pending['status'] == 6
              outer = select_query_handler(record, ins['pc'], 6)
              outer_index = outer && index_by_pc[outer['target']]
              if outer && outer_index
                resumed = slot_pending.merge('handler' => query_handler_identity(id, outer),
                  'slot' => query_pending_slot(record, outer['target'], op: 'EXCEPT'))
                resumed_pending = pending_with_event(pending_without_slot(pending, pending_slot), resumed)
                enqueue_query_state(states, worklist, outer_index, regs, world_out, heap_out, resumed_pending)
                record_query_pending_outcome(id, ins['pc'], resumed, world_out, heap_out)
                terminal = true; routed_control = true
              elsif outer
                reason = "IREP #{id} pc #{ins['pc']}: outer ensure target is invalid"
                @query_fallback ||= reason
                terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason); heap_out = heap_unknown(reason)
              else
                normal_exit_reached = true
                terminal = true; normal_terminal = true
                terminal_value = slot_pending['value'] || unknown('type', 'pending return has no value')
              end
            elsif !slot_pending && query_exception_fact?(regs.fetch(a) { unknown('type', 'RAISEIF source register is absent') })
              raise_route = @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE').first
              handler = raise_route && %w[rescue ensure].include?(raise_route['action']) ? raise_route['handler'] : nil
              destination = handler && index_by_pc[handler['target']]
              if handler && destination
                reason = "IREP #{id} pc #{ins['pc']}: RAISEIF re-raises a known non-nil value as status 1"
                routed = {'status' => 1, 'value' => regs.fetch(a), 'target' => nil,
                  'handler' => query_handler_identity(id, handler),
                  'slot' => query_pending_slot(record, handler['target'], op: 'EXCEPT'), 'origin_pc' => ins['pc']}
                enqueue_query_state(states, worklist, destination, regs, world_out, heap_out,
                  pending_with_event(pending, routed))
                record_query_pending_outcome(id, ins['pc'], routed, world_out, heap_out)
                terminal = true; routed_control = true
              else
                reason = "IREP #{id} pc #{ins['pc']}: RAISEIF status 1 escapes without a modeled handler"
                terminal = true; terminal_value = regs.fetch(a); terminal_world = world_out
                merge_query_outcome!(raise_outcomes, {'family' => 'RAISE', 'value' => regs.fetch(a),
                  'world' => world_out, 'heap' => heap_copy(heap_out), 'status' => 1}, irep_id: id)
                abrupt_terminal = true
              end
            elsif !slot_pending && definitely_nil?(regs.fetch(a) { unknown('type', 'RAISEIF source register is absent') })
              # With an empty status-0 frame slot, RAISEIF nil is a no-op.
              # A different EXCEPT slot can still hold an outer cleanup outcome.
              nil
            else
              reason = "IREP #{id} pc #{ins['pc']}: RAISEIF exception/control outcome is unknown"
              @query_fallback ||= reason
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, world_out, heap_out, reason,
                value: regs.fetch(a) { unknown('type', reason) }, states: states, worklist: worklist, pending: pending)
            end
          when 'RESCUE'
            rescue_result = args[1]
            if rescue_result.is_a?(Integer)
              exception_fact = regs.fetch(a) { unknown('type', "IREP #{id} pc #{ins['pc']}: RESCUE exception register is absent") }
              rescue_class_fact = regs.fetch(rescue_result) { unknown('type', "IREP #{id} pc #{ins['pc']}: RESCUE class register is absent") }
              match, reason, invalid_operand, matching_values, nonmatching_values = query_rescue_match(exception_fact, rescue_class_fact)
              if match.nil?
                reason ||= "IREP #{id} pc #{ins['pc']}: RESCUE class/exception ancestry is unresolved"
                @query_fallback ||= reason
                regs[rescue_result] = unknown('type', reason)
                merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
                  'value' => regs[rescue_result], 'world' => world_out, 'heap' => heap_copy(heap_out)}, irep_id: id)
                if invalid_operand
                  enqueue_query_exception_routes(record, ins['pc'], regs, world_out, heap_out, states, worklist, pending)
                end
              else
                boolean_classes = case match
                when :mixed then %w[TrueClass FalseClass]
                when true then ['TrueClass']
                else ['FalseClass']
                end
                regs[rescue_result] = known(boolean_classes.map { |klass| {'class' => klass, 'kind' => 'instance'} })
                if match == :mixed
                  regs[rescue_result]['rescue_partition'] = {'register' => a,
                    'true_values' => matching_values, 'false_values' => nonmatching_values}
                end
              end
              @rescue_checks << {'irep' => id, 'pc' => ins['pc'], 'result' => (match == :mixed ? 'mixed' : match),
                'reason' => reason, 'exception' => exception_fact, 'rescue_operand' => rescue_class_fact}
            else
              reason = "IREP #{id} pc #{ins['pc']}: RESCUE destination register is malformed"
              @query_fallback ||= reason
              terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason); heap_out = heap_unknown(reason)
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, terminal_world, heap_out, reason,
                value: terminal_value, states: states, worklist: worklist, pending: pending)
            end
          when 'RETURN_BLK'
            if closed_return_blk_context?(record, ins, chain, block_context, loose_block, pending)
              return_value = regs.fetch(a) { unknown('type', "IREP #{id} pc #{ins['pc']}: RETURN_BLK source register is missing") }
              terminal = true
              normal_terminal = true
              normal_exit_reached = true
              terminal_value = return_value
            else
              reason = "IREP #{id} pc #{ins['pc']}: RETURN_BLK target/block/ensure context is not proven current-frame normal return"
              @query_fallback ||= reason
              terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason)
              @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id}"}
              record_local_unknown_outcome(unknown_outcomes, record, ins, regs, terminal_world, heap_out, reason,
                value: terminal_value, states: states, worklist: worklist, pending: pending)
            end
          when 'ONERR', 'ENSURE', 'BREAK', 'STOP'
            reason = "IREP #{id} pc #{ins['pc']}: control-flow/catch query is unsupported"
            @query_fallback ||= reason
            terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason)
            @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id}"}
            record_local_unknown_outcome(unknown_outcomes, record, ins, regs, terminal_world, heap_out, reason,
              value: terminal_value, states: states, worklist: worklist, pending: pending)
          else
            method = call_selector(record, ins)
            unless method
              reason = "IREP #{id} pc #{ins['pc']}: unsupported opcode #{op}"
              @query_fallback ||= reason
              terminal = true; terminal_value = unknown('dispatch_world', reason); terminal_world = unknown('dispatch_world', reason)
              heap_out = heap_unknown(reason)
              @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id}"}
              method = nil
            end
            if method
              call_regs_before = regs.dup
              receiver = op.start_with?('SSEND') ? regs.fetch(0) { unknown('type', 'missing self') } : regs.fetch(a) { unknown('type', "IREP #{id} pc #{ins['pc']}: receiver register missing") }
              argc = call_argc(op, args)
              block_send = %w[SENDB SSENDB].include?(op)
              intrinsic_tagged = CORE_INTRINSICS.include?(ins['core_operation'])
              intrinsic_operation, intrinsic_error = core_intrinsic_annotation(record, ins, method, argc, block_send)
              block_fact = if block_send && argc
                regs.fetch(a + argc + 1) { unknown('type', "IREP #{id} pc #{ins['pc']}: block register missing") }
              else
                known([{'class' => 'NilClass', 'kind' => 'instance'}])
              end
              block_fact_supported = !block_send || block_argument_supported?(block_fact)
              receiver_upper_bound = receiver['values'].any? { |value| value['class_upper_bound'] == true }
              call_layout_unknown = argc.nil? || !block_fact_supported || (receiver_upper_bound && !intrinsic_tagged) ||
                (op == 'BLKCALL' && !blkcall_register_layout_supported?(record, ins, argc, regs))
              rbs_call_layout_supported = argc.is_a?(Integer) && argc >= 0 &&
                (!block_send || regs.key?(a + argc + 1)) && op != 'BLKCALL'
              call_arguments = argc ? argc.times.map { |n| regs.fetch(a + n + 1) { unknown('type', "IREP #{id} pc #{ins['pc']}: argument #{n + 1} missing") } } : []
              intrinsic_fact = if intrinsic_operation
                core_intrinsic_transfer(intrinsic_operation, receiver, call_arguments.first, incoming, block_context, world_out, heap_out)
              end
              raise_proof = if method == 'raise' && !call_layout_unknown && !block_send
                raise_site = {'irep' => id, 'pc' => ins['pc'],
                  'call_context_id' => Digest::SHA256.hexdigest([id, chain, context_key].to_json)[0, 16]}
                @raise_helper.prove(receiver: receiver, selector: method, implicit: op.start_with?('SSEND'),
                  argc: argc, arguments: call_arguments, heap: heap_out, world: world_out,
                  site: raise_site)
              end
              to_s_partition = exact_to_s_partition(receiver, method, world_out, heap_out,
                argc: argc, block_send: block_send) unless call_layout_unknown
              native_to_s_only = to_s_partition && !to_s_partition['native_values'].empty? &&
                to_s_partition['saved_values'].empty? && to_s_partition['unresolved_values'].empty?
              native_scalar = !call_layout_unknown && !block_send &&
                (native_scalar_selected?(receiver, method, world_out, argc: argc) || native_to_s_only)
              native_array_size = !call_layout_unknown && !block_send && native_array_size_selected?(receiver, method, world_out, argc: argc)
              native_array_edge = !call_layout_unknown && !block_send && native_array_edge_selected?(receiver, method, world_out, argc: argc)
              native_array_get = !call_layout_unknown && !block_send && method == '[]' &&
                native_array_index_selected?(receiver, call_arguments.first, world_out, argc: argc)
              native_array_append = !call_layout_unknown && !block_send && method == '<<' &&
                native_array_append_selected?(receiver, world_out, argc: argc)
              native_core_array = !call_layout_unknown && !block_send && core_array_operation_selected?(record, ins, receiver, call_arguments, world_out, argc: argc)
              core_array_range_proof = if native_core_array && ins['core_operation'] == '__core_array_get'
                query_core_array_get_range_proof(record, ins, receiver, call_arguments.first, flow_before)
              end
              native_core_string = !call_layout_unknown && !block_send && core_string_operation_selected?(record, ins, receiver, world_out, argc: argc)
              native_core_normal_projection = !call_layout_unknown && !block_send &&
                core_operation_normal_projection_selected?(record, ins, receiver, argc: argc)
              native_core_string_index = !call_layout_unknown && !block_send &&
                CORE_OPERATION_INDEXED_FLOW_READS.include?(ins['core_operation']) &&
                (native_core_string || native_core_normal_projection) &&
                core_operation_effect_kind(ins['core_operation']) == :preserve
              core_string_byte_range_proof = if native_core_string_index && ins['core_operation'] == '__core_string_byte'
                query_core_indexed_get_range_proof(record, ins, receiver, call_arguments.first, flow_before,
                  indexed_kind: 'string_bytes')
              end
              native_integer_compare_result = if %w[SEND SSEND].include?(op) && !ins['core_fixed'].is_a?(Hash) &&
                ins['core_operation'].nil? && !call_layout_unknown && !block_send && argc == 1 &&
                %w[== < <= > >=].include?(method)
                native_integer_comparison(method, receiver, call_arguments.first, world_out)
              end
              native_integer_compare_send = !native_integer_compare_result.nil?
              native_split_regexp_state = !call_layout_unknown && !block_send ?
                core_split_regexp_selected?(record, ins, receiver, call_arguments, world_out, heap_out, argc: argc) : nil
              native_split_regexp = !native_split_regexp_state.nil?
              # Keep the existing closed/conditional summaries ahead of the
              # catalog-wide type fallback. The latter is only the fallback
              # for an otherwise valid internal annotation.
              native_core_normal_projection &&= !native_core_array && !native_core_string && !native_split_regexp
              method_value_factory = !call_layout_unknown && !block_send && method == 'method' && native_method_factory_selected?(receiver, regs.fetch(a + 1) { unknown('type', 'missing method name') }, world_out, argc: argc)
              method_value_call = !call_layout_unknown && !block_send && %w[call []].include?(method) && native_method_call_selected?(receiver, method, world_out, argc: argc)
              method_proc_call = !call_layout_unknown && !block_send && %w[call []].include?(method) && native_method_proc_call_selected?(receiver, method, world_out, argc: argc)
              method_value_to_proc = !call_layout_unknown && !block_send && method == 'to_proc' && argc == 0 && native_method_call_selected?(receiver, method, world_out, argc: argc)
              native_block_given = !call_layout_unknown && !block_send && method == 'block_given?' && argc == 0 &&
                native_block_given_selected?(receiver, world_out, incoming, block_context, chain, op)
              native_object_class = !call_layout_unknown && !block_send && method == 'class' && argc == 0 &&
                native_object_class_selected?(receiver, world_out)
              native_class_new = !call_layout_unknown && !block_send && method == 'new' && native_class_new_selected?(receiver, world_out)
              native_not = !call_layout_unknown && !block_send && method == '!' && native_truthiness_not_selected?(receiver, world_out, argc: argc)
              native_object_not_equal = !call_layout_unknown && !block_send && method == '!=' &&
                native_object_not_equal_selected?(receiver, world_out, argc: argc)
              native_object_not_equal_readonly = native_object_not_equal &&
                native_object_not_equal_equality_closed?(receiver, call_arguments.first, world_out)
              native_is_a = !call_layout_unknown && !block_send && method == 'is_a?' && native_is_a_selected?(receiver, regs.fetch(a + 1) { unknown('type', 'missing is_a? argument') }, world_out, argc: argc)
              native_hash_each = !call_layout_unknown && argc == 0 && %w[each each_pair].include?(method) && native_hash_each_selected?(receiver, method, block_fact, world_out)
              native_proc_call = !call_layout_unknown && !block_send && %w[call []].include?(method) && native_proc_call_selected?(receiver, method, world_out, argc: argc)
              native_catch = !call_layout_unknown && block_send && method == 'catch' && native_catch_selected?(receiver, block_fact, world_out, argc: argc, op: op)
              has_fixed_annotation = ins['core_fixed'].is_a?(Hash)
              fixed_target = !call_layout_unknown && fixed_core_target(record, ins, receiver, world_out, argc: argc, block_send: block_send)
              @last_lookup_unknown = false
              @last_dispatch_partial = false
              @last_dispatch_reason = nil
              @last_dispatch_receiver_bindings = {}
              targets = if intrinsic_tagged
                @last_lookup_unknown = !intrinsic_operation
                []
              elsif raise_proof
                @last_lookup_unknown = false
                []
              elsif has_fixed_annotation
                @last_lookup_unknown = fixed_target.nil?
                fixed_target ? [fixed_target] : []
              elsif method_value_factory || method_value_call || method_proc_call || method_value_to_proc || native_block_given || native_object_class || native_catch
                method_targets = (method_value_call || method_proc_call) ? method_value_call_targets(receiver) : []
                @last_lookup_unknown = (method_value_call || method_proc_call) && method_targets.empty?
                method_targets
              elsif call_layout_unknown
                @last_lookup_unknown = false
                []
              elsif native_proc_call
                @last_lookup_unknown = false
                []
              elsif native_class_new || native_scalar || native_array_size || native_array_edge || native_array_get || native_array_append || native_core_array || native_core_string || native_core_normal_projection || native_split_regexp || native_not || native_object_not_equal || native_is_a || native_hash_each
                @last_lookup_unknown = false
                []
              elsif native_integer_compare_send
                @last_lookup_unknown = false
                []
              elsif to_s_partition
                if to_s_partition['saved_values'].empty?
                  @last_lookup_unknown = !to_s_partition['unresolved_values'].empty?
                  @last_dispatch_partial = !to_s_partition['unresolved_values'].empty? &&
                    !to_s_partition['native_values'].empty?
                  @last_dispatch_reason = 'to_s has an uncovered receiver arm or crosses an unmodeled lookup barrier' if @last_lookup_unknown
                  []
                else
                  saved_receiver = known(to_s_partition['saved_values'])
                  saved_targets = dispatch(saved_receiver, method, world_out)
                  if !@last_lookup_unknown && !@last_dispatch_partial && saved_targets.any?
                    if to_s_partition['unresolved_values'].any?
                      @last_lookup_unknown = true
                      @last_dispatch_partial = true
                      @last_dispatch_reason = 'to_s has an uncovered receiver arm or crosses an unmodeled lookup barrier'
                    end
                    saved_targets
                  else
                    @last_lookup_unknown = true
                    @last_dispatch_partial = !to_s_partition['native_values'].empty?
                    @last_dispatch_reason ||= 'to_s saved lookup is not an exact public saved mapping'
                    []
                  end
                end
              elsif DYNAMIC_SENDS.include?(method) || WORLD_BARRIERS.include?(method)
                @last_lookup_unknown = true
                []
              else
                dispatch(receiver, method, world_out)
              end
              dispatch_lookup_unknown = @last_lookup_unknown
              dispatch_partial = @last_dispatch_partial
              dispatch_reason = @last_dispatch_reason
              dispatch_receiver_bindings = @last_dispatch_receiver_bindings
              rbs_native_path = native_scalar || native_array_size || native_array_edge || native_array_get ||
                native_array_append || native_core_array || native_core_string || native_core_normal_projection ||
                native_split_regexp || native_integer_compare_send || native_block_given || native_object_class ||
                native_not || native_object_not_equal || native_is_a || native_hash_each || native_proc_call ||
                native_catch || native_class_new || method_value_factory || method_value_call || method_proc_call ||
                method_value_to_proc || raise_proof
              saved_core_rbs_contract = if !rbs_native_path
                saved_core_rbs_contract_for_call(receiver, method, argc, call_arguments,
                  block_send: block_send, call_layout_supported: rbs_call_layout_supported,
                  op: op, intrinsic_tagged: intrinsic_tagged || !ins['core_operation'].nil?,
                  fixed_annotation: ins['core_fixed'].is_a?(Hash), raise_proof: raise_proof,
                  targets: targets, dispatch_lookup_unknown: dispatch_lookup_unknown,
                  dispatch_partial: dispatch_partial, world: world_out)
              end
              rbs_body_analysis = saved_core_rbs_contract && @core_body_mode == 'analyze' &&
                saved_core_rbs_contract['exact_snapshot_lookup'] &&
                saved_core_rbs_contract['entries'].one? && targets.one?
              rbs_native_forwarder = if saved_core_rbs_contract && !rbs_body_analysis
                saved_core_rbs_native_forwarder_for_call(saved_core_rbs_contract, receiver,
                  world_out, heap_out, argc: argc, block_send: block_send,
                  call_layout_unknown: call_layout_unknown)
              end
              rbs_boundary_application = saved_core_rbs_contract && !rbs_body_analysis
              closed_native_normal = !call_layout_unknown && !block_send &&
                (native_scalar || native_array_size || native_array_edge || native_array_get || native_array_append || native_core_array || native_core_string ||
                  native_integer_compare_send || !!native_not || (native_split_regexp && native_split_regexp_state[:normal] &&
                    !native_split_regexp_state[:type_error] && !native_split_regexp_state[:runtime_error] &&
                    !native_split_regexp_state[:range_error]))
              closed_saved_candidate = !call_layout_unknown && !block_send && argc == 0 && targets.one? && !dispatch_lookup_unknown &&
                receiver['unknowns'].empty? && world_out['unknowns'].empty? &&
                closed_simple_saved_mapping?(targets.first[0], targets.first[1], argc: argc, block_send: block_send)
              closed_normal_call = closed_native_normal || closed_saved_candidate
              site = {'irep' => id, 'pc' => ins['pc'], 'method' => method,
                'call_context' => chain, 'receiver_values' => receiver['values'],
                'receiver_unknowns' => receiver['unknowns'],
                'candidate_target_mappings' => (targets.map(&:first) +
                  (to_s_partition ? to_s_partition['saved_candidate_mappings'] : [])).uniq.sort,
                'dispatch_unknowns' => (!call_layout_unknown && receiver['unknowns'].empty? && world_out['unknowns'].empty? && !dispatch_lookup_unknown) ? [] : [{'kind' => 'dispatch_world', 'reason' => receiver_upper_bound ? 'nominal receiver class is only an upper bound; runtime dispatch class is unresolved' : call_layout_unknown ? 'packed arguments or block layout is unsupported' : dispatch_reason || (dispatch_lookup_unknown ? 'snapshot lookup crosses alias/native/undef barrier' : receiver['unknowns'].empty? ? 'dispatch world changed since snapshot' : 'unknown receiver')}],
                'world_in' => world_out, 'world_effect' => nil,
                'call_context_id' => Digest::SHA256.hexdigest([id, chain, context_key].to_json)[0, 16],
                'receiver_fact_digest' => Digest::SHA256.hexdigest(fact_key(receiver).to_json)[0, 16],
                'world_fact_digest' => Digest::SHA256.hexdigest(fact_key(world_out).to_json)[0, 16]}
              if saved_core_rbs_contract
                site['standard_core_rbs_contract'] = saved_core_rbs_contract['provenance']
                site['standard_core_rbs_dispatch'] = {
                  'snapshot_lookup_exact' => saved_core_rbs_contract['exact_snapshot_lookup'],
                  'snapshot_world_known' => saved_core_rbs_contract['world_known'],
                  'nominal_receiver' => saved_core_rbs_contract['nominal_receiver'],
                  'runtime_dispatch_closed' => false,
                  'retention_authorized' => false
                }
                site['normal_type_projection_kind'] = 'standard-rbs'
                site['normal_effects_open'] = 'saved body effects, world, heap, callback, raise, and control are not summarized by RBS'
              end
              site['native_operation'] = 'Class#new' if native_class_new
              site['native_operation'] = 'Kernel#method (saved Method value construction)' if method_value_factory
              method_name = regs.fetch(a + 1, unknown('type', 'missing method name'))['values'].first&.fetch('literal', nil)
              site['saved_method_target'] = resolve_method_value_target(receiver, method_name, world_out)&.first if method_value_factory
              site['native_operation'] = 'Method#call (saved target invocation)' if method_value_call
              site['native_operation'] = 'Proc#call (Method#to_proc saved target invocation)' if method_proc_call
              site['native_operation'] = 'Method#to_proc (saved Method closure construction)' if method_value_to_proc
              site['native_operation'] = 'Kernel#block_given? (lexical no-block frame)' if native_block_given
              site['native_operation'] = 'Kernel#class (saved object class)' if native_object_class
              site['native_operation'] = 'Kernel#catch (known block callback)' if native_catch
              site['native_operation'] = 'Proc#call (known closure invocation)' if native_proc_call && !method_proc_call
              site['core_fixed_target'] = {'owner' => fixed_target[0].split('#', 2).first, 'name' => method, 'irep' => fixed_target[1]} if fixed_target
              site['core_operation'] = ins['core_operation'] if intrinsic_tagged
              site['native_operation'] = 'Kernel#raise (closed RAISE-only arm)' if raise_proof
              if native_scalar
                site['native_operation'] = if native_to_s_only
                  singleton_scalar_to_s = receiver['values'].one? &&
                    %w[String Integer].include?(receiver['values'].first['class'])
                  singleton_scalar_to_s ?
                    (receiver['values'].first['class'] == 'Integer' ? 'Integer#to_s' : 'String#to_s') :
                    'per-value exact native to_s selection'
                elsif method == 'to_s'
                  receiver['values'].first['class'] == 'Integer' ? 'Integer#to_s' : 'String#to_s'
                elsif method == '__to_int'
                  'Integer#__to_int tagged-immediate passthrough'
                else
                  'Integer#to_i/to_int'
                end
              end
              site['native_operation'] = "Array##{method} (selected native size arm)" if native_array_size
              site['native_operation'] = "Array##{method} (selected native element arm)" if native_array_edge
              site['native_operation'] = 'Array#[] (selected native integer index arm)' if native_array_get
              site['native_operation'] = 'Array#<< (NORMAL self; native append effect remains open)' if native_array_append
              site['native_operation'] = "CoreOperations::#{ins['core_operation']} (typed Array operation)" if native_core_array
              site['array_range_proof'] = core_array_range_proof if core_array_range_proof
              site['string_byte_range_proof'] = core_string_byte_range_proof if core_string_byte_range_proof
              site['native_operation'] = 'Object#is_a?' if native_is_a
              site['native_operation'] = 'Object#! (truthiness)' if native_not
              if native_object_not_equal
                site['native_operation'] = if native_object_not_equal_readonly
                  'BasicObject#!= (NORMAL Boolean; sealed Integer/NilClass == path)'
                else
                  'BasicObject#!= (NORMAL Boolean projection; dynamic == effects remain open)'
                end
                site['normal_type_projection_kind'] = 'boolean'
                if native_object_not_equal_readonly
                  site['normal_effects_open'] = 'none (selected Integer/NilClass equality arms are read-only)'
                  site['delegated_equality_proof'] = 'all receiver/argument pairs are immediate Integer or NilClass; Integer#== and NilClass/Object#== lookup barriers are exact'
                else
                  site['normal_effects_open'] = 'callbacks'
                  site['callback_selector'] = '=='
                  site['callback_dispatch_unknowns'] = [{'kind' => 'dispatch_world',
                    'reason' => 'Object#!= dynamically sends == and normalizes only its status-zero return by truthiness'}]
                end
              end
              site['native_operation'] = "CoreOperations::#{ins['core_operation']}" if native_core_string
              if native_core_normal_projection
                site['native_operation'] = "CoreOperations::#{ins['core_operation']} (NORMAL type projection; effects remain open)"
                # The annotation selects a direct internal operation; an
                # unknown method-table snapshot does not turn it into a user SEND.
                site['dispatch_unknowns'] = []
              end
              site['native_operation'] = "Integer##{method} (selected immediate comparison arm)" if native_integer_compare_send
              site['native_operation'] = 'regexp://split/data reader + GuestHost.put (dynamic Array<String>, optional MatchData spans)' if native_split_regexp
              site['native_operation'] = "Hash##{method}" if native_hash_each
              site['block_fact'] = block_fact if block_send
              site['normal_path_only'] = true if normal_path_only || inherited_normal_only
              site['native_operation'] = "CoreOperations::#{intrinsic_operation} direct native-only" if intrinsic_operation
              site['dispatch_unknowns'] = [] if intrinsic_operation
              site['closed_normal_candidate'] = true if closed_normal_call
              @unknowns.concat(receiver['unknowns'].map { |u| u.merge('at' => "IREP #{id} pc #{ins['pc']} #{method} receiver") })
              if intrinsic_tagged && !intrinsic_operation
                closed_normal_call = false
                reason = "IREP #{id} pc #{ins['pc']}: malformed compiler intrinsic annotation (#{intrinsic_error || 'catalog mismatch'})"
                site['dispatch_unknowns'] = [{'kind' => 'dispatch_world', 'reason' => reason}]
                @query_fallback ||= reason
                terminal = true; terminal_value = unknown('type', reason); terminal_world = unknown('dispatch_world', reason)
                heap_out = heap_unknown(reason)
                site['world_out'] = terminal_world
                site['world_effect'] = terminal_world
              elsif intrinsic_operation
                returned = intrinsic_fact['value']
                if intrinsic_operation == '__core_nil'
                  returned = core_nil_predicate_partition(record, ins, receiver, returned,
                    flow_before, regs_before, destination: a)
                end
                world_out = intrinsic_fact['world']
                heap_out = intrinsic_fact['heap']
                if intrinsic_fact['terminal_reason']
                  reason = "IREP #{id} pc #{ins['pc']}: #{intrinsic_fact['terminal_reason']}"
                  @query_fallback ||= reason
                  closed_normal_call = false
                  terminal = true; terminal_value = unknown('type', reason)
                  terminal_world = unknown('dispatch_world', reason)
                  heap_out = heap_unknown(reason)
                  site['dispatch_unknowns'] = [{'kind' => 'dispatch_world', 'reason' => reason}]
                  site['world_effect'] = terminal_world; site['world_out'] = terminal_world
                  enqueue_query_exception_routes(record, ins['pc'], call_regs_before, terminal_world, heap_out, states, worklist, pending)
                else
                  closed_normal_call = !!intrinsic_fact['closed']
                  regs[a] = returned
                  site['world_effect'] = intrinsic_fact['closed'] ? world_out : unknown('dispatch_world', intrinsic_fact['reason'] || 'direct intrinsic effects are unresolved')
                  site['world_out'] = world_out
                  site['outcome_summary'] = closed_normal_summary(returned, world_out, heap_out, intrinsic_fact['proof']) if intrinsic_fact['closed']
                  @query_fallback ||= intrinsic_fact['reason'] unless intrinsic_fact['closed']
                end
              elsif rbs_boundary_application
                site.delete('closed_normal_candidate')
                @core_rbs_metrics['boundary_contracts_applied'] += 1
                @core_rbs_metrics['saved_bodies_skipped'] += saved_core_rbs_contract['entries'].length
                if saved_core_rbs_contract['exact_snapshot_lookup']
                  @core_rbs_metrics['exact_dispatch_contract_sites'] += 1
                else
                  @core_rbs_metrics['dispatch_unresolved_contract_sites'] += 1
                end
                @core_rbs_metrics['unsupported_shape_contract_sites'] += 1 unless saved_core_rbs_contract['supported_normal_type']
                @core_rbs_metrics['nominal_receiver_contract_sites'] += 1 if saved_core_rbs_contract['nominal_receiver']
                if rbs_native_forwarder
                  application = saved_core_rbs_native_normal_fact(saved_core_rbs_contract,
                    rbs_native_forwarder, id, ins['pc'], method)
                  compatible = application['compatible']
                  returned = application['fact']
                  site['normal_type_projection_kind'] = application['projection_kind']
                  callsite_has_unknown = false
                  callsite_has_raise = false
                  closed_normal_call = true
                  flow_call_readonly = true
                  regs[a] = returned if a.is_a?(Integer)
                  site['normal_return_projection'] = returned
                  site['standard_core_rbs_normal_type_status'] = 'typed'
                  site['standard_core_rbs_dispatch']['runtime_dispatch_closed'] = true
                  site['standard_core_rbs_dispatch']['native_forwarder_authenticated'] = true
                  site['standard_core_rbs_native_forwarder'] = {
                    'proof' => rbs_native_forwarder['proof'],
                    'operation' => rbs_native_forwarder['operation'],
                    'native_normal_fact' => rbs_native_forwarder['normal_fact'],
                    'compatible_with_rbs_normal_type' => compatible,
                    'rbs_normal_type' => saved_core_rbs_contract['normal_type'],
                    'rbs_constraint' => compatible ? 'satisfied; native-proven refinements retained' : 'mismatch; RBS NORMAL fact applied'
                  }
                  site['native_operation'] = "CoreOperations::#{rbs_native_forwarder['operation']} (authenticated compiler forwarder)"
                  site['normal_effects_open'] = 'none (existing native summary preserves dispatch world and heap; no callback or RAISE arm)'
                  site['world_effect'] = world_out
                  site['world_out'] = world_out
                  site['heap_out'] = heap_copy(heap_out)
                  site['outcome_family'] = 'NORMAL'
                  proof = "authenticated compiler forwarder for #{rbs_native_forwarder['operation']} with existing native effect/control summary; standard RBS NORMAL type #{compatible ? 'satisfied' : 'takes priority'}"
                  site['outcome_summary'] = closed_normal_summary(returned, world_out, heap_out, proof)
                else
                  reason = "IREP #{id} pc #{ins['pc']}: standard core RBS caller boundary types NORMAL only; effects/control remain uninspected"
                  returned = saved_core_rbs_contract['normal_fact']
                  world_out = unknown('dispatch_world', reason)
                  heap_out = heap_unknown(reason)
                  closed_normal_call = false
                  site['normal_return_projection'] = returned
                  site['normal_type_projection_kind'] = saved_core_rbs_contract['supported_normal_type'] ?
                    'standard-rbs' : 'standard-rbs-unsupported'
                  site['standard_core_rbs_normal_type_status'] = saved_core_rbs_contract['supported_normal_type'] ?
                    'typed' : 'untyped-or-unsupported'
                  regs[a] = returned if a.is_a?(Integer)
                  site['normal_effects_open'] = 'body_not_analyzed; heap/world/callback/raise/control open'
                  site['world_effect'] = world_out
                  site['world_out'] = world_out
                  site['heap_out'] = heap_copy(heap_out)
                  site['outcome_family'] = 'NORMAL+UNKNOWN+RAISE'
                  merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'may_normal' => true,
                    'may_nonlocal_return' => true, 'unknown_control' => true,
                    **(saved_core_rbs_contract['supported_normal_type'] ? {
                      'normal_value_projection' => returned.dup,
                      'normal_projection_contract' => NORMAL_PROJECTION_OUTCOME_CONTRACT
                    } : {}),
                    'reason' => "#{reason}; RBS effects/control remain uninspected",
                    'value' => unknown('type', "#{reason}; arbitrary control payload"),
                    'world' => world_out, 'heap' => heap_copy(heap_out)}, irep_id: id)
                  callsite_has_unknown = true
                  callsite_has_raise = true
                  record_open_core_operation_raise!(raise_outcomes, record, ins, call_regs_before,
                    world_out, heap_out, states, worklist, pending,
                    "#{reason}; RBS does not summarize RAISE")
                  @query_fallback ||= reason
                  @unknowns << {'kind' => 'standard_core_rbs_effects', 'reason' => reason,
                    'at' => "IREP #{id} pc #{ins['pc']}", 'method' => method}
                  unless saved_core_rbs_contract['supported_normal_type']
                    @core_rbs_diagnostics << {'kind' => 'rbs_unsupported_normal_return_shape',
                      'irep' => id, 'pc' => ins['pc'], 'method' => method,
                      'entries' => saved_core_rbs_contract['provenance']['entries']}
                  end
                end
              elsif !native_core_normal_projection && !native_object_not_equal &&
                  (call_layout_unknown || receiver['unknowns'].any? || !world_out['unknowns'].empty? || (dispatch_lookup_unknown && !dispatch_partial))
                closed_normal_call = false
                site.delete('closed_normal_candidate')
                record_site(site)
                reason = receiver_upper_bound ? "IREP #{id} pc #{ins['pc']}: nominal receiver class is only an upper bound; runtime dispatch class is unresolved" : call_layout_unknown ? "IREP #{id} pc #{ins['pc']}: packed argument/block layout is unsupported" : "IREP #{id} pc #{ins['pc']}: #{method} dispatch is not proven"
                @query_fallback ||= reason
                returned = unknown('type', reason)
                normal_projection = apply_conversion_return_contract(method, returned, site, id, ins['pc'])
                site['normal_return_projection'] = normal_projection
                regs[a] = normal_projection if a.is_a?(Integer)
                world_out = unknown('dispatch_world', reason)
                heap_out = heap_unknown(reason)
                site['world_effect'] = world_out
                site['heap_out'] = heap_copy(heap_out)
                merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
                  'value' => returned, 'normal_value_projection' => normal_projection,
                  'world' => world_out, 'heap' => heap_copy(heap_out)}, irep_id: id)
                enqueue_query_exception_routes(record, ins['pc'], call_regs_before, world_out, heap_out, states, worklist, pending)
                site['world_out'] = world_out
              else
                call_in = {0 => (method_value_call || method_proc_call) ? method_value_call_receiver(receiver) : receiver}
                if argc
                  argc.times { |n| call_in[n + 1] = regs.fetch(a + n + 1) { unknown('type', "IREP #{id} pc #{ins['pc']}: argument #{n + 1} missing") } }
                end
                call_in[-1] = block_fact if block_send
                returned = nil; child_world = nil; child_heap = nil
                if to_s_partition && !to_s_partition['native_values'].empty?
                  returned = native_scalar_result(known(to_s_partition['native_values']), 'to_s', heap: heap_out)
                  child_world = world_out
                  child_heap = heap_copy(heap_out)
                end
                child_chain = chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => targets.first&.first || 'native'}]
                child_chain.last['normal_path_only'] = true if normal_path_only || inherited_normal_only
                invocations = if method_value_call || method_proc_call
                  method_value_call_bindings(receiver)
                elsif !dispatch_receiver_bindings.empty?
                  dispatch_receiver_bindings.flat_map do |(key, target_id), values|
                    values.map { |value| [key, target_id, known([value])] }
                  end
                else
                  targets.map { |key, target_id| [key, target_id, call_in[0]] }
                end
                invocation_outcomes = if native_proc_call && !method_proc_call
                  callback_chain = chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => 'Proc#call'}]
                  callback_chain.last['normal_path_only'] = true if normal_path_only || inherited_normal_only
                  [['Proc#call', nil, call_in[0], {'outcomes' => invoke_known_proc_outcomes(receiver, call_in,
                    id, ins, world_out, depth, callback_chain, heap: heap_out)}]]
                else
                  invocations.map do |key, target_id, target_receiver|
                    target_chain = chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => key}]
                    target_chain.last['normal_path_only'] = true if normal_path_only || inherited_normal_only
                    if fixed_target && key == fixed_target.first && target_id == fixed_target.last
                      target_chain.last['lexical_global_owner'] = fixed_target.first.split('#', 2).first
                    end
                    invocation_in = call_in.merge(0 => target_receiver)
                    out = invoke(target_id, invocation_in, target_chain, depth + 1, world_out, heap: heap_out)
                    if rbs_body_analysis && saved_core_rbs_contract['entries'].one? &&
                        key == saved_core_rbs_contract['entries'].first['key'] &&
                        target_id == saved_core_rbs_contract['entries'].first['target_id']
                      @core_rbs_metrics['saved_bodies_analyzed'] += 1
                      @core_rbs_metrics['boundary_contracts_applied'] += 1
                      @core_rbs_metrics['exact_dispatch_contract_sites'] += 1
                      out = apply_saved_core_rbs_contract_to_invocation(out,
                        saved_core_rbs_contract, site, id, ins['pc'], callee_id: target_id)
                    end
                    [key, target_id, target_receiver, out]
                  end
                end
                invoked_closed = !invocation_outcomes.empty?
                callsite_has_raise = false
                callsite_has_unknown = false
                invocation_outcomes.each do |_key, _target_id, _target_receiver, out|
                  variants = Array(out['outcomes'])
                  normal_variants = variants.select { |variant| variant['family'] == 'NORMAL' }
                  normal_variants.each do |variant|
                    returned = bounded_outcome_fact_join(returned, variant['value'], 'type',
                      "IREP #{id} pc #{ins['pc']}: NORMAL outcome value union exceeded the bound")
                    child_world = query_join(child_world, variant['world'])
                    child_heap = heap_accumulate(child_heap, variant['heap'])
                  end
                  variants.select { |variant| variant['family'] == 'UNKNOWN' }.each do |variant|
                    callsite_has_unknown = true
                    propagated = variant.dup
                    propagated['family'] = 'UNKNOWN'
                    propagated['may_normal'] = variant['may_normal'] == true
                    propagated['reason'] ||= 'callee outcome unresolved'
                    propagated['world'] ||= unknown('dispatch_world', 'callee UNKNOWN world missing')
                    propagated['heap'] ||= heap_unknown('callee UNKNOWN heap missing')
                    merge_query_outcome!(unknown_outcomes, propagated, irep_id: id)
                    if variant['may_normal']
                      reason = variant['reason'] || 'callee UNKNOWN may return normally with changed state'
                      normal_projection = if status_zero_normal_projection?(variant)
                        variant['normal_value_projection']
                      else
                        unknown('type', reason)
                      end
                      returned = bounded_outcome_fact_join(returned, normal_projection, 'type', reason)
                      child_world = query_join(child_world, unknown('dispatch_world', reason))
                      child_heap = heap_accumulate(child_heap, heap_unknown(reason))
                    end
                  end
                  variants.select { |variant| variant['family'] == 'RAISE' }.each do |variant|
                    callsite_has_raise = true
                    routes = @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE')
                    routed_any = false
                    routes.each do |route|
                      next unless %w[rescue ensure].include?(route['action'])
                      handler = route['handler']; handler_index = index_by_pc[handler['target']]
                      next unless handler_index
                      routed = {'status' => 1, 'value' => variant['value'], 'target' => nil,
                        'handler' => query_handler_identity(id, handler),
                        'slot' => query_pending_slot(record, handler['target'], op: 'EXCEPT'), 'origin_pc' => ins['pc']}
                      enqueue_query_state(states, worklist, handler_index, call_regs_before,
                        variant['world'], variant['heap'], pending_with_event(pending, routed))
                      record_query_pending_outcome(id, ins['pc'], routed, variant['world'], variant['heap'])
                      routed_any = true
                    end
                    unless routed_any
                      merge_query_outcome!(raise_outcomes, {'family' => 'RAISE', 'value' => variant['value'],
                        'world' => variant['world'], 'heap' => variant['heap'], 'status' => 1}, irep_id: id)
                    end
                  end
                  invoked_closed &&= !!out['closed_normal']
                end
                closed_normal_call = closed_native_normal || (closed_saved_candidate && invoked_closed)
                closed_normal_call = false if closed_saved_candidate && !invoked_closed
                if returned
                  world_out = child_world || unknown('dispatch_world', "#{method} target has no modeled normal return")
                  heap_out = child_heap || heap_unknown("#{method} target has no modeled heap return")
                elsif (callsite_has_raise || callsite_has_unknown) && invocation_outcomes.any?
                  # The saved callee has only abrupt outcomes. Do not reinterpret
                  # a missing NORMAL value as an opaque native call result.
                  nil
                elsif method_value_factory
                  returned = build_method_value_fact(receiver, regs.fetch(a + 1), id, ins, world_out)
                elsif method_value_to_proc
                  returned = build_method_proc_fact(receiver, id, ins)
                elsif native_block_given
                  returned = known([{'class' => 'FalseClass', 'kind' => 'instance'}])
                elsif native_catch
                  returned, world_out, heap_out = invoke_catch(block_fact, call_in, id, ins, world_out, depth, chain, heap: heap_out)
                  if !world_out['unknowns'].empty?
                    merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'reason' => 'catch callback/control outcome is unresolved',
                      'world' => world_out, 'heap' => heap_copy(heap_out)}, irep_id: id)
                    callsite_has_unknown = true
                  end
                elsif native_object_class
                  returned = known(receiver['values'].map do |value|
                    value['kind'] == 'class' ? {'class' => 'Class', 'kind' => 'class'} : {'class' => value['class'], 'kind' => 'class'}
                  end)
                elsif raise_proof
                  site['outcome_family'] = 'RAISE'
                  site['outcome_summary'] = raise_proof
                  site['world_out'] = raise_proof['world']
                  site['world_effect'] = raise_proof['world']
                  raise_fact = known([raise_proof['exception']])
                  raise_route = @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE').first
                  handler = raise_route && %w[rescue ensure].include?(raise_route['action']) ? raise_route['handler'] : nil
                  handler_index = handler && index_by_pc[handler['target']]
                  if handler && handler_index
                    routed = {'status' => 1, 'value' => raise_fact, 'target' => nil,
                      'handler' => query_handler_identity(id, handler),
                      'slot' => query_pending_slot(record, handler['target'], op: 'EXCEPT'), 'origin_pc' => ins['pc']}
                    enqueue_query_state(states, worklist, handler_index, call_regs_before, world_out, heap_out,
                      pending_with_event(pending, routed))
                    record_query_pending_outcome(id, ins['pc'], routed, world_out, heap_out)
                    terminal = true; routed_control = true
                  else
                    reason = "IREP #{id} pc #{ins['pc']}: exact RAISE escapes without an in-IREP handler summary"
                    terminal = true; abrupt_terminal = true
                    terminal_value = raise_fact
                    terminal_world = world_out
                    merge_query_outcome!(raise_outcomes, {'family' => 'RAISE', 'value' => raise_fact,
                      'world' => world_out, 'heap' => heap_copy(heap_out), 'status' => 1}, irep_id: id)
                  end
                elsif native_hash_each
                  returned, world_out, heap_out = invoke_hash_each(receiver, block_fact, id, ins, world_out, depth, chain, heap: heap_out)
                elsif native_class_new
                  returned, world_out, heap_out = class_new(receiver, call_in, id, ins, world_out, depth, chain, heap: heap_out)
                elsif native_split_regexp
                  split_type_error = native_split_regexp_state[:type_error]
                  split_runtime_error = native_split_regexp_state[:runtime_error]
                  split_range_error = native_split_regexp_state[:range_error]
                  split_heap_before = heap_copy(heap_out)
                  returned, heap_out = if !native_split_regexp_state[:normal]
                    [nil, split_heap_before]
                  else
                    core_split_regexp_result(id, ins, chain, heap_out,
                      block_context: block_context, loose_block: loose_block)
                  end
                  raise_facts = []
                  raise_facts << known([{'class' => 'TypeError', 'kind' => 'exception'}]) if split_type_error
                  raise_facts << known([{'class' => 'RuntimeError', 'kind' => 'exception'}]) if split_runtime_error
                  raise_facts << known([{'class' => 'RangeError', 'kind' => 'exception'}]) if split_range_error
                  callsite_has_raise = true
                  raise_facts.each do |raise_fact|
                    routes = @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE')
                    routed_any = false
                    routes.each do |route|
                      next unless %w[rescue ensure].include?(route['action'])
                      handler = route['handler']; handler_index = index_by_pc[handler['target']]
                      next unless handler_index
                      routed = {'status' => 1, 'value' => raise_fact, 'target' => nil,
                        'handler' => query_handler_identity(id, handler),
                        'slot' => query_pending_slot(record, handler['target'], op: 'EXCEPT'), 'origin_pc' => ins['pc']}
                      raise_heap = split_heap_before
                      enqueue_query_state(states, worklist, handler_index, call_regs_before,
                        world_out, raise_heap, pending_with_event(pending, routed))
                      record_query_pending_outcome(id, ins['pc'], routed, world_out, raise_heap)
                      routed_any = true
                    end
                    unless routed_any
                      raise_heap = split_heap_before
                      merge_query_outcome!(raise_outcomes, {'family' => 'RAISE', 'value' => raise_fact,
                        'world' => world_out, 'heap' => heap_copy(raise_heap), 'status' => 1}, irep_id: id)
                    end
                  end
                  if returned.nil?
                    terminal = true
                    routed_control = @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE').any? do |route|
                      %w[rescue ensure].include?(route['action']) && index_by_pc.key?(route.dig('handler', 'target'))
                    end
                    abrupt_terminal = !routed_control
                  end
                elsif native_core_array
                  returned = core_array_operation_result(ins['core_operation'], receiver, call_arguments.first, heap_out,
                    in_bounds: !core_array_range_proof.nil?)
                elsif native_core_string
                  returned = core_string_operation_result(receiver, ins['core_operation'], heap_out, world_out)
                elsif native_core_normal_projection
                  returned = core_operation_normal_projection(ins['core_operation'], receiver, call_arguments,
                    in_bounds: !core_string_byte_range_proof.nil?)
                  if ins['core_operation'] == '__core_nil'
                    returned = core_nil_predicate_partition(record, ins, receiver, returned,
                      flow_before, regs_before, destination: a)
                  end
                  site['normal_type_projection_kind'] = CORE_OPERATION_NORMAL_TYPES.fetch(ins['core_operation']).to_s

                  effect = core_operation_effect_kind(ins['core_operation'])
                  if ins['core_operation'] == '__core_string_add' &&
                      !core_string_add_storage_proven?(call_arguments.first)
                    effect = :raw_storage_read
                  end
                  if effect != :preserve
                    reason = "IREP #{id} pc #{ins['pc']}: #{ins['core_operation']} NORMAL effects remain open (#{effect})"
                    if effect == :callbacks
                      world_out = unknown('dispatch_world', reason)
                      heap_out = heap_unknown(reason)
                      merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'may_normal' => true,
                        'reason' => reason, 'value' => unknown('type', reason),
                        'normal_value_projection' => returned, 'world' => world_out,
                        'heap' => heap_copy(heap_out)}, irep_id: id)
                      callsite_has_unknown = true
                    elsif effect == :world_write
                      world_out = unknown('dispatch_world', reason)
                    elsif effect == :heap_write
                      heap_out = heap_unknown(reason)
                    elsif effect == :symbol_registry_write
                      # The dynamic symbol registry is outside the modeled
                      # dispatch-world and heap domains. Keep the open effect
                      # on the callsite without poisoning its NORMAL result.
                    elsif effect == :raw_storage_read
                      # The native String concatenator reads raw storage from
                      # its second operand. Keep the NORMAL String upper bound,
                      # but do not carry heap facts across an unproved storage
                      # pointer; a non-NORMAL trap remains an UNKNOWN arm.
                      heap_out = heap_unknown(reason)
                      merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'may_normal' => false,
                        'reason' => reason, 'value' => unknown('type', reason),
                        'world' => world_out, 'heap' => heap_copy(heap_out)}, irep_id: id)
                      callsite_has_unknown = true
                    end
                    site['normal_effects_open'] = effect.to_s
                    site['world_effect'] = world_out if effect == :callbacks || effect == :world_write
                    site['heap_out'] = heap_copy(heap_out)
                    @query_fallback ||= reason if %i[callbacks raw_storage_read].include?(effect)
                  end

                  if CORE_OPERATION_OPEN_RAISE.include?(ins['core_operation'])
                    reason = "IREP #{id} pc #{ins['pc']}: #{ins['core_operation']} may raise on an unmodeled native/storage path"
                    callsite_has_raise = true
                    record_open_core_operation_raise!(raise_outcomes, record, ins, call_regs_before,
                      world_out, heap_out, states, worklist, pending, reason)
                    site['native_raise_open'] = true
                  end
                elsif native_integer_compare_send
                  returned = native_integer_compare_result
                elsif native_not
                  returned = known(receiver['values'].map do |value|
                    truthy = !%w[NilClass FalseClass].include?(value['class'])
                    {'class' => truthy ? 'FalseClass' : 'TrueClass', 'kind' => 'instance'}
                  end)
                elsif native_scalar
                  returned = native_scalar_result(receiver, method, heap: heap_out)
                elsif native_array_size
                  returned = native_array_size_result(receiver, method, heap_out)
                elsif native_array_edge
                  returned = native_array_edge_result(receiver, method, heap_out)
                elsif native_array_get
                  returned = native_array_index_result(receiver, call_arguments.first, heap_out)
                elsif native_array_append
                  returned = receiver
                  reason = "IREP #{id} pc #{ins['pc']}: native Array#<< NORMAL returns self; Array storage write and allocation failure remain open"
                  heap_out = heap_unknown(reason)
                  callsite_has_raise = true
                  site['normal_effects_open'] = 'heap_write'
                  site['heap_out'] = heap_copy(heap_out)
                  site['native_raise_open'] = true
                  site['world_effect'] = world_out
                  record_open_core_operation_raise!(raise_outcomes, record, ins, call_regs_before,
                    world_out, heap_out, states, worklist, pending, reason)
                elsif native_is_a
                  returned = native_is_a
                elsif native_object_not_equal
                  returned = boolean_fact([true, false])
                  unless native_object_not_equal_readonly
                    reason = "IREP #{id} pc #{ins['pc']}: BasicObject#!= may invoke dynamic == callbacks"
                    world_out = unknown('dispatch_world', reason)
                    heap_out = heap_unknown(reason)
                    callsite_has_unknown = true
                    callsite_has_raise = true
                    merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'may_normal' => true,
                      'reason' => reason, 'value' => unknown('type', reason),
                      'normal_value_projection' => returned,
                      'normal_projection_contract' => NORMAL_PROJECTION_OUTCOME_CONTRACT,
                      'world' => world_out, 'heap' => heap_copy(heap_out)}, irep_id: id)
                    record_open_core_operation_raise!(raise_outcomes, record, ins, call_regs_before,
                      world_out, heap_out, states, worklist, pending,
                      "IREP #{id} pc #{ins['pc']}: BasicObject#!= delegated == may raise")
                    site['normal_effects_open'] = 'callbacks'
                    site['world_effect'] = world_out
                    site['heap_out'] = heap_copy(heap_out)
                  end
                else
                  returned = native_result(method, receiver, id, ins, world_out, chain)
                  if method == 'dup' && native_dup_selected_fact?(receiver, world_out)
                    world_out = native_dup_world_effect(receiver, world_out)
                    heap_out = world_out['unknowns'].empty? ? native_dup_heap(heap_out, receiver, returned, id, ins, chain) : heap_unknown('native dup callback may mutate copied ivars')
                  else
                    reason = "IREP #{id} pc #{ins['pc']}: native #{method} return/effects contract is unmodeled"
                    world_out = unknown('dispatch_world', reason)
                    heap_out = heap_mark_unknown(heap_out, "IREP #{id} pc #{ins['pc']}: opaque native #{method} may mutate reachable fields")
                    @query_fallback ||= reason
                    @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{id} pc #{ins['pc']}"}
                    merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'reason' => reason,
                      'world' => world_out, 'heap' => heap_copy(heap_out)}, irep_id: id)
                    callsite_has_unknown = true
                  end
                  site['world_effect'] = world_out
                end
                mapped_conversion_violation = false
                if dispatch_partial
                  if returned && !raise_proof && RubyConversionReturnContract::CONTRACTS.key?(method)
                    mapped_contract = RubyConversionReturnContract.apply(selector: method, fact: returned,
                      subtype_of: method(:conversion_contract_subtype?))
                    if mapped_contract['status'] == 'contract_violation'
                      apply_conversion_return_contract(method, returned, site, id, ins['pc'])
                      mapped_conversion_violation = true
                    end
                  end
                  reason = dispatch_reason || 'some possible receiver classes have unresolved saved lookup or method_missing behavior'
                  @query_fallback ||= "IREP #{id} pc #{ins['pc']}: #{method} dispatch has an unresolved receiver alternative"
                  partial_value = unknown('type', reason)
                  partial_world = unknown('dispatch_world', reason)
                  partial_heap = heap_unknown(reason)
                  merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'may_normal' => true,
                    'reason' => reason, 'value' => partial_value,
                    'world' => partial_world, 'heap' => heap_copy(partial_heap)}, irep_id: id)
                  callsite_has_unknown = true
                  returned = bounded_outcome_fact_join(returned, partial_value, 'type', reason)
                  world_out = query_join(world_out, partial_world)
                  heap_out = heap_accumulate(heap_out, partial_heap)
                  closed_normal_call = false
                  site['partial_dispatch_alternative'] = {'family' => 'UNKNOWN', 'may_normal' => true,
                    'reason' => reason, 'value' => partial_value,
                    'world' => partial_world, 'heap' => heap_copy(partial_heap)}
                  site['world_effect'] = world_out
                end
                # The conversion type rule constrains the NORMAL return from
                # both the modeled saved target and any may-normal unresolved
                # receiver alternative. Keep the UNKNOWN outcome itself open;
                # its value/control/world/heap obligations are recorded above.
                if returned && !raise_proof && !mapped_conversion_violation
                  returned = apply_conversion_return_contract(method, returned, site, id, ins['pc'])
                end
                site['normal_return_projection'] = returned if returned && !raise_proof
                empty_native_hash_each = native_hash_each && receiver['values'].all? { |value| value['hash_shape'] == 'empty' }
                invalidate_hash_shapes!(regs, [receiver, *call_in.values]) unless native_is_a || native_not || empty_native_hash_each || closed_normal_call || raise_proof
                if closed_normal_call
                  proof = if closed_native_normal
                    native_to_s_only ? 'selected per-value exact native to_s arms' :
                    native_scalar ? "selected exact native #{receiver['values'].first && receiver['values'].first['class']}##{method} arm" :
                    native_core_array ? "compiler-annotated direct #{ins['core_operation']} read" :
                    native_array_size || native_array_edge ? "selected native Array##{method} read arm" :
                    native_array_get ? 'selected exact native Array#[] integer read arm; no guest conversion callback, exception, world, or heap write' :
                    native_array_append ? 'selected exact native Array#<< arm; status-zero returns the receiver, while Array storage effects and failures remain open' :
                    native_split_regexp ? 'fixed regexp://split/data Host reader plus GuestHost.put; NORMAL allocates Array<String> and capped calls construct MatchData, while Host/storage/limit failures use exact RAISE classes' :
                          native_core_string ? "compiler-annotated direct #{ins['core_operation']} primitive" : 'selected exact native Object#! truthiness arm'
                  else
                    'saved exact mapping with closed ENTER(0); RETSELF/RETURN_BLK body'
                  end
                  site.delete('closed_normal_candidate')
                  site['outcome_summary'] = closed_normal_summary(returned, world_out, heap_out, proof)
                else
                  site.delete('closed_normal_candidate')
                end
                site['world_out'] = world_out
                regs[a] = returned if a.is_a?(Integer) && !raise_proof
                if !returned && (callsite_has_raise || callsite_has_unknown) && invocation_outcomes.any?
                  terminal = true
                  raise_route = callsite_has_raise && @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE').any? { |route| %w[rescue ensure].include?(route['action']) }
                  unknown_route = callsite_has_unknown && @exception_routes.routes(record: record, pc: ins['pc'], family: 'UNKNOWN').any? { |route| %w[rescue ensure].include?(route['action']) }
                  routed_control = raise_route || unknown_route
                  abrupt_terminal = !routed_control
                end
              end
              record_unknown_control_outcome(record, ins, world_out, heap_out) if has_catch_handlers &&
                (callsite_has_unknown || dispatch_lookup_unknown) && !raise_proof && !intrinsic_operation
              enqueue_query_exception_routes(record, ins['pc'], call_regs_before, world_out, heap_out, states, worklist, pending) if callsite_has_unknown
              direct_readonly = !!rbs_native_forwarder || native_scalar || native_array_size || native_array_edge || native_array_get ||
                native_core_array || native_integer_compare_send || native_not || native_is_a || native_object_class ||
                native_core_string_index || native_object_not_equal_readonly ||
                native_split_regexp || (native_core_string &&
                  CoreOperations::CATALOG.dig(ins['core_operation'], 3) == 'read' &&
                  CoreOperations::CATALOG.dig(ins['core_operation'], 4).empty?)
              flow_call_readonly = !!returned && !callsite_has_unknown && !callsite_has_raise && !native_array_append &&
                Array(world_out['unknowns']).empty? &&
                direct_readonly
              record_site(site)
            end
          end
        end
        flow_out = query_flow_transfer(flow_before, record, ins, regs_before, regs,
          native_core_array: !!native_core_array, native_core_string_index: !!native_core_string_index,
          call_readonly: !!flow_call_readonly, native_opcode_pure: !!native_opcode_pure)
        if terminal
          next if routed_control
          unknown_terminal_seen ||= !normal_terminal && !abrupt_terminal
          next if abrupt_terminal
          if normal_terminal
            normal_return_pcs << ins['pc']
            returned_value = bounded_outcome_fact_join(returned_value,
              terminal_value || unknown('type', "IREP #{id} terminal path has no modeled return"), 'type',
              "IREP #{id}: NORMAL outcome value union exceeded the bound")
            returned_world = bounded_outcome_fact_join(returned_world, terminal_world, 'dispatch_world',
              "IREP #{id}: NORMAL outcome world union exceeded the bound")
            returned_heap = bounded_outcome_heap_join(returned_heap, heap_out,
              "IREP #{id}: NORMAL outcome heap union exceeded the bound")
          else
            merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'reason' => (terminal_value.is_a?(Hash) ? 'terminal value fact is unresolved' : terminal_value) || 'unclassified terminal path',
              'value' => (terminal_value if terminal_value.is_a?(Hash)), 'world' => terminal_world, 'heap' => heap_copy(heap_out)}, irep_id: id)
          end
          next
        end
        edges = forced_edges || @cfg_adapter.send(:successors, record, pc_index)
        if edges.empty?
          reason = "IREP #{id} pc #{ins['pc']}: reachable path has no modeled normal exit"
          @query_fallback ||= reason
          merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'reason' => reason,
            'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}, irep_id: id)
          next
        end
        edges.each do |destination|
          edge_regs = branch_edge_regs(record, pc_index, destination, regs, edges)
          next unless edge_regs
          edge_flow = query_flow_branch_edge(flow_out, record, pc_index, destination, regs, edges)
          if enqueue_query_state(states, worklist, destination, edge_regs, world_out, heap_out, pending,
              flow_state: edge_flow, loop_join: loop_join_edges.include?([pc_index, destination]))
            updates += 1
            if updates > max_updates
              reason = "IREP #{id}: CFG worklist update budget exceeded"
              @query_fallback ||= reason
              merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'reason' => reason,
                'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}, irep_id: id)
              worklist.clear
              break
            end
          end
        end
      end
      unless returned_value
        unless raise_outcomes.any?
          reason = "IREP #{id}: CFG fixed point has no reachable normal return"
          @query_fallback ||= reason
          merge_query_outcome!(unknown_outcomes, {'family' => 'UNKNOWN', 'reason' => reason,
            'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}, irep_id: id)
        end
      end
      returned_world ||= unknown('dispatch_world', "IREP #{id}: no normal exit was proven") if returned_value
      returned_heap ||= heap_unknown("IREP #{id}: no normal heap exit was proven") if returned_value
      returned_value = forget_hash_shapes(returned_value) if returned_value && !chain.empty?
      active_mapping = chain.last && chain.last['target']
      if returned_value && active_mapping.is_a?(String) && @dispatch_methods[active_mapping] == id
        selector = active_mapping.split('#', 2).last
        if RubyConversionReturnContract::CONTRACTS.key?(selector)
          return_pcs = normal_return_pcs.uniq
          ledger_pc = return_pcs.one? ? return_pcs.first : nil
          returned_value = apply_conversion_return_contract(selector, returned_value, nil, id, ledger_pc,
            active_dispatch_mapping: active_mapping, callee_return_pcs: return_pcs)
        end
      end
      rebase_status_zero_normal_projections!(unknown_outcomes, returned_value,
        normal_return_reached: normal_exit_reached, unknown_terminal_seen: unknown_terminal_seen,
        normal_path_only: normal_path_only)
      normal_outcome = returned_value && {'family' => 'NORMAL', 'value' => returned_value,
        'world' => returned_world, 'heap' => returned_heap}
      outcomes = [normal_outcome, *raise_outcomes, *unknown_outcomes].compact
      @active.delete(context_key)
      normal_value = returned_value
      normal_world = returned_world
      normal_heap = returned_heap
      unless normal_outcome
        returned_value ||= unknown('type', "IREP #{id}: no NORMAL outcome was proven")
        returned_world ||= unknown('dispatch_world', "IREP #{id}: no NORMAL world was proven")
        returned_heap ||= heap_unknown("IREP #{id}: no NORMAL heap was proven")
      end
      closed_body = closed_simple_saved_body?(record) && closed_plain_method_context?(record, chain, block_context, loose_block) &&
        normal_exit_reached && !unknown_terminal_seen && !normal_path_only && !has_catch_handlers
      normal_summary = closed_body ? closed_normal_summary(normal_value, normal_world, normal_heap,
        record['instructions'].last['op'] == 'RETSELF' ? 'saved IREP ENTER(0); RETSELF' : 'saved IREP ENTER(0); ordinary method RETURN_BLK consumed as current-frame return') : nil
      @contexts[context_key] = {'value' => returned_value, 'world' => returned_world, 'heap' => returned_heap,
        'normal_path_only' => normal_path_only, 'normal_path_value' => normal_value,
        'normal_path_world' => normal_world, 'normal_path_heap' => normal_heap,
        'normal_return_reached' => normal_exit_reached, 'unknown_terminal_seen' => unknown_terminal_seen,
        'closed_normal' => !!normal_summary, 'normal_summary' => normal_summary, 'outcomes' => outcomes}
    ensure
      @active.delete(context_key) if context_key
    end

    def call_selector(record, ins)
      op = ins['op']; args = ins.fetch('args', [])
      return 'call' if op == 'BLKCALL' && args.length == 2 && args[0].is_a?(Integer) && args[0] >= 0 &&
        args[1].is_a?(Integer) && args[1].between?(0, 255)
      return record.fetch('symbols', [])[args[1]] if %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(op)
      nil
    end

    # Preserve both concrete candidates and unknown causes while using the
    # exact AnalysisFact/ReceiverFacts join implementation.
    def query_to_analysis_fact(fact)
      return AnalysisFact.known(Array(fact['values'])) if Array(fact['unknowns']).empty?
      # Query facts own their atomic provenance. Feeding a joined string of all
      # causes into AnalysisFact and then importing that aggregate back on the
      # next CFG join makes cause strings recursively grow with every loop.
      AnalysisFact.unknown('query-fact-has-unknown')
    end

    def analysis_to_query_fact(fact, causes = [])
      if fact.pending?
        reason = 'AnalysisFact join retained an unresolved pending state'
        @query_fallback ||= reason
        return unknown('type', reason)
      end
      causes = causes.uniq
      if fact.unknown? && causes.empty?
        causes = [{'kind' => 'type', 'reason' => 'query join retained an unknown value'}]
      end
      return {'values' => [], 'unknowns' => causes} if fact.unknown?
      {'values' => fact.values.uniq, 'unknowns' => causes}
    end

    def join_query_fact(left, right)
      return right unless left
      af = @cfg_adapter.send(:join_regs, {0 => query_to_analysis_fact(left)}, {0 => query_to_analysis_fact(right)}).fetch(0)
      causes = Array(left['unknowns']) + Array(right['unknowns'])
      joined = analysis_to_query_fact(af, causes)
      if joined['values'].length > MAX_OUTCOME_VALUES
        reason = "query fact exceeded the #{MAX_OUTCOME_VALUES}-value widening bound"
        @query_fallback ||= reason
        @unknowns << {'kind' => 'type', 'reason' => reason, 'at' => 'fact join'}
        return unknown('type', reason)
      end
      if joined['unknowns'].length > 16
        reason = 'query fact exceeded the 16-cause widening bound'
        @query_fallback ||= reason
        @unknowns << {'kind' => 'type', 'reason' => reason, 'at' => 'fact join'}
        return {'values' => joined['values'], 'unknowns' => [{'kind' => 'type', 'reason' => reason}]}
      end
      joined
    end

    def query_join(left, right)
      return right unless left
      join_query_fact(left, right)
    end

    def record_unknown_control_outcome(record, ins, world, heap)
      pc = ins['pc']
      targets = Array(record['catch_handlers']).select do |handler|
        pc >= handler.fetch('begin') && pc < handler.fetch('end')
      end.map { |handler| handler.fetch('target') }.uniq
      return if targets.empty?
      reason = "IREP #{record['id']} pc #{pc}: call may leave an unknown control outcome for handlers #{targets.join(',')}"
      event = AbstractOutcome.new(kind: 'UNKNOWN_CONTROL', target: {'handlers' => targets, 'status' => 'unknown'},
        context: [record['id'], pc], value_types: unknown('type', reason),
        state: {'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)},
        effects: unknown('dispatch_world', reason))
      family = @query_outcome_algebra.singleton(event)
      key = event.key
      @control_outcomes[key] = if @control_outcomes.key?(key)
        @query_outcome_algebra.join(@query_outcome_algebra.singleton(@control_outcomes.fetch(key)), family).first
      else
        event
      end
      @query_fallback ||= reason
    end

    def record_local_unknown_outcome(outcomes, record, ins, regs, world, heap, reason,
      value: nil, states:, worklist:, pending: {})
      @query_fallback ||= reason
      unknown_world = unknown('dispatch_world', reason)
      unknown_heap = heap_unknown(reason)
      merge_query_outcome!(outcomes, {'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
        'value' => value || unknown('type', reason), 'world' => unknown_world, 'heap' => unknown_heap}, irep_id: record['id'])
      enqueue_query_exception_routes(record, ins['pc'], regs, unknown_world, unknown_heap, states, worklist, pending)
    end

    # A context exports at most one RAISE and one UNKNOWN alternative. RAISE
    # values are unioned so RESCUE can still discriminate known exception
    # classes; unresolved alternatives widen to one explicit unknown state.
    def merge_query_outcome!(outcomes, candidate, irep_id:)
      family = candidate['family']
      existing = outcomes.find { |outcome| outcome['family'] == family }
      unless existing
        outcomes << candidate
        return
      end
      reason = "IREP #{irep_id}: #{family} outcome alternatives were widened"
      if family == 'UNKNOWN'
        existing_may_normal = existing['may_normal'] == true
        candidate_may_normal = candidate['may_normal'] == true
        existing_projection = status_zero_normal_projection?(existing)
        candidate_projection = status_zero_normal_projection?(candidate)
        existing['may_normal'] = existing_may_normal || candidate_may_normal
        %w[may_nonlocal_return unknown_control may_raise].each do |flag|
          existing[flag] = true if existing[flag] == true || candidate[flag] == true
        end
        existing['reason'] ||= candidate['reason'] || reason
        if existing['may_normal'] &&
            (!existing_may_normal || existing_projection) && (!candidate_may_normal || candidate_projection)
          projections = []
          projections << existing['normal_value_projection'] if existing_may_normal
          projections << candidate['normal_value_projection'] if candidate_may_normal
          projected = projections.reduce { |left, right| bounded_outcome_fact_join(left, right, 'type', reason) }
          if query_fact_known?(projected)
            existing['normal_value_projection'] = projected
            existing['normal_projection_contract'] = NORMAL_PROJECTION_OUTCOME_CONTRACT
          else
            existing.delete('normal_value_projection')
            existing.delete('normal_projection_contract')
          end
        else
          existing.delete('normal_value_projection')
          existing.delete('normal_projection_contract')
        end
        existing['value'] = unknown('type', reason)
        existing['world'] = unknown('dispatch_world', reason)
        existing['heap'] = heap_unknown(reason)
        @query_fallback ||= reason
        return
      end
      unless family == 'RAISE'
        @query_fallback ||= "IREP #{irep_id}: unsupported context outcome family #{family.inspect}"
        outcomes << candidate
        return
      end
      existing['value'] = bounded_outcome_fact_join(existing['value'], candidate['value'], 'type', reason)
      existing['world'] = bounded_outcome_fact_join(existing['world'], candidate['world'], 'dispatch_world', reason)
      existing['heap'] = bounded_outcome_heap_join(existing['heap'], candidate['heap'], reason)
      if existing['status'] != candidate['status']
        existing['value'] = unknown('type', "IREP #{irep_id}: merged RAISE statuses differ")
        @query_fallback ||= "IREP #{irep_id}: merged RAISE statuses differ"
      end
    end

    # A projection constrains only a status-zero normal return. It must never
    # replace the UNKNOWN outcome's arbitrary payload or control target.
    def status_zero_normal_projection?(outcome)
      outcome.is_a?(Hash) && outcome['family'] == 'UNKNOWN' && outcome['may_normal'] == true &&
        outcome['normal_projection_contract'] == NORMAL_PROJECTION_OUTCOME_CONTRACT &&
        query_fact_known?(outcome['normal_value_projection'])
    end

    # A trusted callee projection describes that callee's status-zero value.
    # Once it becomes an UNKNOWN outcome of this saved wrapper, export only
    # this wrapper's own proven final NORMAL return type/value. Local branch
    # partitions name callee registers and must not cross the method boundary.
    def rebase_status_zero_normal_projections!(outcomes, normal_value, normal_return_reached:,
      unknown_terminal_seen:, normal_path_only:)
      proven = normal_return_reached && !unknown_terminal_seen && !normal_path_only &&
        query_fact_known?(normal_value)
      Array(outcomes).each do |outcome|
        next unless status_zero_normal_projection?(outcome)
        unless proven
          outcome.delete('normal_value_projection')
          outcome.delete('normal_projection_contract')
          next
        end
        projection = normal_value.dup
        projection.delete('predicate_partition')
        projection.delete('rescue_partition')
        outcome['normal_value_projection'] = projection
        outcome['normal_projection_contract'] = NORMAL_PROJECTION_OUTCOME_CONTRACT
      end
      outcomes
    rescue StandardError
      Array(outcomes).each do |outcome|
        outcome.delete('normal_value_projection')
        outcome.delete('normal_projection_contract')
      end
      outcomes
    end

    def query_fact_known?(fact)
      fact.is_a?(Hash) && fact['values'].is_a?(Array) && !fact['values'].empty? &&
        fact['unknowns'].is_a?(Array) && fact['unknowns'].empty?
    end

    def bounded_outcome_fact_join(left, right, kind, reason)
      joined = if left && right
        query_join(left, right)
      else
        left || right || unknown(kind, reason)
      end
      if joined['values'].length > MAX_OUTCOME_VALUES
        @query_fallback ||= reason
        @unknowns << {'kind' => kind, 'reason' => reason, 'at' => 'outcome widening'}
        return unknown(kind, reason)
      end
      if joined['unknowns'].length > 16
        joined = {'values' => joined['values'], 'unknowns' => [{'kind' => kind, 'reason' => reason}]}
        @query_fallback ||= reason
      end
      joined
    end

    def bounded_outcome_heap_join(left, right, reason)
      return heap_copy(right) unless left
      return heap_copy(left) unless right
      joined = if left && right
        heap_join(left, right)
      else
        heap_copy(left || right)
      end
      row_count = %w[fields hashes arrays fresh_nil_ivars codec_trees].sum { |key| joined.fetch(key, {}).length }
      if joined['unknown'] || row_count > MAX_OUTCOME_HEAP_ROWS
        if row_count > MAX_OUTCOME_HEAP_ROWS
          @query_fallback ||= reason
          @unknowns << {'kind' => 'heap', 'reason' => reason, 'at' => 'outcome widening'}
        end
        return heap_unknown(reason)
      end
      joined
    end

    def record_site(site)
      key = [site['call_context_id'], site['pc']]
      existing = @site_index[key]
      unless existing
        @site_index[key] = site
        @sites << site
        @site_outcome_closed[key] = site.dig('outcome_summary', 'closed') == true
        return
      end
      # Call sites are inserted once before transfer so failures are visible;
      # the same mutable record is submitted again after its outcome is known.
      # Treat that as finalization, not as a second (open) predecessor visit.
      if existing.equal?(site)
        @site_outcome_closed[key] = site.dig('outcome_summary', 'closed') == true
        return
      end
      prior_closed = @site_outcome_closed[key] == true
      current_closed = site.dig('outcome_summary', 'closed') == true
      same_summary = prior_closed && current_closed && existing['outcome_summary'] == site['outcome_summary']
      unless same_summary
        existing.delete('outcome_summary')
        @site_outcome_closed[key] = false
        existing['outcome_summary_status'] = 'open-or-conflicting-revisit'
      end
      existing['receiver_values'] = (existing['receiver_values'] + site['receiver_values']).uniq
      existing['receiver_unknowns'] = (existing['receiver_unknowns'] + site['receiver_unknowns']).uniq
      existing['candidate_target_mappings'] = (existing['candidate_target_mappings'] + site['candidate_target_mappings']).uniq.sort
      existing['dispatch_unknowns'] = (existing['dispatch_unknowns'] + site['dispatch_unknowns']).uniq
      %w[world_in world_out world_effect].each do |field|
        existing[field] = query_join(existing[field], site[field]) if site[field]
      end
      existing['receiver_fact_digest'] = Digest::SHA256.hexdigest(
        [existing['receiver_values'], existing['receiver_unknowns']].to_json)[0, 16]
      existing['world_fact_digest'] = Digest::SHA256.hexdigest(existing['world_in'].to_json)[0, 16] if existing['world_in']
    end

    def query_handler_identity(irep_id, handler)
      [irep_id, *%w[type begin end target].map { |field| handler.fetch(field) }]
    end

    # Catch selection follows mruby's next-PC, reverse-row table scan. The
    # exception router owns malformed-table detection so callers cannot
    # mistake unresolved routing for a proven handler absence.
    def select_query_handler(record, pc, status, target: nil)
      family = {1 => 'RAISE', 5 => 'JUMP_TO', 6 => 'METHOD_RETURN'}[status]
      return nil unless family
      if status == 5 && !target.is_a?(Integer)
        reason = "IREP #{record['id']} pc #{pc}: JMPUW destination is unresolved"
        @query_fallback ||= reason
        @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{record['id']} pc #{pc}"}
        return {'target' => nil, 'type' => 1, 'routing_unknown' => true}
      end
      route = @exception_routes.routes(record: record, pc: pc, family: family, target: target).first
      return nil unless route
      if %w[rescue ensure].include?(route['action']) && route['certainty'] == 'proven'
        return route['handler']
      end
      if route['certainty'] != 'proven' || route['action'] == 'unresolved'
        reason = "IREP #{record['id']} pc #{pc}: catch handler routing is unresolved (#{route['reason']})"
        @query_fallback ||= reason
        @unknowns << {'kind' => 'dispatch_world', 'reason' => reason, 'at' => "IREP #{record['id']} pc #{pc}"}
        # Callers see an invalid target and preserve an UNKNOWN terminal path.
        return {'target' => nil, 'type' => 1, 'routing_unknown' => true}
      end
      nil
    end

    def pending_query_key(pending)
      slots = query_pending_slots(pending)
      return nil if slots.empty?
      slots.sort_by { |slot, _event| slot.to_s }.map do |slot, event|
        [slot, event['status'], event['target'], event['handler'], event['slot']]
      end
    end

    def query_pending_slots(pending)
      return {} unless pending.is_a?(Hash)
      return {pending['slot'].is_a?(Integer) && pending['slot'] >= 0 ? pending['slot'] : '_unknown' => pending} if pending.key?('status')
      pending.select { |_slot, event| event.is_a?(Hash) && event.key?('status') }
    end

    def pending_with_event(pending, event)
      slots = query_pending_slots(pending).dup
      slot = event['slot']
      slots[slot.is_a?(Integer) && slot >= 0 ? slot : '_unknown'] = event
      slots
    end

    def pending_without_slot(pending, slot)
      slots = query_pending_slots(pending).dup
      slots.delete(slot)
      slots
    end

    def join_query_pending(left, right)
      left_slots = query_pending_slots(left)
      right_slots = query_pending_slots(right)
      left_slots.to_h do |slot, event|
        other = right_slots[slot]
        joined = if other
          event.merge('value' => query_join(event['value'], other['value']))
        else
          event.merge('value' => unknown('type', 'pending slot is absent on a control-flow predecessor'))
        end
        [slot, joined]
      end.merge(right_slots.reject { |slot, _event| left_slots.key?(slot) }.to_h do |slot, event|
        [slot, event.merge('value' => unknown('type', 'pending slot is absent on a control-flow predecessor'))]
      end)
    end

    def definitely_non_nil?(fact)
      Array(fact['unknowns']).empty? && !Array(fact['values']).empty? &&
        Array(fact['values']).all? { |value| value['class'] != 'NilClass' }
    end

    def query_exception_fact?(fact)
      return false unless fact.is_a?(Hash) && fact['unknowns'] == [] &&
        fact['values'].is_a?(Array) && !fact['values'].empty?
      fact['values'].all? do |value|
        next false unless value.is_a?(Hash) && value['kind'] == 'exception' &&
          value['class'].is_a?(String) && value['class_upper_bound'] != true && !value['singleton_class']

        next false unless query_exact_exception_ancestry?(value['class'])

        if value.key?('object_id')
          object_id = value['object_id']
          next false unless object_id.is_a?(Integer) && object_id.positive? &&
            !@duplicate_object_ids.include?(object_id)
          object = @objects[object_id]
          next false unless object && object['kind'] == 'Exception' && object['class'] == value['class'] &&
            !object['singleton_class']
        end

        true
      end
    end

    def query_exact_exception_ancestry?(class_name)
      ancestry = @raise_helper.send(:class_ancestors, class_name, [])
      ancestry.is_a?(Array) && ancestry.include?('Exception') && ancestry.all? do |name|
        row = @classes[name]
        id = row.is_a?(Hash) ? row['id'] : nil
        id.is_a?(Integer) && id.positive? && id <= 0xffff_ffff &&
          @classes.count { |_candidate, candidate_row| candidate_row.is_a?(Hash) && candidate_row['id'] == id } == 1
      end && @raise_helper.rescue_class_match(exception_class: class_name, rescue_class: 'Exception') == true
    end

    # Model OP_RESCUE only for an exact physical ClassRef/Module operand and
    # exact receiver dispatch classes. Runtime vm_obj_is_kind_of walks the
    # saved prepend/include/super chain without invoking Ruby callbacks.
    # Missing ancestry or singleton dispatch stays unresolved.
    def query_rescue_match(exception_fact, rescue_class_fact)
      unless rescue_class_fact.is_a?(Hash) && rescue_class_fact['unknowns'] == [] &&
          rescue_class_fact['values'].is_a?(Array) && rescue_class_fact['values'].one?
        return [nil, 'RESCUE operand may not be one exact ClassRef/Module', true]
      end
      rescue_class = rescue_class_fact['values'].first
      unless rescue_class.is_a?(Hash) && rescue_class['kind'] == 'class' &&
          rescue_class['class'].is_a?(String) && rescue_class['object_id'].is_a?(Integer)
        return [nil, 'RESCUE operand is not a proven physical ClassRef/Module', true]
      end
      return [nil, 'RESCUE ClassRef identity is duplicated in the saved heap', true] if @duplicate_object_ids.include?(rescue_class['object_id'])
      rescue_object = @objects[rescue_class['object_id']]
      unless rescue_object && rescue_object['kind'] == 'ClassRef' && rescue_object['name'] == rescue_class['class'] &&
          @classes.key?(rescue_class['class'])
        return [nil, 'RESCUE ClassRef identity metadata is unresolved', true]
      end
      unless exception_fact.is_a?(Hash) && exception_fact['unknowns'] == [] &&
          exception_fact['values'].is_a?(Array) && !exception_fact['values'].empty?
        return [nil, 'RESCUE exception fact is open', false]
      end

      matches = []
      exception_fact['values'].each do |value|
        unless value.is_a?(Hash) && value['class'].is_a?(String) && value['class_upper_bound'] != true
          return [nil, 'RESCUE exception dispatch class is unresolved', false]
        end
        dispatch_class = value['class']
        object_id = value['object_id']
        if object_id.is_a?(Integer)
          return [nil, 'RESCUE exception identity is duplicated in the saved heap', false] if @duplicate_object_ids.include?(object_id)
          object = @objects[object_id]
          return [nil, 'RESCUE exception identity metadata is unresolved', false] unless object
          return [nil, 'RESCUE exception singleton dispatch class is unresolved', false] if object['singleton_class']
          if value['kind'] == 'class'
            return [nil, 'RESCUE ClassRef identity conflicts with the saved heap', false] unless object['kind'] == 'ClassRef' && object['name'] == value['class']
            dispatch_class = @classes.dig(value['class'], 'module') ? 'Module' : 'Class'
          elsif value['kind'] == 'exception'
            return [nil, 'RESCUE exception identity conflicts with the saved heap', false] unless object['kind'] == 'Exception' && object['class'] == value['class']
          elsif object['class'] && object['class'] != value['class']
            return [nil, 'RESCUE instance class conflicts with the saved heap', false]
          end
        elsif value.key?('object_id')
          return [nil, 'RESCUE exception identity has malformed object id', false]
        end
        match = @raise_helper.rescue_dispatch_match(exception_dispatch_class: dispatch_class,
          rescue_class: rescue_class['class'])
        matches << [value, match]
      end
      return [nil, 'RESCUE class ancestry is unresolved', false] if matches.any? { |_value, match| match.nil? }
      predicates = matches.map(&:last).uniq
      result = predicates.length == 1 ? predicates.first : :mixed
      matched_values = matches.select(&:last).map(&:first)
      unmatched_values = matches.reject(&:last).map(&:first)
      [result, nil, false, matched_values, unmatched_values]
    end

    def definitely_nil?(fact)
      Array(fact['unknowns']).empty? && !Array(fact['values']).empty? &&
        Array(fact['values']).all? { |value| value['class'] == 'NilClass' }
    end

    def query_pending_slot(record, pc, register: nil, op:)
      instructions = record.fetch('instructions', [])
      target_pc = if op == 'EXCEPT'
        direct = Array(record['catch_handlers']).find { |handler| handler['target'] == pc }
        unless direct
          rescue_targets = Array(record['catch_handlers']).filter_map do |handler|
            target = instructions.index { |instruction| instruction['pc'] == handler['target'] }
            [handler['target'], handler] if handler['target'].is_a?(Integer) && handler['target'] <= pc && target && instructions[target]['op'] == 'RESCUE'
          end
          direct = rescue_targets.max_by(&:first)&.last
        end
        direct && direct['target']
      else
        at = instructions.index { |instruction| instruction['pc'] == pc }
        previous = at && instructions[0...at].reverse.find do |instruction|
          instruction['op'] == 'EXCEPT' && instruction.fetch('args', [])[0] == register
        end
        previous && previous['pc']
      end
      return 0 unless target_pc
      index = Array(record['catch_handlers']).index { |handler| handler['target'] == target_pc }
      index ? index + 1 : 0
    end

    def record_query_pending_outcome(irep_id, pc, pending, world, heap)
      event_kind = case pending['status']
      when 1 then 'RAISE'
      when 5 then 'JUMP_TO'
      else 'METHOD_RETURN'
      end
      event = AbstractOutcome.new(kind: event_kind,
        target: {'status' => pending['status'], 'handler' => pending['handler'], 'target' => pending['target']},
        context: [irep_id, pc], value_types: pending['value'],
        state: {'world' => world, 'heap' => heap_copy(heap)}, effects: known([{'effect' => 'preserved-before-ensure'}]))
      key = event.key
      @control_outcomes[key] = if @control_outcomes.key?(key)
        @query_outcome_algebra.join(@query_outcome_algebra.singleton(@control_outcomes.fetch(key)),
          @query_outcome_algebra.singleton(event)).first
      else
        event
      end
    end

    # Calls may unwind independently of their normal result. If the callee's
    # exception contract is open, fork each protected rescue/ensure candidate
    # with unknown registers, world, and heap. These states are diagnostic only.
    def enqueue_query_exception_routes(record, pc, regs, _world, _heap, states, worklist, pending_base = {})
      routes = @exception_routes.routes(record: record, pc: pc, family: 'UNKNOWN')
      routes.each do |route|
        next unless %w[rescue ensure].include?(route['action'])
        handler = route['handler']
        index = route['handler_index']
        destination = record.fetch('instructions', []).index { |instruction| instruction['pc'] == handler['target'] }
        unless destination
          @query_fallback ||= "IREP #{record['id']} pc #{pc}: exception handler target #{handler['target'].inspect} is invalid"
          next
        end
        reason = "IREP #{record['id']} pc #{pc}: callee exception status/payload is unknown"
        unknown_regs = regs.to_h do |slot, fact|
          [slot, slot == 0 ? forget_hash_shapes(fact) : unknown('type', reason)]
        end
        unknown_world = unknown('dispatch_world', reason)
        unknown_heap = heap_unknown(reason)
        event = {'status' => 1, 'value' => unknown('type', reason), 'target' => nil,
          'handler' => query_handler_identity(record['id'], handler), 'slot' => index + 1, 'origin_pc' => pc}
        routed_pending = pending_with_event(pending_base, event)
        enqueue_query_state(states, worklist, destination, unknown_regs, unknown_world, unknown_heap, routed_pending)
        unknown_event = AbstractOutcome.new(kind: 'UNKNOWN_CONTROL', target: {'status' => 'unknown', 'handler' => event['handler']},
          context: [record['id'], pc], value_types: event['value'],
          state: {'world' => unknown_world, 'heap' => unknown_heap}, effects: unknown_world)
        key = unknown_event.key
        @control_outcomes[key] = if @control_outcomes.key?(key)
          @query_outcome_algebra.join(@query_outcome_algebra.singleton(@control_outcomes.fetch(key)),
            @query_outcome_algebra.singleton(unknown_event)).first
        else
          unknown_event
        end
      end
    end

    def query_fact_definitely_nonnegative_integer?(fact)
      return false unless fact.is_a?(Hash) && Array(fact['unknowns']).empty? && !Array(fact['values']).empty?
      fact['values'].all? do |value|
        value.is_a?(Hash) && value['class'] == 'Integer' && immediate_integer_fact?(value) &&
          query_integer_value_definitely_nonnegative?(value)
      end
    rescue StandardError
      false
    end

    def query_integer_value_definitely_nonnegative?(value)
      return false unless value.is_a?(Hash) && value['class'] == 'Integer'
      return value['integer_literal'] >= 0 if value['integer_literal'].is_a?(Integer)
      return false if value.key?('integer_literal')
      value['integer_nonnegative'] == true
    rescue StandardError
      false
    end

    def query_fact_definitely_immediate_integer?(fact)
      return false unless fact.is_a?(Hash) && Array(fact['unknowns']).empty? && !Array(fact['values']).empty?
      fact['values'].all? do |value|
        value.is_a?(Hash) && value['class'] == 'Integer' && immediate_integer_fact?(value)
      end
    rescue StandardError
      false
    end

    # Keep Array provenance across a deliberately small set of VM operations
    # whose local semantics cannot invoke Ruby code or mutate an Array. Any
    # unclassified opcode loses the cached length and guard relation.
    def query_flow_memory_preserving_instruction?(op, args, regs_before, call_readonly: false,
      native_opcode_pure: false)
      return true if call_readonly
      case op
      when 'NOP', 'MOVE', 'LOADL', 'LOADSYM', 'LOADNIL', 'LOADSELF', 'LOADTRUE', 'LOADFALSE',
          'JMP', 'JMPUW', 'JMPIF', 'JMPNOT', 'JMPNIL', 'ENTER', 'ARGARY', 'BLKPUSH',
          'GETIV', 'SETIV', 'GETUPVAR', 'SETUPVAR'
        true
      when /^LOADI/
        !immediate_integer(op, Array(args)).nil?
      when 'LT'
        slot = Array(args)[0]
        native_opcode_pure && slot.is_a?(Integer) && slot >= 0 &&
          query_fact_definitely_nonnegative_integer?(regs_before[slot]) &&
          query_fact_definitely_nonnegative_integer?(regs_before[slot + 1])
      when 'ADDI', 'ADDILV'
        values = Array(args)
        immediate = op == 'ADDI' ? values[1] : values[2]
        native_opcode_pure && values.length == (op == 'ADDI' ? 2 : 3) && immediate.is_a?(Integer) &&
          immediate.between?(0, 255) && values[0].is_a?(Integer) && values[0] >= 0 &&
          query_fact_definitely_immediate_integer?(regs_before[values[0]])
      else
        false
      end
    rescue StandardError
      false
    end

    def initial_query_flow_state(regs)
      {'equal_pairs' => [], 'array_lengths' => {}, 'range_relations' => {}, 'range_proofs' => [],
        'nonnegative' => regs.keys.grep(Integer).select do |slot|
          slot >= 0 && query_fact_definitely_nonnegative_integer?(regs[slot])
        end, 'safe_increment' => []}
    end

    def query_flow_reset(regs, marker: 'resume')
      initial_query_flow_state(regs)
    end

    def query_flow_copy(flow)
      Marshal.load(Marshal.dump(flow || {}))
    end

    def query_flow_pair(left, right)
      return nil unless left.is_a?(Integer) && right.is_a?(Integer) && left >= 0 && right >= 0 && left != right
      [left, right].minmax
    end

    def query_flow_alias_group(flow, slot)
      return [] unless slot.is_a?(Integer) && slot >= 0
      pairs = Array(flow && flow['equal_pairs'])
      group = [slot]
      loop do
        expanded = group | pairs.flat_map do |left, right|
          group.include?(left) ? [right] : (group.include?(right) ? [left] : [])
        end
        break if expanded.length == group.length
        group = expanded
      end
      group.sort
    end

    def query_flow_same_value?(flow, left, right)
      return true if left.is_a?(Integer) && left == right
      pair = query_flow_pair(left, right)
      pair && Array(flow && flow['equal_pairs']).include?(pair)
    end

    def query_flow_drop_aliases(flow, slot)
      flow['equal_pairs'] = Array(flow['equal_pairs']).reject { |pair| pair.include?(slot) }
    end

    def query_flow_copy_aliases(flow, destination, source)
      query_flow_drop_aliases(flow, destination)
      group = query_flow_alias_group(flow, source)
      group.each do |other|
        pair = query_flow_pair(destination, other)
        flow['equal_pairs'] << pair if pair
      end
      flow['equal_pairs'].uniq!.nil? ? flow['equal_pairs'].sort! : flow['equal_pairs']
    end

    def query_flow_retarget_alias_sets!(flow, destination, source)
      retarget = lambda do |descriptor, key|
        aliases = Array(descriptor[key]).reject { |slot| slot == destination }
        aliases << destination if aliases.any? { |slot| query_flow_same_value?(flow, source, slot) }
        descriptor[key] = aliases.uniq.sort
      end
      flow.fetch('array_lengths', {}).each_value { |descriptor| retarget.call(descriptor, 'array_aliases') }
      flow.fetch('range_relations', {}).each_value do |descriptor|
        retarget.call(descriptor, 'array_aliases')
        retarget.call(descriptor, 'index_aliases')
      end
      flow.fetch('range_proofs', []).each do |descriptor|
        retarget.call(descriptor, 'array_aliases')
        retarget.call(descriptor, 'index_aliases')
      end
      flow['array_lengths'].delete_if { |_slot, descriptor| descriptor['array_aliases'].empty? }
      flow['range_relations'].delete_if do |_slot, descriptor|
        descriptor['array_aliases'].empty? || descriptor['index_aliases'].empty?
      end
      flow['range_proofs'].delete_if do |descriptor|
        descriptor['array_aliases'].empty? || descriptor['index_aliases'].empty?
      end
      flow
    end

    def query_flow_merge_descriptors(left, right, identity_keys)
      return nil unless left.is_a?(Hash) && right.is_a?(Hash) &&
        identity_keys.all? { |key| left[key] == right[key] }
      merged = left.merge(right)
      %w[array_aliases index_aliases].each do |key|
        next unless left[key].is_a?(Array) && right[key].is_a?(Array)
        merged[key] = (left[key] & right[key]).sort
      end
      %w[index_nonnegative length_nonnegative].each do |key|
        merged[key] = left[key] == true && right[key] == true if left.key?(key) || right.key?(key)
      end
      merged
    end

    def query_flow_join(left, right, left_regs, right_regs)
      left ||= query_flow_reset(left_regs)
      right ||= query_flow_reset(right_regs)
      equal_pairs = (Array(left['equal_pairs']) & Array(right['equal_pairs'])).uniq.sort
      array_lengths = {}
      (left.fetch('array_lengths', {}).keys & right.fetch('array_lengths', {}).keys).each do |slot|
        value = query_flow_merge_descriptors(left['array_lengths'][slot], right['array_lengths'][slot],
          %w[source_irep source_pc array_register indexed_kind])
        array_lengths[slot] = value if value && !value['array_aliases'].empty?
      end
      range_relations = {}
      (left.fetch('range_relations', {}).keys & right.fetch('range_relations', {}).keys).each do |slot|
        value = query_flow_merge_descriptors(left['range_relations'][slot], right['range_relations'][slot],
          %w[comparison_pc index_register length_register array_register length_source_pc indexed_kind])
        range_relations[slot] = value if value && !value['index_aliases'].empty? && !value['array_aliases'].empty?
      end
      proof_keys = ->(proof) { %w[guard_pc comparison_pc index_register length_register array_register length_source_pc indexed_kind].map { |key| proof[key] } }
      left_proofs = left.fetch('range_proofs', []).to_h { |proof| [proof_keys.call(proof), proof] }
      right_proofs = right.fetch('range_proofs', []).to_h { |proof| [proof_keys.call(proof), proof] }
      range_proofs = (left_proofs.keys & right_proofs.keys).filter_map do |key|
        value = query_flow_merge_descriptors(left_proofs[key], right_proofs[key],
          %w[guard_pc comparison_pc index_register length_register array_register length_source_pc indexed_kind])
        value if value && !value['index_aliases'].empty? && !value['array_aliases'].empty?
      end
      {'equal_pairs' => equal_pairs, 'array_lengths' => array_lengths, 'range_relations' => range_relations,
        'range_proofs' => range_proofs,
        'nonnegative' => (left.fetch('nonnegative', []) & right.fetch('nonnegative', [])).sort,
        'safe_increment' => (left.fetch('safe_increment', []) & right.fetch('safe_increment', [])).sort}
    rescue StandardError
      query_flow_reset(left_regs, marker: 'flow-join-failed')
    end

    def query_flow_register_writes(ins)
      capture_instruction = ins.select { |key, _| %w[pc op args aot_jump_target].include?(key) }
      block_register_writes(capture_instruction)
    rescue StandardError
      nil
    end

    def query_flow_transfer(flow, record, ins, regs_before, regs_after, native_core_array: false,
      native_core_string_index: false, call_readonly: false, native_opcode_pure: false)
      result = query_flow_copy(flow)
      result['equal_pairs'] ||= []
      result['array_lengths'] ||= {}
      result['range_relations'] ||= {}
      result['range_proofs'] ||= []
      result['nonnegative'] ||= []
      result['safe_increment'] ||= []
      op = ins['op']; args = Array(ins['args']); destination = args[0]
      safe_increment_before = result['safe_increment'].include?(destination)
      indexed_length_kind = if native_core_array && ins['core_operation'] == '__core_array_length'
        'array'
      elsif native_core_string_index && ins['core_operation'] == '__core_string_bytesize'
        'string_bytes'
      end
      length_array_register_before = if indexed_length_kind && destination.is_a?(Integer) &&
          %w[SSEND SSEND0 SEND SEND0].include?(op)
        op.start_with?('SSEND') ? 0 : destination
      end
      length_array_aliases_before = length_array_register_before &&
        query_flow_alias_group(flow, length_array_register_before)
      if length_array_aliases_before && !op.start_with?('SSEND')
        length_array_aliases_before = length_array_aliases_before.reject { |slot| slot == destination }
      end
      call_op = %w[SSEND SSEND0 SSENDB SEND SEND0 SENDB BLKCALL CALL SUPER].include?(op)
      if call_op
        # Calls invalidate cached Array lengths and guard proofs unless the
        # exact operation is a selected read-only primitive. Abstract heap
        # equality is deliberately not treated as a mutation proof.
        preserve_memory = call_readonly
        unless preserve_memory
          result['array_lengths'].clear
          result['range_relations'].clear
          result['range_proofs'].clear
        end
        # Scalar non-negativity and a safe +1 step may cross a callback only
        # when the source/capture audit proves the callback writes no captured
        # locals. This is independent of Array effects, which always expire.
        block_fact = if op == 'BLKCALL'
          regs_before.fetch(destination) { nil }
        elsif %w[SENDB SSENDB].include?(op) && args.length >= 3 && args[2].is_a?(Integer)
          regs_before.fetch(destination + args[2] + 1) { nil }
        end
        invokes_block = %w[BLKCALL SENDB SSENDB].include?(op)
        if invokes_block && !query_flow_block_capture_writes_known?(block_fact, record: record)
          result['nonnegative'].clear
          result['safe_increment'].clear
        end
      elsif %w[ARYPUSH ARYCAT ASET SETIDX].include?(op)
        result['array_lengths'].clear
        result['range_relations'].clear
        result['range_proofs'].clear
        result['safe_increment'].clear
      end

      writes = query_flow_register_writes(ins)
      return query_flow_reset(regs_after, marker: 'unknown-write-layout') unless writes
      if op == 'MOVE' && args.length == 2 && args.all? { |slot| slot.is_a?(Integer) && slot >= 0 }
        source = args[1]
        source_length = result['array_lengths'][source]
        source_relation = result['range_relations'][source]
        source_nonnegative = result['nonnegative'].include?(source)
        source_safe_increment = result['safe_increment'].include?(source)
        unless destination == source
          query_flow_copy_aliases(result, destination, source)
          query_flow_retarget_alias_sets!(result, destination, source)
          result['array_lengths'].delete(destination)
          result['range_relations'].delete(destination)
        end
        result['array_lengths'][destination] = Marshal.load(Marshal.dump(source_length)) if source_length
        result['range_relations'][destination] = Marshal.load(Marshal.dump(source_relation)) if source_relation
        result['nonnegative'].delete(destination)
        result['safe_increment'].delete(destination)
        result['nonnegative'] << destination if source_nonnegative && query_fact_definitely_nonnegative_integer?(regs_after[destination])
        result['safe_increment'] << destination if source_safe_increment
      else
        writes.each do |slot|
          next unless slot.is_a?(Integer) && slot >= 0
          query_flow_drop_aliases(result, slot)
          result['array_lengths'].delete(slot)
          result['range_relations'].delete(slot)
          result['nonnegative'].delete(slot)
          result['safe_increment'].delete(slot)
          result['array_lengths'].each_value do |descriptor|
            descriptor['array_aliases'] = Array(descriptor['array_aliases']).reject { |alias_slot| alias_slot == slot }
          end
          result['array_lengths'].delete_if { |_length_slot, descriptor| descriptor['array_aliases'].empty? }
          result['range_relations'].each_value do |descriptor|
            descriptor['array_aliases'] = Array(descriptor['array_aliases']).reject { |alias_slot| alias_slot == slot }
            descriptor['index_aliases'] = Array(descriptor['index_aliases']).reject { |alias_slot| alias_slot == slot }
          end
          result['range_relations'].delete_if do |_condition_slot, descriptor|
            descriptor['array_aliases'].empty? || descriptor['index_aliases'].empty?
          end
          result['range_proofs'].each do |proof|
            proof['array_aliases'] = Array(proof['array_aliases']).reject { |alias_slot| alias_slot == slot }
            proof['index_aliases'] = Array(proof['index_aliases']).reject { |alias_slot| alias_slot == slot }
          end
          result['range_proofs'].delete_if do |proof|
            proof['array_aliases'].empty? || proof['index_aliases'].empty?
          end
        end
      end

      # Length provenance is introduced only by a selected compiler-owned
      # primitive read, after the destination has been invalidated above.
      if indexed_length_kind &&
          destination.is_a?(Integer) && destination >= 0 && %w[SSEND SSEND0 SEND SEND0].include?(op)
        aliases = Array(length_array_aliases_before)
        if !aliases.empty? && query_fact_definitely_nonnegative_integer?(regs_after[destination])
          array_register = aliases.first
          result['array_lengths'][destination] = {'source_irep' => record['id'], 'source_pc' => ins['pc'],
            'array_register' => array_register, 'array_aliases' => aliases.sort,
            'indexed_kind' => indexed_length_kind}
          result['nonnegative'] << destination
        end
      end

      # LT writes its boolean result over its left operand. Capture the stable
      # must-alias copies first; a later get must still use one of those values.
      if op == 'LT' && args.length == 1 && destination.is_a?(Integer) && destination >= 0 &&
          regs_after[destination].is_a?(Hash) && Array(regs_after[destination]['unknowns']).empty? &&
          Array(regs_after[destination]['values']).any? &&
          Array(regs_after[destination]['values']).all? { |value| %w[TrueClass FalseClass].include?(value['class']) }
        index_aliases = query_flow_alias_group(flow, destination) - [destination]
        length_slot = destination + 1
        length = flow && flow.fetch('array_lengths', {})[length_slot]
        length_aliases = length && query_flow_alias_group(flow, length['array_register']) & Array(length['array_aliases'])
        index_nonnegative = Array(flow && flow['nonnegative']).include?(destination) ||
          query_fact_definitely_nonnegative_integer?(regs_before[destination])
        length_nonnegative = query_fact_definitely_nonnegative_integer?(regs_before[length_slot])
        if length && !index_aliases.empty? && length_aliases && !length_aliases.empty? &&
            index_nonnegative && length_nonnegative
          result['range_relations'][destination] = {'comparison_pc' => ins['pc'],
            'index_register' => destination, 'length_register' => length_slot,
            'array_register' => length['array_register'], 'length_source_pc' => length['source_pc'],
            'index_aliases' => index_aliases.sort, 'array_aliases' => length_aliases.sort,
            'index_nonnegative' => true, 'length_nonnegative' => true,
            'indexed_kind' => length['indexed_kind'] || 'array'}
        end
      end

      if %w[ADDI ADDILV].include?(op) && destination.is_a?(Integer) && safe_increment_before
        immediate = op == 'ADDI' ? args[1] : args[2]
        if immediate == 1 &&
            regs_after[destination].is_a?(Hash) && Array(regs_after[destination]['unknowns']).empty? &&
            Array(regs_after[destination]['values']).all? { |value| value['class'] == 'Integer' && immediate_integer_fact?(value) }
          incremented_values = Array(regs_after[destination]['values']).map do |value|
            if value['integer_literal'].is_a?(Integer)
              value['integer_literal'] >= 0 ? value.merge('integer_nonnegative' => true) : value.reject { |key, _| key == 'integer_nonnegative' }
            else
              # A true i < Array#length edge bounds i+1 by an actual Array
              # length, whose immediate Integer representation cannot wrap.
              value.merge('integer_nonnegative' => true)
            end.merge('immediate_integer' => true)
          end
          regs_after[destination] = known(incremented_values)
          if query_fact_definitely_nonnegative_integer?(regs_after[destination])
            result['nonnegative'] << destination
          else
            result['nonnegative'].delete(destination)
          end
        end
        result['safe_increment'].delete(destination)
      end
      writes.each do |slot|
        next unless slot.is_a?(Integer) && slot >= 0 && regs_after[slot]
        result['nonnegative'] << slot if query_fact_definitely_nonnegative_integer?(regs_after[slot])
      end
      unless query_flow_memory_preserving_instruction?(op, args, regs_before, call_readonly: call_readonly,
          native_opcode_pure: native_opcode_pure)
        result['array_lengths'].clear
        result['range_relations'].clear
        result['range_proofs'].clear
      end
      result['nonnegative'].uniq!.nil? ? result['nonnegative'].sort! : result['nonnegative']
      result['safe_increment'].uniq!.nil? ? result['safe_increment'].sort! : result['safe_increment']
      result
    rescue StandardError
      query_flow_reset(regs_after, marker: 'flow-transfer-failed')
    end

    def query_flow_block_capture_writes_known?(fact, record: nil)
      # A caller with any child IREP can manufacture and expose a closure over
      # its current locals. Restrict this scalar-only preservation to frames
      # which cannot create such a closure at all, then require an exact audit
      # of the callback's own lexical capture tree.
      return false unless record.is_a?(Hash) && record['children'].is_a?(Array) && record['children'].empty?
      instructions = record['instructions']
      return false unless instructions.is_a?(Array) && instructions.all? do |instruction|
        next false unless instruction.is_a?(Hash)
        operation = instruction['core_operation']
        allowed_core_operations = CORE_INTRINSICS + %w[__core_array_length __core_array_get]
        next false if instruction.key?('core_operation') && !allowed_core_operations.include?(operation)
        base = instruction.reject { |key, _value| key == 'core_operation' }
        (instruction.keys - %w[pc op args aot_jump_target core_operation]).empty? &&
          valid_capture_instruction_metadata?(base) &&
          !%w[BLOCK LAMBDA METHOD DEF TDEF SDEF CLASS MODULE EXEC].include?(instruction['op'])
      end
      frame_escape_selectors = %w[binding eval local_variable_set instance_eval instance_exec class_eval module_eval]
      return false if instructions.any? do |instruction|
        %w[SSEND SSEND0 SSENDB SEND SEND0 SENDB].include?(instruction['op']) &&
          frame_escape_selectors.include?(call_selector(record, instruction))
      end
      return true if fact.is_a?(Hash) && definitely_nil?(fact)
      return false unless fact.is_a?(Hash) && Array(fact['unknowns']).empty? && !Array(fact['values']).empty?
      fact['values'].all? do |closure|
        next false unless closure['class'] == 'Proc' && closure['capture_unknown'] != true
        audit = closure['capture_audit']
        audit.is_a?(Hash) && audit['status'] == 'exact' && Array(audit['writes']).empty?
      end
    rescue StandardError
      false
    end

    def query_flow_branch_edge(flow, record, index, destination, regs, edges)
      result = query_flow_copy(flow)
      ins = record.fetch('instructions')[index]
      return result unless %w[JMPIF JMPNOT].include?(ins['op']) && [1, 2].include?(edges.length)
      condition_slot = ins.fetch('args')[0]
      relation = result.fetch('range_relations', {})[condition_slot]
      return result unless relation && relation['index_nonnegative'] == true && relation['length_nonnegative'] == true
      take_jump = destination == conditional_jump_index(record, index)
      comparison_true = ins['op'] == 'JMPIF' ? take_jump : !take_jump
      if edges.length == 1
        condition = regs[condition_slot]
        truths = Array(condition && condition['values']).map do |value|
          case value && value['class']
          when 'TrueClass' then true
          when 'FalseClass' then false
          else nil
          end
        end
        # The CFG may prune one side when the comparison is already constant.
        # Accept that edge only when the post-comparison register proves the
        # selected branch; an absent/ambiguous edge gets no range authority.
        return result if Array(condition && condition['unknowns']).any? || truths.empty? ||
          truths.any?(&:nil?) || truths.uniq.length != 1 || truths.first != comparison_true
      end
      if comparison_true
        proof = relation.merge('guard_pc' => ins['pc'])
        result['range_proofs'] << proof unless result['range_proofs'].include?(proof)
        result['safe_increment'] |= Array(relation['index_aliases'])
      end
      result['range_relations'].delete(condition_slot)
      result['safe_increment'].uniq!.nil? ? result['safe_increment'].sort! : result['safe_increment']
      result
    rescue StandardError
      query_flow_reset(regs)
    end

    def query_core_array_get_range_proof(record, ins, receiver, argument, flow)
      query_core_indexed_get_range_proof(record, ins, receiver, argument, flow, indexed_kind: 'array')
    end

    # A selected indexed read may drop its out-of-range Nil alternative only
    # when the current receiver and index are must-aliases of the values used
    # by the true edge of an exact nonnegative `index < length` comparison.
    # The indexed kind keeps Array element access separate from String bytes;
    # String character slicing and character length never enter this proof.
    def query_core_indexed_get_range_proof(record, ins, receiver, argument, flow, indexed_kind:)
      op = ins['op']; args = Array(ins['args']); destination = args[0]
      receiver_slot = op.start_with?('SSEND') ? 0 : destination
      argument_slot = destination + 1
      return nil unless %w[array string_bytes].include?(indexed_kind) &&
        receiver_slot.is_a?(Integer) && argument_slot.is_a?(Integer) &&
        query_fact_definitely_nonnegative_integer?(argument) &&
        !Array(receiver['unknowns']).any? && Array(receiver['values']).one?
      Array(flow && flow['range_proofs']).find do |proof|
        proof['indexed_kind'] == indexed_kind &&
          proof['index_nonnegative'] == true && proof['length_nonnegative'] == true &&
          Array(proof['index_aliases']).any? { |slot| query_flow_same_value?(flow, argument_slot, slot) } &&
          Array(proof['array_aliases']).any? { |slot| query_flow_same_value?(flow, receiver_slot, slot) }
      end
    rescue StandardError
      nil
    end

    def query_widen_integer_union(fact)
      values = Array(fact && fact['values'])
      return fact unless fact.is_a?(Hash) && Array(fact['unknowns']).empty? && values.length > 1 &&
        values.all? { |value| value.is_a?(Hash) && value['class'] == 'Integer' && immediate_integer_fact?(value) }
      widened = {'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true,
        'integer_widened' => true}
      if values.all? { |value| query_integer_value_definitely_nonnegative?(value) }
        widened['integer_nonnegative'] = true
      end
      known([widened])
    rescue StandardError
      fact
    end

    def enqueue_query_state(states, worklist, destination, regs, world, heap, pending = nil,
      flow_state: nil, loop_join: false)
      pending_slots = query_pending_slots(pending)
      state_key = [destination, pending_query_key(pending_slots)]
      incoming_flow = flow_state ? query_flow_copy(flow_state) : query_flow_reset(regs)
      existing = states[state_key]
      unless existing
        if states.length >= MAX_QUERY_STATES
          raise BudgetExceeded, "query state budget exceeded (#{MAX_QUERY_STATES}) at destination #{destination}"
        end
        states[state_key] = {'regs' => regs, 'world' => world, 'heap' => heap_copy(heap), 'pending' => Marshal.load(Marshal.dump(pending_slots)),
          'flow' => incoming_flow}
        worklist << state_key unless worklist.include?(state_key)
        return true
      end
      left_af = existing['regs'].transform_values { |fact| query_to_analysis_fact(fact) }
      right_af = regs.transform_values { |fact| query_to_analysis_fact(fact) }
      joined_af = @cfg_adapter.send(:join_regs, left_af, right_af)
      joined_regs = joined_af.to_h do |slot, fact|
        causes = Array(existing['regs'][slot]&.dig('unknowns')) + Array(regs[slot]&.dig('unknowns'))
        causes << {'kind' => 'type', 'reason' => 'register missing on a control-flow predecessor'} unless existing['regs'].key?(slot) && regs.key?(slot)
        [slot, analysis_to_query_fact(fact, causes)]
      end
      if loop_join
        joined_regs.transform_values! { |fact| query_widen_integer_union(fact) }
      end
      joined_world = join_query_fact(existing['world'], world)
      joined_heap = heap_join(existing['heap'], heap)
      joined_pending = join_query_pending(existing['pending'], pending_slots)
      joined_flow = query_flow_join(existing['flow'], incoming_flow, existing['regs'], regs)
      changed = joined_regs != existing['regs'] || joined_world != existing['world'] || joined_heap != existing['heap'] ||
        joined_pending != existing['pending'] || joined_flow != existing['flow']
      if changed
        states[state_key] = {'regs' => joined_regs, 'world' => joined_world, 'heap' => joined_heap, 'pending' => joined_pending,
          'flow' => joined_flow}
        worklist << state_key unless worklist.include?(state_key)
      end
      changed
    end

    def validated_successors(record, index)
      ins = record.fetch('instructions')[index]
      op = ins['op']; args = ins.fetch('args', [])
      pc_index = record.fetch('instructions').each_with_index.to_h { |entry, i| [entry['pc'], i] }
      following_pc = record.fetch('instructions')[index + 1]&.fetch('pc', nil) || record['ilen']
      if %w[JMP JMPUW].include?(op)
        raw = args.fetch(0)
        raw -= 65_536 if raw >= 32_768
        target_pc = ins.fetch('aot_jump_target') { following_pc && following_pc + raw }
        target = pc_index[target_pc]
        return [[], "unconditional jump target #{target_pc.inspect} is invalid"] unless target
        shared = @cfg_adapter.send(:successors, record, index)
        return [[], 'ReceiverFacts CFG successor disagrees with normalized jump target'] unless shared.uniq == [target]
        return [shared, nil]
      end
      if %w[JMPIF JMPNOT JMPNIL].include?(op)
        raw = args.fetch(1)
        raw -= 65_536 if raw >= 32_768
        target_pc = ins.fetch('aot_jump_target') { following_pc && following_pc + raw }
        fallthrough_pc = record.fetch('instructions')[index + 1]&.fetch('pc', nil)
        pcs = [fallthrough_pc, target_pc].uniq
        return [[], 'conditional branch has no fallthrough PC'] unless fallthrough_pc
        missing = pcs.reject { |pc| pc_index.key?(pc) }
        return [[], "conditional branch target #{missing.first.inspect} is invalid"] unless missing.empty?
        expected = pcs.map { |pc| pc_index.fetch(pc) }.uniq.sort
        shared = @cfg_adapter.send(:successors, record, index)
        return [[], 'ReceiverFacts CFG successors disagree with normalized conditional targets'] unless shared.uniq.sort == expected
        return [shared, nil]
      end
      [@cfg_adapter.send(:successors, record, index), nil]
    rescue IndexError, KeyError => error
      [[], "malformed control-flow operand (#{error.class})"]
    end

    # Widen every join edge inside a CFG cycle, not only the numerically
    # backward jump. Registers can reach a loop body again over its ordinary
    # forward edges, so widening only the backedge leaves unions such as
    # literal 0 | widened Integer at an ADDI site in the body.
    def query_cfg_loop_join_edges(record)
      instructions = record.fetch('instructions', [])
      count = instructions.length
      return Set.new unless record['id'].is_a?(Integer) && count.positive? && count <= MAX_ARRAY_CFG_NODES

      cfg = array_cfg_cycle_info(record['id'])
      return Set.new if cfg['invalid']
      component_by_index = cfg['scc_by_index']
      cyclic_pcs = cfg['cyclic_pcs']
      return Set.new unless component_by_index.is_a?(Array) && component_by_index.length == count && cyclic_pcs.is_a?(Set)

      adjacency = count.times.map do |index|
        successors, error = validated_successors(record, index)
        next [] if error
        successors.select { |destination| destination.is_a?(Integer) && destination.between?(0, count - 1) }.uniq
      end
      edges = Set.new
      adjacency.each_with_index do |successors, source|
        successors.each do |destination|
          same_component = component_by_index[source] == component_by_index[destination]
          cyclic_component = cyclic_pcs.include?(instructions[source]['pc'])
          next unless same_component && cyclic_component
          edges << [source, destination]
        end
      end
      edges
    rescue SystemStackError, StandardError
      Set.new
    end

    def conditional_successors(record, index, regs, successors = nil)
      successors ||= @cfg_adapter.send(:successors, record, index)
      return successors unless successors.length == 2
      ins = record.fetch('instructions')[index]
      condition = regs.fetch(ins.fetch('args')[0]) { unknown('type', 'missing branch condition') }
      return successors unless condition['unknowns'].empty? && !condition['values'].empty?
      predicates = condition['values'].map do |value|
        if ins['op'] == 'JMPNIL'
          value['class'] == 'NilClass'
        else
          !%w[NilClass FalseClass].include?(value['class'])
        end
      end.uniq
      return successors unless predicates.length == 1
      take_jump = ins['op'] == 'JMPNOT' ? !predicates.first : predicates.first
      jump_index = conditional_jump_index(record, index)
      chosen = take_jump ? jump_index : index + 1
      successors.include?(chosen) ? [chosen] : []
    end

    def branch_edge_regs(record, index, destination, regs, edges)
      ins = record.fetch('instructions')[index]
      return regs unless %w[JMPIF JMPNOT JMPNIL].include?(ins['op']) && edges.length == 2
      condition = regs.fetch(ins.fetch('args')[0]) { unknown('type', 'missing branch condition') }
      return regs unless condition['unknowns'].empty?
      take_jump = destination == conditional_jump_index(record, index)
      positive = ins['op'] == 'JMPNOT' ? !take_jump : take_jump
      selected = condition['values'].select do |value|
        if ins['op'] == 'JMPNIL'
          (value['class'] == 'NilClass') == positive
        else
          (!%w[NilClass FalseClass].include?(value['class'])) == positive
        end
      end
      return nil if selected.empty?
      narrowed = regs.merge(ins['args'][0] => known(selected))
      predicate_partition = condition['predicate_partition']
      if predicate_partition.is_a?(Hash) && predicate_partition['source_registers'].is_a?(Array)
        source_values = positive ? predicate_partition['true_values'] : predicate_partition['false_values']
        predicate_partition['source_registers'].each do |slot|
          narrowed[slot] = known(Array(source_values)) if slot.is_a?(Integer) && slot >= 0
        end
      end
      rescue_partition = condition['rescue_partition']
      if rescue_partition.is_a?(Hash) && rescue_partition['register'].is_a?(Integer)
        source_values = positive ? rescue_partition['true_values'] : rescue_partition['false_values']
        narrowed[rescue_partition['register']] = known(Array(source_values))
      end
      narrowed
    end

    def conditional_jump_index(record, index)
      ins = record.fetch('instructions')[index]
      raw = ins.fetch('args')[1]
      raw -= 65_536 if raw >= 32_768
      following_pc = record.fetch('instructions')[index + 1]&.fetch('pc', nil)
      target_pc = ins.fetch('aot_jump_target') { following_pc && following_pc + raw }
      record.fetch('instructions').index { |instruction| instruction['pc'] == target_pc }
    end

    def native_is_a_selected?(receiver, argument, world, argc:)
      return nil unless argc == 1 && receiver['unknowns'].empty? && argument['unknowns'].empty? && world['unknowns'].empty?
      return nil unless receiver['values'].one? && argument['values'].one?
      value = receiver['values'].first
      target = argument['values'].first
      return nil unless value['kind'] == 'instance' && target['kind'] == 'class'
      return nil unless target['class'] && @classes.key?(target['class'])
      object = value['object_id'] && @objects[value['object_id']]
      # Runtime dispatch/ancestor lookup begins at vm_object_dispatch_class,
      # which can be a saved per-object singleton class. Until that complete
      # ancestry is represented here, do not refine from the ordinary class.
      return nil if object && object['singleton_class']
      return nil unless lookup_receiver(value, 'is_a?') == []
      ancestors = constant_ancestors(value['class'])
      return nil if ancestors.any? do |owner|
        row = @classes[owner] || {}
        Array(row['undefined_methods']).include?('is_a?') || Array(row['removed_native_methods']).include?('is_a?') ||
          @snapshot.fetch('method_native_aliases', {}).key?(owner + '#is_a?')
      end
      known([{'class' => (ancestors.include?(target['class']) ? 'TrueClass' : 'FalseClass'), 'kind' => 'instance'}])
    end

    # Full-direct ! is the runtime truthiness primitive. It does not invoke
    # Ruby equality or mutate the receiver, but a saved `!` method/alias or
    # singleton dispatch still takes precedence and must remain unresolved.
    def native_truthiness_not_selected?(receiver, world, argc:)
      return false unless argc == 0 && receiver['unknowns'].empty? && world['unknowns'].empty? && !receiver['values'].empty?
      receiver['values'].all? do |value|
        next false unless value['class'].is_a?(String) && value['kind'].is_a?(String) && value['class_upper_bound'] != true
        # Class objects dispatch through their metaclass; until that ancestry is
        # modeled here, don't borrow the instance-class visibility chain.
        next false if value['kind'] == 'class'
        object = value['object_id'].is_a?(Integer) && @objects[value['object_id']]
        next false if object && object['singleton_class']
        next false if value['kind'] == 'class' && @classes.dig(value['class'], 'singleton_class')
        chain, error = validated_lookup_ancestry(value['class'])
        next false if error || chain.empty?
        next false unless chain.all? { |owner| public_dispatch_entry?(owner, '!') }
        next false unless lookup_receiver(value, '!') == []
        next false if @snapshot.fetch('method_native_aliases', {}).keys.any? { |key| key.end_with?('#!') && chain.include?(key.split('#', 2).first) }
        next false if @snapshot.fetch('aot_lookup_methods', {}).keys.any? { |key| key.end_with?('#!') && chain.include?(key.split('#', 2).first) }
        chain.none? do |owner|
          row = @classes[owner]
          !row || Array(row['undefined_methods']).include?('!') || Array(row['removed_native_methods']).include?('!') ||
            Array(row['native_methods']).include?('!')
        end
      end
    end

    # BasicObject#!= is implemented as a dynamic `==` send followed by Ruby
    # truthiness negation. Only its NORMAL return is always Boolean; the
    # delegated call can still raise, return nonlocally, or mutate dispatch
    # and heap state. Select this fallback only when the current lookup graph
    # proves there is no user-visible `!=` override.
    def native_object_not_equal_selected?(receiver, world, argc:)
      return false unless argc == 1 && @snapshot['builtin_semantics'] == 'sealed-core-v1' &&
        @classes.dig('BasicObject', 'builtin') == true && receiver.is_a?(Hash) && world.is_a?(Hash) &&
        receiver['unknowns'] == [] && receiver['values'].is_a?(Array) && !receiver['values'].empty? &&
        world['unknowns'] == [] && world['values'] == [{'world' => 'snapshot'}]

      receiver['values'].all? do |value|
        next false unless value.is_a?(Hash) && value['class'].is_a?(String) &&
          value['kind'].is_a?(String) && value['class_upper_bound'] != true && value['kind'] != 'class'
        klass = value['class']
        next false unless @classes.key?(klass)

        object = nil
        if immediate_integer_fact?(value)
          # Tagged Integer values cannot carry singleton methods.
          next false unless klass == 'Integer'
        elsif %w[NilClass TrueClass FalseClass Symbol].include?(klass)
          # These VM values are immediate and have no object-specific lookup.
          next false unless value['kind'] == 'instance' &&
            !%w[object_id allocation_id fresh_instance].any? { |name| value.key?(name) }
        else
          object_id = value['object_id']
          next false unless object_id.is_a?(Integer) && object_id.positive? && !@duplicate_object_ids.include?(object_id)
          object = @objects[object_id]
          expected_kind = {'string' => 'String', 'array' => 'Array', 'hash' => 'Hash'}.fetch(value['kind'], 'Instance')
          next false unless object.is_a?(Hash) && object['id'] == object_id && object['kind'] == expected_kind &&
            (object['class'].nil? || object['class'] == klass)
          next false if object['singleton_class'] ||
            %w[singleton_methods singleton_prepend].any? do |key|
              object.key?(key) && (!object[key].is_a?(Array) || !object[key].empty?)
            end
        end

        chain, error = validated_lookup_ancestry(klass)
        next false if error || chain.empty? || !chain.include?('BasicObject')
        next false unless chain.all? { |owner| public_dispatch_entry?(owner, '!=') }
        next false unless lookup_receiver(value, '!=') == []
        next false if @snapshot.fetch('method_native_aliases', {}).keys.any? do |key|
          key.end_with?('#!=') && chain.include?(key.split('#', 2).first)
        end
        next false if @snapshot.fetch('aot_lookup_methods', {}).keys.any? do |key|
          key.end_with?('#!=') && chain.include?(key.split('#', 2).first)
        end

        chain.none? do |owner|
          row = @classes[owner]
          key = owner + '#!='
          !row || row['reopened'] == true || row.key?('native_base') ||
            !Array(row['prepends']).empty? || Array(row['native_methods']).include?('!=') ||
            Array(row['undefined_methods']).include?('!=') || Array(row['removed_native_methods']).include?('!=') ||
            @methods.key?(key) || @core_methods.key?(key) ||
            @snapshot.fetch('method_closures', {}).key?(key)
        end
      end
    rescue StandardError
      false
    end

    # The Integer scalar arm implements `==` by forwarding a nonnumeric right
    # operand to that operand's `==`. For the exact Integer/NilClass pair
    # domain, every delegated target is either Integer's direct numeric arm or
    # GenericGenerator's Object#== value_eq fallback. Those paths return a
    # Boolean without Ruby callbacks, heap writes, dispatch-world changes, or
    # raises. Keep all other operand pairs on the open callback path.
    def native_object_not_equal_equality_closed?(receiver, argument, world)
      return false unless @snapshot['builtin_semantics'] == 'sealed-core-v1' &&
        world.is_a?(Hash) && world['unknowns'] == [] && world['values'] == [{'world' => 'snapshot'}] &&
        query_fact_known?(receiver) && query_fact_known?(argument)
      return false if receiver['values'].length * argument['values'].length > MAX_OUTCOME_VALUES
      return false unless (receiver['values'] + argument['values']).all? do |value|
        exact_integer_or_nil_value?(value)
      end

      receiver['values'].product(argument['values']).all? do |left, right|
        if left['class'] == 'Integer'
          next false unless integer_comparison_selected?('==')
          if right['class'] == 'NilClass'
            native_object_equality_fallback_selected?(right)
          else
            true
          end
        else
          native_object_equality_fallback_selected?(left)
        end
      end
    rescue StandardError
      false
    end

    def exact_integer_or_nil_value?(value)
      return false unless value.is_a?(Hash) && value['kind'] == 'instance' && value['class_upper_bound'] != true
      case value['class']
      when 'Integer'
        immediate_integer_fact?(value) && @classes.dig('Integer', 'builtin') == true &&
          !value['object_id'] && !value['allocation_id'] && value['fresh_instance'] != true
      when 'NilClass'
        !value['object_id'] && !value['allocation_id'] && value['fresh_instance'] != true
      else
        false
      end
    end

    # The GenericGenerator Object#== fallback calls $value_eq directly. Verify
    # every lookup owner between the exact NilClass value and that fallback so
    # aliases, visibility changes, saved bodies, prepends, and undef/remove
    # barriers cannot introduce a callback.
    def native_object_equality_fallback_selected?(value)
      return false unless value.is_a?(Hash) && value['class'] == 'NilClass' && exact_integer_or_nil_value?(value)
      chain, error = validated_lookup_ancestry('NilClass')
      return false if error || chain.empty? || !chain.include?('Object') || !chain.include?('BasicObject')
      return false unless chain.all? { |owner| public_dispatch_entry?(owner, '==') }
      return false unless lookup_receiver(value, '==') == []
      return false if @snapshot.fetch('method_native_aliases', {}).keys.any? do |key|
        key.end_with?('#==') && chain.include?(key.split('#', 2).first)
      end
      return false if @snapshot.fetch('aot_lookup_methods', @methods).keys.any? do |key|
        key.end_with?('#==') && chain.include?(key.split('#', 2).first)
      end

      chain.none? do |owner|
        row = @classes[owner]
        key = owner + '#=='
        !row || row['reopened'] == true || row.key?('native_base') || !Array(row['prepends']).empty? ||
          Array(row['native_methods']).include?('==') || Array(row['undefined_methods']).include?('==') ||
          Array(row['removed_native_methods']).include?('==') || @methods.key?(key) || @core_methods.key?(key) ||
          @snapshot.fetch('method_closures', {}).key?(key)
      end
    rescue StandardError
      false
    end

    # The full-direct object-parity runtime resolves GETCONST against the
    # lexical owner chain and saved constant tables. A miss is a checked
    # NameError (not reflective const_missing); capture-time autoload records
    # are not executable request-time effects in this runtime.
    def snapshot_constant(id, op, name, regs, ins, world, chain)
      reason = "IREP #{id} pc #{ins['pc']}: #{op} constant #{name.inspect} has no unique saved full-direct value"
      return unknown('dispatch_world', reason) unless world['unknowns'].empty?
      module_lookup = false
      owners = if op == 'GETMCNST'
        receiver = regs.fetch(ins.fetch('args')[0]) { unknown('type', reason) }
        return receiver unless receiver['unknowns'].empty?
        return unknown('type', reason) unless receiver['values'].one? && receiver['values'][0]['kind'] == 'class'
        owner = receiver['values'][0]['class']
        return unknown('type', reason) unless @classes.key?(owner) && !owner.start_with?('SingletonClass:', 'SingletonObject:')
        module_lookup = !!@classes.dig(owner, 'module')
        [owner] + constant_ancestors(owner).reject { |candidate| candidate == owner }
      else
        lexical_owner = lexical_owner_for(id, chain)
        return unknown('type', reason) unless lexical_owner
        return unknown('type', reason) if lexical_owner.start_with?('SingletonClass:', 'SingletonObject:')
        lexical_constant_chain(lexical_owner)
      end
      return unknown('type', reason) if name.nil? || owners.empty?
      search = []
      if op == 'GETMCNST'
        owners.each { |owner| search << owner unless search.include?(owner) }
      else
        owners.each do |owner|
          constant_ancestors(owner).each { |candidate| search << candidate unless candidate == 'Object' || search.include?(candidate) }
        end
      end
      # vm_object_constant(owner, inherit=1) does not fall back to Object for
      # module owners. Classes get Object through their ancestry, while Object
      # itself additionally uses the fixed runtime class catalog.
      search << 'Object' if op == 'GETCONST' || !module_lookup
      search.uniq!
      search.each do |owner|
        constants = @classes.dig(owner, 'constants') || {}
        next unless constants.key?(name)
        value = decode_snapshot_value(constants[name])
        return value || unknown('type', reason)
      end
      unknown('type', reason)
    end

    def decode_snapshot_value(encoded)
      return unless encoded.is_a?(Hash)
      object = encoded.key?('ref') && @objects[encoded['ref']]
      return unless object
      case object['kind']
      when 'ClassRef' then known([{'class' => object['name'], 'kind' => 'class', 'object_id' => object['id']}])
      when 'Instance' then known([{'class' => object['class'], 'kind' => 'instance', 'object_id' => object['id']}])
      when 'Hash' then known([{'class' => object['class'] || 'Hash', 'kind' => 'hash', 'object_id' => object['id']}])
      when 'Array' then known([{'class' => object['class'] || 'Array', 'kind' => 'array', 'object_id' => object['id']}])
      when 'String' then known([{'class' => object['class'] || 'String', 'kind' => 'string', 'object_id' => object['id']}])
      end
    end

    def constant_ancestors(owner, seen = [])
      return [] unless owner && @classes.key?(owner) && !seen.include?(owner)
      seen = seen + [owner]
      row = @classes.fetch(owner)
      prepended = Array(row['prepends']).flat_map { |name| constant_ancestors(name, seen) }
      included = Array(row['includes']).flat_map { |name| constant_ancestors(name, seen) }
      parent = @classes.find { |_name, metadata| metadata['id'] == row['super'] }&.first
      prepended + [owner] + included + constant_ancestors(parent, seen)
    end

    def lexical_owner_for(id, chain)
      if (target = chain.last&.dig('target'))
        return chain.last['lexical_global_owner'] if chain.last['lexical_global_owner']
        return if chain.last['lexical_unknown']
        owner, selector = target.split('#', 2)
        return if !selector || @snapshot.fetch('method_closures', {}).key?(target)
        return owner if @methods[target] == id
        return
      end
      owners = @methods.filter_map { |key, mapped_id| key.split('#', 2).first if mapped_id == id }.uniq
      return owners.first if owners.one?
      return if owners.length > 1
      saved = @snapshot.fetch('irep_owners', {})[id.to_s]
      saved if saved && @classes.key?(saved)
    end

    # vm_object_saved_lexical_class_owner maps a nested class to its existing
    # lexical namespace by the final `::` component. It does not use the IREP
    # nesting array as a substitute for the active method owner.
    def lexical_constant_chain(owner)
      result = []; current = owner
      while current && @classes.key?(current) && !result.include?(current)
        result << current
        parent = current.rpartition('::').first
        current = parent.empty? || !@classes.key?(parent) ? nil : parent
      end
      result
    end

    def native_class_new_selected?(receiver, world)
      return false unless receiver['unknowns'].empty? && world['unknowns'].empty? && receiver['values'].one?
      value = receiver['values'].first
      return false unless value['kind'] == 'class' && value['class'] && @classes.key?(value['class'])
      owner = value['class']
      return false if owner.start_with?('SingletonClass:', 'SingletonObject:') || @classes.dig(owner, 'module')
      return false if %w[Class Module].include?(owner)
      return false unless lookup_receiver(value, 'new') == []
      return false if @classes.dig(owner, 'singleton_of') || constant_ancestors(owner).include?('Array') || constant_ancestors(owner).include?('Mutex')
      ancestry = constant_ancestors(owner)
      hash_subclass = ancestry.include?('Hash')
      special = %w[Array Hash Mutex String Regexp Range Exception Struct Data Enumerator].any? { |base| ancestry.include?(base) }
      %w[Class Module Object].each do |base|
        row = @classes[base] || {}
        return false if @methods.key?(base + '#new') || @snapshot.fetch('method_native_aliases', {}).key?(base + '#new')
        return false if Array(row['undefined_methods']).include?('new') || Array(row['removed_native_methods']).include?('new')
      end
      # The exact generated native arm is Hash#new for Hash descendants. Any
      # saved singleton override or lookup barrier before Class invalidates it.
      singleton = @classes.dig(owner, 'singleton_class')
      if singleton
        constant_ancestors(singleton).each do |ancestor|
          break if ancestor == 'Class'
          row = @classes[ancestor] || {}
          return false if @methods.key?(ancestor + '#new') || @snapshot.fetch('method_native_aliases', {}).key?(ancestor + '#new')
          return false if Array(row['undefined_methods']).include?('new') || Array(row['removed_native_methods']).include?('new')
        end
      end
      return false if @classes.dig(owner, 'builtin') || @classes.dig(owner, 'native_base')
      hash_subclass || !special
    end

    def native_scalar_selected?(receiver, method, world, argc:)
      return false unless %w[to_i to_int to_s __to_int].include?(method) && argc == 0
      return false unless receiver['unknowns'].empty? && world['unknowns'].empty? && receiver['values'].one?
      value = receiver['values'].first
      if method == 'to_s'
        return native_string_to_s_selected?(value) if value['class'] == 'String'
        return native_integer_to_s_selected?(value) if value['class'] == 'Integer'
        return native_nil_bool_to_s_selected?(value) if %w[NilClass TrueClass FalseClass].include?(value['class'])
        return false
      end
      return false unless immediate_integer_fact?(value)
      lookup_name = method == '__to_int' ? '__to_int' : method
      return false unless lookup_receiver(value, lookup_name) == []
      ancestors, error = validated_lookup_ancestry('Integer')
      return false if error || ancestors.empty?
      return false unless ancestors.all? { |owner| public_dispatch_entry?(owner, method) }
      ancestors.each do |owner|
        row = @classes[owner] || {}
        key = owner + '#' + lookup_name
        return false if @methods.key?(key) || @snapshot.fetch('method_native_aliases', {}).key?(key)
        return false if @snapshot.fetch('method_closures', {}).key?(key) || @snapshot.fetch('aot_lookup_methods', @methods).key?(key)
        return false if Array(row['undefined_methods']).include?(lookup_name) || Array(row['removed_native_methods']).include?(lookup_name)
      end
      true
    end

    def native_integer_to_s_selected?(value)
      return false unless immediate_integer_fact?(value)
      return false unless @classes.dig('Integer', 'builtin') == true
      selected_native_owner(value, 'to_s', 'Integer') && public_dispatch_entry?('Integer', 'to_s')
    end

    # Nil/Bool to_s selects the explicit owner barrier added to
    # vm_object_parity.rb, then vm_scalar_text returns the cached guest text
    # value. Model only exact String class, not freshness or identity.
    def native_nil_bool_to_s_selected?(value)
      return false unless value.is_a?(Hash) && %w[NilClass TrueClass FalseClass].include?(value['class']) &&
        value['kind'] == 'instance' && value['class_upper_bound'] != true &&
        !value['object_id'] && !value['allocation_id'] && value['fresh_instance'] != true
      klass = value['class']
      if value.key?('host_json_codec_class')
        return false unless value['host_json_codec_class'] == klass &&
          host_json_codec_metadata_valid? && host_codec_value_fact?(value)
      end
      return false unless @classes.dig(klass, 'builtin') == true
      selected_native_owner(value, 'to_s', klass) && public_dispatch_entry?(klass, 'to_s')
    end

    # Partition an exact receiver union per value. Scalar native arms use the
    # source-reviewed transfer; exact saved mappings are invoked; containers
    # and every uncovered lookup arm remain explicit UNKNOWN alternatives.
    def exact_to_s_partition(receiver, selector, world, heap, argc:, block_send:)
      return unless selector == 'to_s' && argc == 0 && !block_send && receiver.is_a?(Hash) &&
        receiver['unknowns'] == [] && receiver['values'].is_a?(Array) && !receiver['values'].empty? &&
        world.is_a?(Hash) && world['unknowns'] == [] && heap.is_a?(Hash) && heap['unknown'] != true

      return unless receiver['values'].all? { |value| exact_to_s_receiver_value?(value) }

      native_values = []
      saved_values = []
      unresolved_values = []
      saved_candidate_mappings = []
      receiver['values'].each do |value|
        klass = value['class']
        native = case klass
        when 'String' then native_string_to_s_selected?(value)
        when 'Integer' then native_integer_to_s_selected?(value)
        when 'NilClass', 'TrueClass', 'FalseClass' then native_nil_bool_to_s_selected?(value)
        when 'Array', 'Hash' then host_codec_container_to_s_selected?(value, world, heap)
        else false
        end
        if native
          native_values << value
          next
        end

        lookup_start = to_s_lookup_start(value)
        selected = lookup_selected(lookup_start, 'to_s', [])
        key = if selected.is_a?(Array) && selected[1] == :saved
          selected.first + '#to_s'
        end
        target_id = key && @dispatch_methods[key]
        _ancestry, ancestry_error = validated_lookup_ancestry(lookup_start)
        saved_mapping = key && target_id.is_a?(Integer) && !ancestry_error &&
          !@snapshot.fetch('method_closures', {}).key?(key) &&
          !@snapshot.fetch('aot_lookup_methods', {}).key?(key) &&
          saved_method_original_name(key) == 'to_s' && public_dispatch_entry?(selected.first, 'to_s')
        if saved_mapping && @records.key?(target_id)
          saved_values << value
        else
          unresolved_values << value
          saved_candidate_mappings << key if saved_mapping
        end
      end

      {'native_values' => native_values, 'saved_values' => saved_values,
       'unresolved_values' => unresolved_values,
       'saved_candidate_mappings' => saved_candidate_mappings.uniq.sort}
    end

    def exact_to_s_receiver_value?(value)
      return false unless value.is_a?(Hash) && value['class'].is_a?(String) && @classes.key?(value['class']) &&
        value['class_upper_bound'] != true
      expected_kind = {'String' => 'string', 'Array' => 'array', 'Hash' => 'hash'}[value['class']]
      return false if expected_kind && value['kind'] != expected_kind
      return false unless expected_kind || %w[instance class].include?(value['kind'])

      if value.key?('host_json_codec_class')
        return false unless value['host_json_codec_class'] == value['class'] &&
          host_json_codec_metadata_valid? && host_codec_value_fact?(value)
      end

      if value.key?('object_id')
        object_id = value['object_id']
        return false unless object_id.is_a?(Integer)
        object = @objects[object_id]
        return false unless object.is_a?(Hash)
        if value['kind'] == 'class'
          return false unless object['kind'] == 'ClassRef' && object['name'] == value['class']
        else
          object_class = object['class'] || {'string' => 'String', 'array' => 'Array', 'hash' => 'Hash'}[value['kind']]
          return false unless object_class == value['class']
          expected_object_kind = {'string' => 'String', 'array' => 'Array', 'hash' => 'Hash'}.fetch(value['kind'], 'Instance')
          return false unless object['kind'] == expected_object_kind
        end
      end

      lookup_start = to_s_lookup_start(value)
      ancestry, error = validated_lookup_ancestry(lookup_start)
      !error && ancestry.is_a?(Array) && !ancestry.empty?
    end

    def to_s_lookup_start(value)
      if value['kind'] == 'class'
        singleton = @classes.dig(value['class'], 'singleton_class') || "SingletonClass:#{value['class']}"
        @classes.key?(singleton) ? singleton : 'Class'
      else
        object = value['object_id'].is_a?(Integer) && @objects[value['object_id']]
        object && object['singleton_class'] || value['class']
      end
    end

    def host_codec_value_fact?(value)
      return false unless value.is_a?(Hash) && HOST_JSON_CODEC_CLASSES.include?(value['class']) &&
        value['host_json_codec_class'] == value['class'] && value['class_upper_bound'] != true &&
        !value['object_id'] && !value['allocation_id'] && value['fresh_instance'] != true
      expected_kind = {'Array' => 'array', 'Hash' => 'hash', 'String' => 'string'}.fetch(value['class'], 'instance')
      return false unless value['kind'] == expected_kind
      return immediate_integer_fact?(value) if value['class'] == 'Integer'
      return value['host_codec_string_bytes_unknown'] == true && value['codec_primitive'] == true if value['class'] == 'String'
      return value['host_codec_container'] == true if %w[Array Hash].include?(value['class'])
      value['codec_primitive'] == true
    end

    def host_codec_tree_pristine?(value, heap)
      return false unless value.is_a?(Hash) && heap.is_a?(Hash) && heap['unknown'] == false &&
        host_codec_tree_root_metadata_valid?
      token = value['codec_tree_token']
      return false unless token.is_a?(String) && token == @host_codec_tree_token &&
        heap.fetch('codec_trees', {})[token] == true
      if value['codec_tree_root'] == true
        return false unless value['class'] == 'Hash' && value['kind'] == 'hash' &&
          value['class_upper_bound'] != true && value['allocation_id'] == "entry:#{@entry}:arg1" &&
          !value['object_id'] && value['frozen'] != true
        shape = heap.fetch('hashes', {})["allocation:#{value['allocation_id']}"]
        return shape.is_a?(Hash) && shape['unknown'] == false && shape['codec_tree_token'] == token &&
          shape['string_keys'] == true && shape['default_nil'] == true && shape['default_proc_nil'] == true &&
          shape['value_fact'].is_a?(Hash) && shape['value_fact']['unknowns'] == []
      end
      host_codec_value_fact?(value)
    rescue StandardError
      false
    end

    def host_codec_tree_symbol_unambiguous?(name)
      rows = @snapshot['symbols']
      return false unless rows.is_a?(Array)
      matching = rows.select { |row| row.is_a?(Hash) && row['name'] == name }
      return false unless matching.one? && matching.first['id'].is_a?(Integer) && matching.first['id'].between?(1, 0xffff_ffff)
      id = matching.first['id']
      rows.count { |row| row.is_a?(Hash) && row['id'] == id } == 1
    end

    # Resolve only the source-emitted Object/Integer and seven to_s barriers.
    # This mirrors vm_object_lookup's order: prepend, owner entries/barriers,
    # include, native-class barrier, parent. The native-class barrier is a no-op
    # for these selectors (its only non-Kernel arm is Array-class #[]).
    def host_codec_tree_lookup_selected(owner, selector, active = [])
      return [owner, :blocked] unless owner.is_a?(String) && !active.include?(owner)
      row = @classes[owner]
      return [owner, :blocked] unless row.is_a?(Hash) && host_codec_tree_class_id_unambiguous?(owner)
      prepends = row.fetch('prepends', [])
      includes = row.fetch('includes', [])
      return [owner, :blocked] unless prepends.is_a?(Array) && prepends.all? { |name| name.is_a?(String) } &&
        includes.is_a?(Array) && includes.all? { |name| name.is_a?(String) }
      next_active = active + [owner]
      prepends.each do |ancestor|
        selected = host_codec_tree_lookup_selected(ancestor, selector, next_active)
        return selected unless selected.nil?
      end

      key = owner + '#' + selector
      return [owner, :blocked] if @snapshot.fetch('method_closures', {}).key?(key) ||
        @snapshot.fetch('aot_lookup_methods', {}).key?(key)
      return [owner, :blocked] if @snapshot.fetch('method_native_aliases', {}).key?(key) ||
        Array(row['undefined_methods']).include?(selector) || Array(row['removed_native_methods']).include?(selector)
      if @snapshot.fetch('method_visibility', {}).key?(key)
        return [owner, :blocked] unless @snapshot.fetch('method_visibility', {})[key] == 'public'
      end
      return [owner, :saved] if @methods.key?(key) || @core_methods.key?(key)
      if HOST_CODEC_TREE_NATIVE_BARRIERS.fetch(owner, []).include?(selector)
        return [owner, :blocked] unless row['builtin'] == true && row['module'] != true && !row.key?('native_base')
        return [owner, :native]
      end

      includes.each do |ancestor|
        selected = host_codec_tree_lookup_selected(ancestor, selector, next_active)
        return selected unless selected.nil?
      end
      parent_id = row['super']
      if parent_id
        return [owner, :blocked] unless parent_id.is_a?(Integer) && parent_id.between?(1, 0xffff_ffff)
        parents = @classes.select { |_name, metadata| metadata.is_a?(Hash) && metadata['id'] == parent_id }.keys
        return [owner, :blocked] unless parents.one?
        return host_codec_tree_lookup_selected(parents.first, selector, next_active)
      end
      nil
    rescue StandardError
      [owner, :blocked]
    end

    def host_codec_tree_native_owner?(owner, selector, expected_owner)
      return false unless host_codec_tree_symbol_unambiguous?(selector)
      ancestry, error = validated_lookup_ancestry(owner)
      return false if error || !ancestry.is_a?(Array) || ancestry.empty? ||
        !ancestry.all? { |ancestor| host_codec_tree_class_id_unambiguous?(ancestor) }
      selected = host_codec_tree_lookup_selected(owner, selector)
      selected == [expected_owner, :native] && public_dispatch_entry?(expected_owner, selector)
    end

    def host_codec_tree_inspect_closed?
      return false unless host_codec_tree_root_metadata_valid? && host_codec_tree_symbol_unambiguous?('inspect')
      HOST_JSON_CODEC_CLASSES.all? do |klass|
        expected_owner = klass == 'Integer' ? 'Integer' : 'Object'
        host_codec_tree_native_owner?(klass, 'inspect', expected_owner)
      end
    end

    def host_codec_container_to_s_selected?(value, world, heap)
      return false unless value.is_a?(Hash) && %w[Array Hash].include?(value['class']) &&
        value['kind'] == (value['class'] == 'Array' ? 'array' : 'hash') && value['class_upper_bound'] != true &&
        world.is_a?(Hash) && world['unknowns'] == [] && host_codec_tree_pristine?(value, heap) &&
        host_codec_tree_inspect_closed?
      klass = value['class']
      host_codec_tree_native_owner?(to_s_lookup_start(value), 'to_s', klass)
    rescue StandardError
      false
    end

    def native_scalar_result(receiver, method, heap: nil)
      return receiver unless method == 'to_s' && receiver['unknowns'].empty? && !receiver['values'].empty?
      results = receiver['values'].map do |value|
        case value['class']
        when 'String'
          value if value['kind'] == 'string'
        when 'Integer'
          next unless immediate_integer_fact?(value)
          result = {'class' => 'String', 'kind' => 'string', 'fresh_string' => true}
          integer = value['integer_literal']
          # The immediate representation is signed 61-bit; only materialize a
          # literal when the known value is inside that runtime domain.
          result['literal'] = integer.to_s if integer.is_a?(Integer) && integer >= -(1 << 60) && integer < (1 << 60)
          result
        when 'NilClass', 'TrueClass', 'FalseClass'
          {'class' => 'String', 'kind' => 'string'} if value['kind'] == 'instance'
        when 'Array', 'Hash'
          {'class' => 'String', 'kind' => 'string'} if host_codec_tree_pristine?(value, heap)
        end
      end.compact
      results.empty? ? receiver : known(results)
    end

    # Common dispatch proof for Array native arms. Older snapshots may omit
    # NATIVE_DEFINITION_METHODS from class metadata; in that case the
    # fixed source catalog above is accepted only when normalized lookup shows
    # no saved method, alias, undef, removal, prepend winner, or AOT barrier.
    def native_array_read_selected?(receiver, selector, world)
      return false unless NATIVE_ARRAY_METHODS.include?(selector) &&
        receiver.is_a?(Hash) && world.is_a?(Hash) && receiver['unknowns'] == [] && world['unknowns'] == [] &&
        world['values'].is_a?(Array) && !world['values'].empty? &&
        receiver['values'].is_a?(Array) && !receiver['values'].empty?
      array_metadata = @classes['Array']
      return false unless array_metadata.is_a?(Hash) && array_metadata['builtin'] == true &&
        array_metadata['module'] != true && array_metadata['reopened'] != true && !array_metadata.key?('native_base')

      receiver['values'].all? do |value|
        next false unless value.is_a?(Hash) && value['kind'] == 'array' &&
          value['class'].is_a?(String) && value['class_upper_bound'] != true && @classes.key?(value['class'])
        if value.key?('object_id')
          next false unless value['object_id'].is_a?(Integer)
          object = @objects[value['object_id']]
          next false unless object && !@duplicate_object_ids.include?(value['object_id']) &&
            object['id'] == value['object_id'] && object['kind'] == 'Array' && object['class'] == value['class']
          next false if Array(object['singleton_methods']).any? || Array(object['singleton_prepend']).any?
        else
          next false unless value['fresh_instance'] == true || value['allocation_id'].is_a?(String)
        end
        next false if value.key?('allocation_id') && !value['allocation_id'].is_a?(String)

        ancestry, error = validated_lookup_ancestry(value['class'])
        next false if error || ancestry.empty? || !ancestry.include?('Array')
        next false if ancestry.any? do |owner|
          row = @classes[owner]
          # Included builtin modules (for example Enumerable and Kernel) are
          # ordinary parts of Array's ancestry. Their selector presence is
          # checked by normalized lookup below; module-ness alone is not a
          # lookup barrier.
          !row || row['reopened'] == true || row.key?('native_base') ||
            Array(row['removed_native_methods']).include?(selector)
        end

        lookup_owners = ancestry.dup
        object = value['object_id'].is_a?(Integer) && @objects[value['object_id']]
        lookup_start = value['class']
        if object && object['singleton_class']
          singleton_ancestry, singleton_error = validated_lookup_ancestry(object['singleton_class'])
          next false if singleton_error
          lookup_owners.concat(singleton_ancestry)
          lookup_start = object['singleton_class']
        end
        selected_owner = lookup_selected(lookup_start, selector, [])
        if selected_owner
          next false unless selected_owner == ['Array', :native]
        else
          # The snapshot omitted the native definition list. Require exact
          # receiver lookup to be completely clear before using the fixed
          # built-in Array method catalog as the native-owner proof.
          next false unless lookup_receiver(value, selector) == []
        end
        next false unless public_dispatch_entry?('Array', selector)

        lookup_owners.uniq.none? do |owner|
          key = owner + '#' + selector
          @snapshot.fetch('method_closures', {}).key?(key) ||
            @snapshot.fetch('aot_lookup_methods', {}).key?(key) ||
            @snapshot.fetch('method_native_aliases', {}).key?(key)
        end
      end
    rescue StandardError
      false
    end

    def native_array_size_selected?(receiver, method, world, argc:)
      return false unless %w[size length].include?(method) && argc == 0
      native_array_read_selected?(receiver, method, world)
    rescue StandardError
      false
    end

    def native_array_size_result(receiver, method, heap)
      heap_known = heap.is_a?(Hash) && heap['unknown'] == false
      known(receiver['values'].map do |value|
        identity = heap_identity(value)
        # A mutation such as Array#<< makes old shape rows stale even when a
        # receiver fact still carries the same allocation identity. Preserve
        # only the native NORMAL type when the semantic heap is unknown.
        shape = heap_known && identity && heap.fetch('arrays', {})[identity]
        if shape && !shape['unknown'] && shape['fields'].is_a?(Array)
          {'class' => 'Integer', 'kind' => 'instance', 'integer_literal' => shape['fields'].length,
            'integer_nonnegative' => true, 'immediate_integer' => true}
        elsif shape && shape['length_fact'] && shape['length_fact']['unknowns'].empty?
          shape['length_fact']['values'].first
        else
          fact = {'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true,
            'integer_nonnegative' => true}
          fact['array_length_of'] = identity if heap_known && identity
          fact
        end
      end)
    end

    def native_array_edge_selected?(receiver, method, world, argc:)
      return false unless %w[first last].include?(method) && argc == 0
      native_array_read_selected?(receiver, method, world)
    rescue StandardError
      false
    end

    def native_array_edge_result(receiver, method, heap)
      return unknown('heap', 'Array#first/last cannot read element summaries from an unknown heap') unless heap && !heap['unknown']
      returned = receiver['values'].map do |value|
        identity = heap_identity(value)
        shape = identity && heap.fetch('arrays', {})[identity]
        if shape && !shape['unknown'] && shape['fields'].is_a?(Array)
          slot = method == 'first' ? shape['fields'].first : shape['fields'].last
          slot || known([{'class' => 'NilClass', 'kind' => 'instance'}])
        elsif shape && shape['element_fact_closed'] == true && shape['element_fact']
          query_join(shape['element_fact'], known([{'class' => 'NilClass', 'kind' => 'instance'}]))
        else
          unknown('type', 'Array#first/last has no closed element shape for this receiver')
        end
      end
      returned.reduce { |left, right| query_join(left, right) } || unknown('type', 'Array#first/last receiver union is empty')
    end

    # This ordinary (non-compiler-annotated) Array#[] arm is limited to one
    # already-immediate Integer argument. That excludes the native conversion
    # path for arbitrary objects, where to_int may run guest code or raise.
    # Prove the actual lookup owner, including singleton/prepend/alias/undef
    # barriers, before treating the native operation as a read-only NORMAL.
    def native_array_index_selected?(receiver, argument, world, argc:)
      return false unless argc == 1 && receiver.is_a?(Hash) && argument.is_a?(Hash) && world.is_a?(Hash)
      return false unless argument['unknowns'] == [] && argument['values'].is_a?(Array) && !argument['values'].empty?
      return false unless argument['values'].all? { |value| query_immediate_integer_fact?(value) }
      native_array_read_selected?(receiver, '[]', world)
    rescue StandardError
      false
    end

    # Array#<< has a bounded normal projection: after exact native lookup and
    # correct arity, vm_array_change returns the receiver. Its storage mutation
    # and frozen/allocation failure remain separate open effects at the call.
    def native_array_append_selected?(receiver, world, argc:)
      return false unless argc == 1 && @snapshot['builtin_semantics'] == 'sealed-core-v1'
      return false unless world.is_a?(Hash) && world['unknowns'] == [] &&
        world['values'] == [{'world' => 'snapshot'}]
      native_array_read_selected?(receiver, '<<', world)
    rescue StandardError
      false
    end

    def query_immediate_integer_fact?(value)
      return false unless value.is_a?(Hash) && immediate_integer_fact?(value)
      literal = value['integer_literal']
      return false if value.key?('integer_literal') && !literal.is_a?(Integer)
      if literal.is_a?(Integer)
        literal.between?(-(1 << 60), (1 << 60) - 1) &&
          (!value.key?('immediate_integer') || value['immediate_integer'] == true)
      else
        # Without a literal the explicit fact must establish an immediate and
        # cannot be contradicted by heap/object identity or allocation data.
        value['immediate_integer'] == true && !value['object_id'] && !value['allocation_id'] &&
          value['fresh_instance'] != true
      end
    end

    def native_array_index_result(receiver, argument, heap)
      unless heap.is_a?(Hash) && heap['unknown'] != true && receiver['values'].is_a?(Array) &&
          argument['values'].is_a?(Array)
        return unknown('type', 'Array#[] result has no closed heap/index fact')
      end

      nil_fact = known([{'class' => 'NilClass', 'kind' => 'instance'}])
      results = receiver['values'].flat_map do |value|
        identity = heap_identity(value)
        shape = identity && heap.fetch('arrays', {})[identity]
        argument['values'].map do |index_value|
          index = index_value['integer_literal']
          if shape && shape['unknown'] != true && shape['fields'].is_a?(Array)
            if index.is_a?(Integer)
              normalized = index.negative? ? shape['fields'].length + index : index
              normalized >= 0 && normalized < shape['fields'].length ? shape['fields'][normalized] : nil_fact
            else
              slots = shape['fields'] + [nil_fact]
              slots.reduce { |left, right| query_join(left, right) } || nil_fact
            end
          elsif shape && shape['element_fact_closed'] == true && shape['element_fact'].is_a?(Hash) &&
              shape['element_fact']['unknowns'] == [] && !shape['element_fact']['values'].empty?
            query_join(shape['element_fact'], nil_fact)
          else
            unknown('type', 'Array#[] result element shape is not closed for this receiver')
          end
        end
      end
      results.reduce { |left, right| query_join(left, right) } || unknown('type', 'Array#[] receiver/index union is empty')
    end

    def native_string_to_s_selected?(value)
      return false unless value['class'] == 'String' && value['kind'] == 'string' && value['class_upper_bound'] != true
      return false unless value['codec_primitive'] == true || value['fresh_string'] == true || value['object_id'].is_a?(Integer)
      object = value['object_id'].is_a?(Integer) && @objects[value['object_id']]
      return false if value['object_id'] && (!object || object['kind'] != 'String' || object['class'] != 'String' || object['singleton_class'])
      return false unless @classes.dig('String', 'builtin') == true
      selected_native_owner(value, 'to_s', 'String') && public_dispatch_entry?('String', 'to_s')
    end

    def strcat_result(record, left, right, heap, world, id, ins, depth, chain)
      return nil unless world['unknowns'].empty? && left['unknowns'].empty? && right['unknowns'].empty?
      return nil unless left['values'].one? && right['values'].one?
      left_value = exact_strcat_string(left['values'].first)
      raw_right = right['values'].first
      raw_right = exact_strcat_string(raw_right) || raw_right
      return nil unless left_value
      rhs_fact = known([raw_right])
      rhs_target = nil
      if native_scalar_selected?(rhs_fact, 'to_s', world, argc: 0)
        converted_fact = native_scalar_result(rhs_fact, 'to_s')
        proof = "selected exact native #{raw_right['class']}#to_s arm"
        native_operation = "#{raw_right['class']}#to_s (STRCAT RHS conversion)"
        lookup_path = 'STRCAT vm_send(to_s) selected guarded native arm then raw string_concat'
      else
        targets = dispatch(rhs_fact, 'to_s', world)
        return nil if @last_lookup_unknown || targets.length != 1
        key, target_id = targets.first
        return nil unless closed_simple_saved_mapping?(key, target_id, argc: 0, block_send: false)
        rhs_target = key
        child_chain = chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => key}]
        out = invoke(target_id, {0 => rhs_fact, -1 => known([{'class' => 'NilClass', 'kind' => 'instance'}])},
          child_chain, depth + 1, world, heap: heap)
        return nil unless out['closed_normal'] && out['normal_summary']
        converted_fact = out['normal_summary']['value']
        proof = out['normal_summary']['effects']['proof']
        native_operation = "saved #{key} (STRCAT RHS conversion)"
        lookup_path = 'STRCAT vm_send(to_s) exact saved closed-normal body then raw string_concat'
      end
      right_value = converted_fact && converted_fact['values'].one? ? exact_strcat_string(converted_fact['values'].first) : nil
      return nil unless right_value
      left_literal = string_value_literal(left_value, heap, world)
      right_literal = string_value_literal(right_value, heap, world)
      result = {'class' => 'String', 'kind' => 'string', 'fresh_string' => true}
      result['literal'] = left_literal + right_literal if left_literal && right_literal
      result_fact = known([result])
      {'value' => result_fact, 'target' => rhs_target, 'native_operation' => native_operation,
        'lookup_path' => lookup_path,
        'outcome_summary' => closed_normal_summary(result_fact, world, heap,
          "#{proof}; runtime string_concat allocates/copies a fresh String and preserves input heap/world")}
    end

    def exact_strcat_string(value)
      return nil unless value.is_a?(Hash) && value['class'] == 'String' && value['class_upper_bound'] != true
      return nil unless %w[instance string].include?(value['kind'])
      return nil if value['kind'] == 'instance' && !value['literal'].is_a?(String)
      value['kind'] == 'instance' ? value.merge('kind' => 'string', 'codec_primitive' => true) : value
    end

    def string_value_literal(value, heap, world)
      return nil unless heap && !heap['unknown'] && world && world['unknowns'].empty?
      return value['literal'] if value['literal'].is_a?(String)
      saved_string_key_literal(value, heap, world)
    end

    # EQ lowers through the ordinary `==` dispatch. Model only immediate
    # Symbol literals when the actual full-direct lookup selects Symbol#==.
    def native_symbol_equal(left, right, world)
      return nil unless world['unknowns'].empty? && left['unknowns'].empty? && right['unknowns'].empty?
      return nil unless left['values'].one? && right['values'].one?
      lhs = left['values'].first
      rhs = right['values'].first
      return nil unless [lhs, rhs].all? { |value| value['class'] == 'Symbol' && value['kind'] == 'instance' && value['literal'].is_a?(String) }
      return nil unless symbol_equality_selected?
      known([{'class' => lhs['literal'] == rhs['literal'] ? 'TrueClass' : 'FalseClass', 'kind' => 'instance'}])
    end

    # EQ dispatches through the receiver's ordinary == lookup. Close only
    # exact UTF-8 literals emitted by STRING, with the sealed String native
    # barrier selected; other String representations retain the usual open
    # EQ outcome and effect handling.
    def native_utf8_string_equal(left, right, world, heap)
      return nil unless world.is_a?(Hash) && Array(world['unknowns']).empty? &&
        Array(world['values']).one? && world['values'].first == {'world' => 'snapshot'} &&
        heap.is_a?(Hash) && heap['unknown'] != true &&
        left.is_a?(Hash) && right.is_a?(Hash) &&
        Array(left['unknowns']).empty? && Array(right['unknowns']).empty? &&
        Array(left['values']).one? && Array(right['values']).one?
      lhs = left['values'].first
      rhs = right['values'].first
      literals = [lhs, rhs]
      return nil unless literals.all? do |value|
        value.is_a?(Hash) && value['class'] == 'String' && value['kind'] == 'instance' &&
          value['class_upper_bound'] != true && value['mrbc_string_literal'] == true &&
          value['string_mode'] == 'utf8' && value['literal'].is_a?(String) &&
          value['literal'].dup.force_encoding(Encoding::UTF_8).valid_encoding? &&
          !%w[object_id allocation_id fresh_instance].any? { |name| value.key?(name) }
      end
      return nil unless sealed_string_equality_selected?(lhs)
      # String mutators have no closed writable summary in this query. Opaque
      # calls therefore make the heap unknown; supported String primitives
      # are read-only. Read both byte facts through the same known-heap gate
      # used by other String operations so a stale literal cannot pass across
      # an unmodeled write.
      left_literal = string_value_literal(lhs, heap, world)
      right_literal = string_value_literal(rhs, heap, world)
      return nil unless left_literal.is_a?(String) && right_literal.is_a?(String)
      equal = left_literal.b == right_literal.b
      known([{'class' => equal ? 'TrueClass' : 'FalseClass', 'kind' => 'instance'}])
    rescue StandardError
      nil
    end

    def sealed_string_equality_selected?(value)
      selector = '=='
      return false unless @snapshot['builtin_semantics'] == 'sealed-core-v1' &&
        NativeEquality::OWNERS.fetch(selector, []).include?('String')
      metadata = @classes['String']
      return false unless metadata.is_a?(Hash) && metadata['builtin'] == true &&
        metadata['reopened'] != true && metadata['module'] != true && !metadata.key?('native_base') &&
        Array(metadata['prepends']).empty?
      return false unless value.is_a?(Hash) && value['class'] == 'String' &&
        value['kind'] == 'instance' && value['class_upper_bound'] != true &&
        value['mrbc_string_literal'] == true && value['string_mode'] == 'utf8' &&
        value['literal'].is_a?(String)
      ancestry, error = validated_lookup_ancestry('String')
      return false if error || ancestry.empty? || ancestry.first != 'String'
      # vm_object_lookup's String native barrier runs at the String owner,
      # before included modules and parents. The generic snapshot lookup may
      # still find Comparable#==; accept only such lower-priority ancestors.
      lookup = lookup_receiver(value, selector)
      return false unless lookup.is_a?(Array) && lookup.all? do |key|
        next false unless key.is_a?(String)
        owner, name = key.split('#', 2)
        position = ancestry.index(owner)
        name == selector && position && position > ancestry.index('String')
      end
      key = "String##{selector}"
      return false unless public_dispatch_entry?('String', selector)
      return false if @methods.key?(key) || @core_methods.key?(key) ||
        @snapshot.fetch('method_closures', {}).key?(key) ||
        @snapshot.fetch('aot_lookup_methods', @methods).key?(key) ||
        @snapshot.fetch('method_native_aliases', {}).key?(key) ||
        Array(metadata['undefined_methods']).include?(selector) ||
        Array(metadata['removed_native_methods']).include?(selector)
      true
    rescue StandardError
      false
    end

    def native_integer_equal(left, right, world)
      native_integer_comparison('==', left, right, world)
    end

    def native_integer_arithmetic_selected?(receiver, selector, world)
      return false unless %w[+ -].include?(selector) && world['unknowns'].empty?
      return false unless receiver['unknowns'].empty? && receiver['values'].one?
      value = receiver['values'].first
      return false unless immediate_integer_fact?(value)
      return false unless @classes.dig('Integer', 'builtin') == true
      return false unless lookup_receiver(value, selector) == []
      ancestors, error = validated_lookup_ancestry('Integer')
      return false if error || ancestors.empty?
      return false unless ancestors.all? { |owner| public_dispatch_entry?(owner, selector) }
      # Integer's direct native arm is selected after prepends/local saved
      # methods and before included Comparable methods. Refuse any earlier
      # snapshot mapping or mutation marker along the validated ancestry.
      ancestors.each do |owner|
        row = @classes[owner] || {}
        return false unless Array(row['prepends']).empty?
        key = "#{owner}##{selector}"
        return false if @methods.key?(key) || @snapshot.fetch('method_closures', {}).key?(key)
        return false if @snapshot.fetch('method_native_aliases', {}).key?(key)
        return false if @snapshot.fetch('aot_lookup_methods', @methods).key?(key)
        return false if Array(row['undefined_methods']).include?(selector) || Array(row['removed_native_methods']).include?(selector)
      end
      true
    end

    # ADD/SUB's direct Integer arm accepts only tagged int61 operands, and the
    # saved lookup/barrier checks are the same ones used for Integer#+/-. The
    # scalar parity runtime tags the i64 result back to int61, so literal
    # results wrap instead of losing the NORMAL arm at signed overflow.
    def native_integer_binary_arithmetic_result(left, right, selector, world)
      return nil unless %w[+ -].include?(selector) && world.is_a?(Hash) && Array(world['unknowns']).empty?
      return nil unless left.is_a?(Hash) && right.is_a?(Hash) &&
        Array(left['unknowns']).empty? && Array(right['unknowns']).empty? &&
        !Array(left['values']).empty? && !Array(right['values']).empty?
      pairs = left['values'].product(right['values'])
      return nil if pairs.empty? || pairs.length > MAX_OUTCOME_VALUES
      return nil unless pairs.all? do |lhs, rhs|
        immediate_integer_fact?(lhs) && immediate_integer_fact?(rhs) &&
          native_integer_arithmetic_selected?(known([lhs]), selector, world)
      end

      all_finite = pairs.all? do |lhs, rhs|
        lhs['integer_literal'].is_a?(Integer) && rhs['integer_literal'].is_a?(Integer)
      end
      result_values = if all_finite
        pairs.map do |lhs, rhs|
          left_literal = lhs['integer_literal']; right_literal = rhs['integer_literal']
          literal = selector == '+' ? left_literal + right_literal : left_literal - right_literal
          {'class' => 'Integer', 'kind' => 'instance',
            'immediate_integer' => true, 'integer_literal' => wrap_int61(literal)}
        end
      else
        [{'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true}]
      end
      {'normal_possible' => true, 'value' => known(result_values)}
    rescue StandardError
      nil
    end

    def immediate_integer_fact?(value)
      return false unless value.is_a?(Hash) && value['class'] == 'Integer' && value['kind'] == 'instance' && value['class_upper_bound'] != true
      return false if value['object_id'] || value['allocation_id'] || value['fresh_instance'] == true
      literal = value['integer_literal']
      return literal.between?(-(1 << 60), (1 << 60) - 1) if literal.is_a?(Integer)
      value['immediate_integer'] == true
    end

    def wrap_int61(value)
      modulus = 1 << 61
      ((value + (1 << 60)) % modulus) - (1 << 60)
    end

    def native_integer_comparison(selector, left, right, world)
      return nil unless world['unknowns'].empty? && left['unknowns'].empty? && right['unknowns'].empty?
      return nil unless !left['values'].empty? && !right['values'].empty?
      pairs = left['values'].product(right['values'])
      return nil unless pairs.all? { |lhs, rhs| immediate_integer_fact?(lhs) && immediate_integer_fact?(rhs) }
      return nil unless integer_comparison_selected?(selector)
      truths = pairs.flat_map do |lhs, rhs|
        if lhs['integer_literal'].is_a?(Integer) && rhs['integer_literal'].is_a?(Integer)
          [case selector
           when '==' then lhs['integer_literal'] == rhs['integer_literal']
           when '<' then lhs['integer_literal'] < rhs['integer_literal']
           when '<=' then lhs['integer_literal'] <= rhs['integer_literal']
           when '>' then lhs['integer_literal'] > rhs['integer_literal']
           when '>=' then lhs['integer_literal'] >= rhs['integer_literal']
           else return nil
           end]
        else
          [true, false]
        end
      end.uniq
      boolean_fact(truths)
    end

    def integer_equality_selected? = integer_comparison_selected?('==')

    def integer_comparison_selected?(selector)
      return false unless %w[== < <= > >=].include?(selector)
      return false unless @classes.dig('Integer', 'builtin') == true
      row = @classes['Integer']
      # vm_object_lookup_own checks the Integer native barrier after Integer's
      # saved local methods and before included Comparable methods. A prepend
      # still runs earlier, so only those earlier paths invalidate the fact.
      key = "Integer##{selector}"
      return false unless row && Array(row['prepends']).empty?
      return false unless public_dispatch_entry?('Integer', selector)
      return false if @methods.key?(key) || @snapshot.fetch('method_closures', {}).key?(key)
      return false if Array(row['undefined_methods']).include?(selector) || Array(row['removed_native_methods']).include?(selector)
      return false if @snapshot.fetch('method_native_aliases', {}).key?(key)
      return false if @snapshot.fetch('aot_lookup_methods', @methods).key?(key)
      true
    end

    # CORESELF/CORECALL annotations are compiler-generated operations. The
    # full-direct runtime routes these exact operations through core_internal_send
    # with vm_object_native_only set, validates the String kind/arity, and calls
    # the read-only String storage helper. This does not authorize a user SEND
    # that merely spells one of the internal selectors.
    def core_operation_normal_projection_selected?(record, ins, receiver, argc:)
      operation = ins['core_operation']
      catalog = operation.is_a?(String) && CoreOperations::CATALOG[operation]
      return false unless CORE_OPERATION_NORMAL_TYPES.key?(operation) && catalog.is_a?(Array)
      return false unless catalog[2] == argc && array_cfg_core_operation_valid?(record, ins)
      return false unless receiver.is_a?(Hash) && receiver['unknowns'].empty? && receiver['values'].any?
      return false unless receiver['values'].all? do |value|
        value.is_a?(Hash) && value['class'].is_a?(String) && value['class_upper_bound'] != true &&
          value['kind'].is_a?(String)
      end

      case catalog[0]
      when 'String'
        return false unless @classes.dig('String', 'builtin') == true
        receiver['values'].all? { |value| !proven_core_string_value(value).nil? }
      when 'Array'
        receiver['values'].all? do |value|
          value['kind'] == 'array' && constant_ancestors(value['class']).include?('Array')
        end
      when 'Hash'
        receiver['values'].all? do |value|
          value['kind'] == 'hash' && constant_ancestors(value['class']).include?('Hash')
        end
      when 'Range'
        receiver['values'].all? do |value|
          %w[range instance].include?(value['kind']) && constant_ancestors(value['class']).include?('Range')
        end
      when 'Mutex'
        receiver['values'].all? do |value|
          %w[mutex instance].include?(value['kind']) && constant_ancestors(value['class']).include?('Mutex')
        end
      when 'Object'
        true
      else
        false
      end
    rescue StandardError
      false
    end

    def core_operation_normal_projection(operation, receiver, arguments, in_bounds: false)
      projection = case CORE_OPERATION_NORMAL_TYPES.fetch(operation)
      when :any
        unknown('type', "NORMAL value of #{operation} has no narrower upper bound")
      when :boolean
        operation == '__core_nil' ? core_nil_boolean_projection(receiver) : boolean_fact([true, false])
      when :integer, :nonnegative_integer
        fact = {'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true}
        fact['integer_nonnegative'] = true if CORE_OPERATION_NORMAL_TYPES.fetch(operation) == :nonnegative_integer
        known([fact])
      when :float
        known([{'class' => 'Float', 'kind' => 'instance'}])
      when :string
        known([{'class' => 'String', 'kind' => 'string'}])
      when :string_or_nil
        known([{'class' => 'String', 'kind' => 'string'}, {'class' => 'NilClass', 'kind' => 'instance'}])
      when :integer_or_nil
        in_bounds && operation == '__core_string_byte' ?
          known([{'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true}]) :
          known([{'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true},
            {'class' => 'NilClass', 'kind' => 'instance'}])
      when :symbol
        known([{'class' => 'Symbol', 'kind' => 'instance'}])
      when :nil
        known([{'class' => 'NilClass', 'kind' => 'instance'}])
      when :array
        known([{'class' => 'Array', 'kind' => 'array'}])
      when :array_symbol
        known([{'class' => 'Array', 'kind' => 'array', 'array_element_upper_bound' => 'Symbol'}])
      when :array_string
        known([{'class' => 'Array', 'kind' => 'array', 'array_element_upper_bound' => 'String'}])
      when :array_integer
        known([{'class' => 'Array', 'kind' => 'array', 'array_element_upper_bound' => 'Integer',
          'array_length_literal' => 2}])
      when :array_succ_info
        known([{'class' => 'Array', 'kind' => 'array',
          'array_element_upper_bound' => 'Boolean|Integer|NilClass', 'array_length_literal' => 3}])
      when :self
        receiver
      when :arg1
        arguments.fetch(1) { unknown('type', "NORMAL result argument of #{operation} is missing") }
      else
        unknown('type', "NORMAL projection for #{operation} is unsupported")
      end
      if CORE_OPERATION_NORMAL_FRESH.include?(operation) && projection.is_a?(Hash) &&
          projection['values'].is_a?(Array)
        projection = {'values' => projection['values'].map do |value|
          next value unless value.is_a?(Hash)
          case value['class']
          when 'Array'
            value.merge('fresh_instance' => true)
          when 'String'
            value.merge('fresh_string' => true)
          else
            value
          end
        end, 'unknowns' => Array(projection['unknowns'])}
      end
      projection
    rescue StandardError => error
      unknown('type', "NORMAL projection for #{operation} failed closed: #{error.class}")
    end

    # The compiler-owned __core_nil operation is an exact tag predicate. When
    # its mixed Nil/non-Nil result is branched on immediately, refine only
    # registers that were proven must-alias copies of the predicate receiver
    # before the call. Fact equality alone cannot establish that relation.
    def core_nil_predicate_partition(record, ins, receiver, returned, flow, regs_before, destination:)
      return returned unless returned.is_a?(Hash) && returned['unknowns'] == [] &&
        receiver.is_a?(Hash) && receiver['unknowns'] == [] &&
        receiver['values'].is_a?(Array) && !receiver['values'].empty? &&
        returned['values'].map { |value| value['class'] }.uniq.sort == %w[FalseClass TrueClass]
      statuses = receiver.fetch('values').map { |value| core_nil_tag_status(value) }
      return returned if statuses.any? { |status| status == :unknown }
      instructions = record.fetch('instructions', [])
      index = instructions.index { |candidate| candidate['pc'] == ins['pc'] }
      branch = index && instructions[index + 1]
      return returned unless branch && %w[JMPIF JMPNOT].include?(branch['op']) &&
        Array(branch['args']).first == destination

      receiver_register = ins['op'].start_with?('SSEND') ? 0 : Array(ins['args']).first
      return returned unless receiver_register.is_a?(Integer) && receiver_register >= 0
      receiver_fact_key = fact_key(receiver)
      source_registers = query_flow_alias_group(flow, receiver_register).reject { |slot| slot == destination }.select do |slot|
        query_flow_same_value?(flow, receiver_register, slot) &&
          regs_before[slot].is_a?(Hash) && fact_key(regs_before[slot]) == receiver_fact_key
      end
      return returned if source_registers.empty?

      true_values = receiver.fetch('values').zip(statuses).filter_map { |value, status| value if status == :nil }
      false_values = receiver.fetch('values').zip(statuses).filter_map { |value, status| value if status == :nonnull }
      return returned if true_values.empty? || false_values.empty?
      returned.merge('predicate_partition' => {'source_registers' => source_registers,
        'true_values' => true_values, 'false_values' => false_values})
    rescue StandardError
      returned
    end

    def core_nil_boolean_projection(receiver)
      return boolean_fact([true, false]) unless receiver.is_a?(Hash) && receiver['unknowns'] == [] &&
        receiver['values'].is_a?(Array) && !receiver['values'].empty?
      values = receiver.fetch('values').flat_map do |value|
        case core_nil_tag_status(value)
        when :nil then [true]
        when :nonnull then [false]
        else [true, false]
        end
      end
      boolean_fact(values.uniq)
    rescue StandardError
      boolean_fact([true, false])
    end

    # Only accept facts whose physical representation proves either the nil
    # zero tag or a non-nil tag. A class name alone cannot override malformed
    # identity/kind metadata, nominal upper bounds, or allocated NilClass rows.
    def core_nil_tag_status(value)
      return :unknown unless value.is_a?(Hash) && value['class'].is_a?(String) &&
        value['class_upper_bound'] != true
      identity_keys = %w[object_id allocation_id]
      case value['class']
      when 'NilClass'
        return :unknown unless value['kind'] == 'instance' &&
          identity_keys.none? { |key| value.key?(key) && !value[key].nil? } &&
          value['fresh_instance'] != true && value['fresh_string'] != true &&
          (!value.key?('host_json_codec_class') || value['host_json_codec_class'] == 'NilClass')
        :nil
      when 'Integer'
        immediate_integer_fact?(value) ? :nonnull : :unknown
      when 'TrueClass', 'FalseClass', 'Symbol'
        return :unknown unless value['kind'] == 'instance' &&
          identity_keys.none? { |key| value.key?(key) && !value[key].nil? } &&
          value['fresh_instance'] != true && value['fresh_string'] != true
        :nonnull
      when 'String'
        if value['kind'] == 'string'
          return :unknown unless value['fresh_instance'] != true
          return :unknown unless core_nil_pointer_identity_valid?(value, 'String')
          :nonnull
        elsif core_nil_exact_string_literal_nonnull?(value)
          :nonnull
        else
          :unknown
        end
      when 'Array'
        return :unknown unless value['kind'] == 'array' && value['fresh_string'] != true
        return :unknown unless core_nil_pointer_identity_valid?(value, 'Array')
        :nonnull
      when 'Hash'
        return :unknown unless value['kind'] == 'hash' && value['fresh_string'] != true
        return :unknown unless core_nil_pointer_identity_valid?(value, 'Hash')
        :nonnull
      else
        core_nil_snapshot_instance_nonnull?(value) ? :nonnull : :unknown
      end
    rescue StandardError
      :unknown
    end

    # The compiler's validated STRING pool path creates a String object and
    # records its exact UTF-8 literal. Its raw VM value is therefore a
    # nonzero object pointer even though this fact has no snapshot object row.
    # Keep this proof limited to that opcode-derived shape; identity-bearing,
    # nominal, fresh, or otherwise widened facts need the separate evidence
    # paths above and cannot borrow the literal's tag guarantee.
    def core_nil_exact_string_literal_nonnull?(value)
      value.is_a?(Hash) && value['class'] == 'String' && value['kind'] == 'instance' &&
        value['class_upper_bound'] != true && value['mrbc_string_literal'] == true &&
        value['string_mode'] == 'utf8' && value['literal'].is_a?(String) &&
        value['literal'].dup.force_encoding(Encoding::UTF_8).valid_encoding? &&
        %w[object_id allocation_id].none? { |key| value.key?(key) } &&
        value['fresh_instance'] != true && value['fresh_string'] != true &&
        (!value.key?('unknown') || value['unknown'] == false) &&
        (!value.key?('unknowns') || value['unknowns'] == [])
    rescue StandardError
      false
    end

    # Full-direct Object#nil? checks the raw value with i64.eqz. Exact saved
    # heap Instances have pointer values; a positive unique snapshot object id
    # whose row agrees on id/kind/class proves a nonzero pointer without a
    # class-specific assumption. Fresh abstract allocations have no such row.
    def core_nil_snapshot_instance_nonnull?(value)
      return false unless value.is_a?(Hash) && value['class'].is_a?(String) &&
        value['class'] != 'NilClass' && value['class_upper_bound'] != true &&
        value['kind'] == 'instance' && value['fresh_instance'] != true &&
        value['fresh_string'] != true && !value.key?('allocation_id') &&
        (!value.key?('unknown') || value['unknown'] == false) &&
        (!value.key?('unknowns') || value['unknowns'] == [])
      klass = value['class']
      metadata = @classes[klass]
      return false unless metadata.is_a?(Hash) && metadata['module'] != true
      object_id = value['object_id']
      return false unless object_id.is_a?(Integer) && object_id.positive? &&
        !@duplicate_object_ids.include?(object_id)
      object = @objects[object_id]
      object.is_a?(Hash) && object['id'] == object_id &&
        object['kind'] == 'Instance' && object['class'] == klass
    rescue StandardError
      false
    end

    def core_nil_pointer_identity_valid?(value, kind)
      allocation = value['allocation_id']
      return false if value.key?('allocation_id') && (!allocation.is_a?(String) || allocation.empty?)
      object_id = value['object_id']
      if value.key?('object_id')
        return false unless object_id.is_a?(Integer) && !@duplicate_object_ids.include?(object_id)
        object = @objects[object_id]
        expected_kind = {'String' => 'String', 'Array' => 'Array', 'Hash' => 'Hash'}.fetch(kind)
        return false unless object.is_a?(Hash) && object['id'] == object_id &&
          object['kind'] == expected_kind && (object['class'].nil? || object['class'] == kind)
      end
      true
    rescue StandardError
      false
    end

    def core_operation_effect_kind(operation)
      catalog = CoreOperations::CATALOG.fetch(operation)
      return :callbacks unless catalog[4].empty?
      return :symbol_registry_write if CORE_OPERATION_SYMBOL_TABLE_WRITES.include?(operation)
      return :world_write if CORE_OPERATION_WORLD_WRITES.include?(operation)
      return :heap_write if CORE_OPERATION_HEAP_WRITES.include?(operation)

      # Several String projections allocate fresh headers/storage. Slice,
      # binary copy, and encode can call vm_string_share, which flips the
      # source's COW bookkeeping bit; Array projections also allocate result
      # containers. The query heap models Ruby-visible fields and containers,
      # not COW bits or allocation identities, so these keep the semantic
      # heap/world snapshot without claiming full storage write-freedom.
      :preserve
    rescue StandardError
      :callbacks
    end

    def record_open_core_operation_raise!(outcomes, record, ins, regs, world, heap,
      states, worklist, pending, reason)
      raise_value = unknown('type', reason)
      routes = @exception_routes.routes(record: record, pc: ins['pc'], family: 'RAISE')
      routed_any = false
      unresolved_routes = routes.select { |route| route['action'] == 'unresolved' }
      unless unresolved_routes.empty?
        unresolved_reason = "IREP #{record['id']} pc #{ins['pc']}: native RAISE routing is unresolved; ensure/catch control effects remain open"
        @query_fallback ||= unresolved_reason
        @unknowns << {'kind' => 'control', 'reason' => unresolved_reason,
          'at' => "IREP #{record['id']} pc #{ins['pc']}"}
        merge_query_outcome!(outcomes, {'family' => 'UNKNOWN', 'reason' => unresolved_reason,
          'value' => unknown('type', unresolved_reason), 'world' => unknown('dispatch_world', unresolved_reason),
          'heap' => heap_unknown(unresolved_reason)}, irep_id: record['id'])
      end
      routes.each do |route|
        next unless %w[rescue ensure].include?(route['action'])
        handler = route['handler']
        handler_index = Array(record['instructions']).index { |instruction| instruction['pc'] == handler['target'] }
        next unless handler_index
        routed = {'status' => 1, 'value' => raise_value, 'target' => nil,
          'handler' => query_handler_identity(record['id'], handler),
          'slot' => query_pending_slot(record, handler['target'], op: 'EXCEPT'), 'origin_pc' => ins['pc']}
        enqueue_query_state(states, worklist, handler_index, regs, world, heap,
          pending_with_event(pending, routed))
        record_query_pending_outcome(record['id'], ins['pc'], routed, world, heap)
        routed_any = true
      end
      unless routed_any
        merge_query_outcome!(outcomes, {'family' => 'RAISE', 'reason' => reason,
          'value' => raise_value, 'world' => world, 'heap' => heap_copy(heap), 'status' => 1},
          irep_id: record['id'])
      end
    rescue StandardError => error
      reason = "IREP #{record['id']} pc #{ins['pc']}: RAISE routing for #{ins['core_operation']} failed closed (#{error.class})"
      @query_fallback ||= reason
      @unknowns << {'kind' => 'control', 'reason' => reason, 'at' => "IREP #{record['id']} pc #{ins['pc']}"}
      merge_query_outcome!(outcomes, {'family' => 'UNKNOWN', 'reason' => reason,
        'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason),
        'heap' => heap_unknown(reason)}, irep_id: record['id'])
      merge_query_outcome!(outcomes, {'family' => 'RAISE', 'reason' => reason,
        'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason),
        'heap' => heap_unknown(reason), 'status' => 1}, irep_id: record['id'])
    end

    def core_string_add_storage_proven?(argument_fact)
      return false unless argument_fact.is_a?(Hash) && Array(argument_fact['unknowns']).empty? &&
        argument_fact['values'].is_a?(Array) && !argument_fact['values'].empty?
      argument_fact['values'].all? do |value|
        next false unless value.is_a?(Hash) && value['class'] == 'String' && value['kind'] == 'string' &&
          value['class_upper_bound'] != true
        if value['object_id']
          object_id = value['object_id']
          object = object_id.is_a?(Integer) && !@duplicate_object_ids.include?(object_id) && @objects[object_id]
          next false unless object.is_a?(Hash) && object['kind'] == 'String' &&
            (object['class'].nil? || object['class'] == 'String')
        end
        if value.key?('host_json_codec_class')
          next false unless value['host_json_codec_class'] == 'String' && host_json_codec_metadata_valid? &&
            host_codec_value_fact?(value)
        end
        if value['host_codec_string_bytes_unknown'] == true
          next false unless value['codec_primitive'] == true
        end
        true
      end
    rescue StandardError
      false
    end

    def core_string_operation_selected?(record, ins, receiver, world, argc:)
      operation = ins['core_operation']
      expected = {
        '__core_string_length' => ['String', '__string_length', 0, 'native', []],
        '__core_string_bytesize' => ['String', '__string_bytesize', 0, 'native', []],
        '__core_string_empty' => ['String', '__string_empty', 0, 'native', []]
      }[operation]
      return false unless expected
      return false unless CoreOperations::CATALOG[operation] == expected
      return false unless %w[SEND0 SEND SSEND0 SSEND].include?(ins['op']) && argc == 0 && world['unknowns'].empty?
      return false unless ins['args'].is_a?(Array) && ins['args'].all? { |value| value.is_a?(Integer) && value >= 0 }
      return false unless array_cfg_core_operation_valid?(record, ins)
      return false unless receiver['unknowns'].empty? && receiver['values'].one?
      value = receiver['values'].first
      return false unless proven_core_string_value(value)
      return false unless @classes.dig('String', 'builtin') == true
      if value['object_id']
        object = @objects[value['object_id']]
        return false unless object && object['kind'] == 'String' && (object['class'].nil? || object['class'] == 'String')
        return false if object['singleton_class'] || Array(object['singleton_methods']).any? || Array(object['singleton_prepend']).any?
      end
      true
    end

    # STRING op facts keep their ordinary `instance` kind for existing
    # receiver/heap analyses. Only an exact fact emitted from the validated
    # MRBC STRING-pool path may be viewed as the compiler's base String here.
    # A nominal String upper bound or arbitrary instance fact never qualifies.
    def proven_core_string_value(value)
      return nil unless value.is_a?(Hash) && value['class'] == 'String' && value['class_upper_bound'] != true
      return value if value['kind'] == 'string'
      return nil unless value['kind'] == 'instance' && value['mrbc_string_literal'] == true && value['literal'].is_a?(String)
      return nil if value['object_id'] || value['allocation_id'] || value['fresh_instance'] == true
      mode = value['string_mode']
      return nil unless mode.nil? || %w[utf8 binary us_ascii].include?(mode)
      return nil if (mode.nil? || mode == 'utf8') && !value['literal'].dup.force_encoding(Encoding::UTF_8).valid_encoding?
      value.merge('kind' => 'string')
    end

    # This compiler-authored edge calls one fixed Host reader. The WAT checks
    # String/Regexp/Integer tags before reading Regexp storage. Storage-type
    # errors are possible only on paths that reach the ivar reads; early empty
    # and limit-one returns remain NORMAL even with invalid storage. Unknown
    # storage keeps both tag possibilities. Reader/encoding/quota failures
    # are caught by GuestHost as RuntimeError. Ruby's native split boundary
    # rejects limits outside signed C-int range before its fast paths. The
    # reader never calls Ruby code and returns [Array<String>, spans-or-nil].
    def core_split_regexp_selected?(record, ins, receiver, arguments, world, heap, argc:)
      return nil unless ins['core_operation'] == '__core_string_split_regexp'
      catalog = CoreOperations::CATALOG[ins['core_operation']]
      return nil unless catalog == ['String', '__string_split_regexp', 2, 'native', []]
      return nil unless %w[SSEND SSEND0].include?(ins['op']) && argc == 2
      return nil unless call_selector(record, ins) == catalog[1]
      return nil unless world.is_a?(Hash) && world['unknowns'] == [] && heap.is_a?(Hash) && heap['unknown'] == false
      return nil unless exact_native_split_match_data_layout?
      return nil unless arguments.is_a?(Array) && arguments.length == 2
      regexp_fact, limit_fact = arguments
      return nil unless limit_fact.is_a?(Hash) && limit_fact['unknowns'] == [] && limit_fact['values'].one? &&
        query_immediate_integer_fact?(limit_fact['values'].first)
      return nil unless receiver['unknowns'].empty? && receiver['values'].one?
      value = receiver['values'].first
      return nil unless value['class'] == 'String' && value['kind'] == 'string' && value['class_upper_bound'] != true
      return nil unless exact_native_class_tag?('String')
      if value['object_id']
        object = @objects[value['object_id']]
        return nil unless object && object['kind'] == 'String' && (object['class'].nil? || object['class'] == 'String')
        return nil if object['singleton_class'] || Array(object['singleton_methods']).any? || Array(object['singleton_prepend']).any?
      end
      return nil unless regexp_fact.is_a?(Hash) && regexp_fact['unknowns'] == [] && regexp_fact['values'].one?
      regexp = regexp_fact['values'].first
      return nil unless regexp.is_a?(Hash) && regexp['class'] == 'Regexp' && regexp['kind'] == 'instance' &&
        regexp['class_upper_bound'] != true && exact_native_split_regexp_class_tag?
      if regexp['object_id']
        object = @objects[regexp['object_id']]
        return nil if @duplicate_object_ids.include?(regexp['object_id'])
        return nil unless object && object['kind'] == 'Instance' && object['class'] == 'Regexp'
        return nil if object['singleton_class'] || Array(object['singleton_methods']).any? || Array(object['singleton_prepend']).any?
      end
      limit_in_range, limit_out_of_range = core_split_limit_range_possibilities(limit_fact['values'].first)
      return nil if limit_out_of_range && !exact_native_exception_tag?('RangeError')
      return {normal: false, type_error: false, runtime_error: false, range_error: true} unless limit_in_range
      return nil unless exact_native_exception_tag?('TypeError') && exact_native_exception_tag?('RuntimeError')
      source_fact = heap_read(heap, regexp_fact, '@source', record['id'], ins['pc'])
      options_fact = heap_read(heap, regexp_fact, '@options', record['id'], ins['pc'])
      source_state = core_split_storage_possibilities(source_fact, :string)
      options_state = core_split_storage_possibilities(options_fact, :integer)
      valid_storage = source_state[:valid] && options_state[:valid]
      invalid_storage = source_state[:invalid] || options_state[:invalid]
      subject_empty, subject_nonempty = core_split_subject_empty_possibilities(value)
      limit_one, limit_not_one = core_split_limit_one_possibilities(limit_fact['values'].first)
      fast_path = subject_empty || (subject_nonempty && limit_one)
      slow_path = subject_nonempty && limit_not_one
      {
        normal: fast_path || (slow_path && valid_storage),
        type_error: slow_path && invalid_storage,
        runtime_error: slow_path && valid_storage,
        range_error: limit_out_of_range
      }
    rescue StandardError
      nil
    end

    def exact_native_class_tag?(name)
      row = @classes[name]
      return false unless row.is_a?(Hash) && row['builtin'] == true && row['module'] != true &&
        row['id'].is_a?(Integer) && row['id'].between?(1, 0xffff_ffff)
      return false unless @classes.select { |_candidate, metadata| metadata.is_a?(Hash) && metadata['id'] == row['id'] }.keys == [name]
      chain = core_split_builtin_class_chain(name)
      chain && chain.include?('Object') && chain.include?('BasicObject')
    end

    # Regexp is a Ruby-defined prelude class in the production snapshot, so
    # the class table does not mark its row `builtin`. The native WAT boundary
    # checks the exact VM class id before reading @source/@options; here we
    # require that same name to resolve to one positive, non-module id.
    def exact_native_split_regexp_class_tag?
      row = @classes['Regexp']
      return false unless row.is_a?(Hash) && row['module'] != true &&
        row['id'].is_a?(Integer) && row['id'].between?(1, 0xffff_ffff)
      @classes.select { |_candidate, metadata| metadata.is_a?(Hash) && metadata['id'] == row['id'] }.keys == ['Regexp']
    rescue StandardError
      false
    end

    # WAT emission constructs a generic MatchData directly and stores the
    # regexp, copied subject, and capture spans through these exact ivar slots.
    # Mirror the class-id/parent/layout preconditions checked by the emitter so
    # the query's NORMAL/RAISE summary cannot stand alone when that boundary
    # would fail to compile.
    def exact_native_split_match_data_layout?
      object = @classes['Object']
      match_data = @classes['MatchData']
      return false unless exact_native_class_descriptor?('Object', object) &&
        exact_native_class_descriptor?('MatchData', match_data)
      return false unless match_data['super'] == object['id']

      slots = []
      objects = @snapshot.fetch('objects', [])
      return false unless objects.is_a?(Array) && objects.all? do |row|
        row.is_a?(Hash) && (row['kind'] != 'Instance' ||
          (row['ivars'].is_a?(Hash) && row['ivars'].keys.all? { |name| name.is_a?(String) }))
      end
      slots.concat(objects.select { |row| row['kind'] == 'Instance' }.flat_map { |row| row['ivars'].keys })
      symbol_table = @snapshot.fetch('symbols', [])
      ireps = @snapshot.fetch('ireps', [])
      return false unless symbol_table.is_a?(Array) && symbol_table.all? { |entry| entry.is_a?(Hash) && entry['name'].is_a?(String) }
      return false unless ireps.is_a?(Array) && ireps.all? do |record|
        record.is_a?(Hash) && record['symbols'].is_a?(Array) && record['symbols'].all? { |name| name.is_a?(String) }
      end
      slots.concat(symbol_table.map { |entry| entry['name'] }.select { |name| name.start_with?('@') })
      slots.concat(ireps.flat_map { |record| record['symbols'].select { |name| name.start_with?('@') } })
      %w[@regexp @string @spans].all? { |name| slots.include?(name) }
    rescue StandardError
      false
    end

    def exact_native_class_descriptor?(name, row)
      return false unless row.is_a?(Hash) && row['module'] != true &&
        row['id'].is_a?(Integer) && row['id'].between?(1, 0xffff_ffff)
      @classes.select { |_candidate, metadata| metadata.is_a?(Hash) && metadata['id'] == row['id'] }.keys == [name]
    end

    def exact_native_exception_tag?(name)
      return false unless exact_native_class_tag?(name)
      chain = core_split_builtin_class_chain(name)
      chain && chain.include?('Exception') && exact_native_class_tag?('Exception')
    end

    def core_split_builtin_class_chain(name)
      chain = []
      seen_ids = []
      cursor = name
      while cursor
        return nil if chain.include?(cursor)
        row = @classes[cursor]
        return nil unless row.is_a?(Hash) && row['builtin'] == true && row['module'] != true &&
          row['id'].is_a?(Integer) && row['id'].between?(1, 0xffff_ffff)
        return nil unless @classes.select { |_candidate, metadata| metadata.is_a?(Hash) && metadata['id'] == row['id'] }.keys == [cursor]
        return nil if seen_ids.include?(row['id'])
        chain << cursor
        seen_ids << row['id']
        parent_id = row['super']
        if parent_id.nil?
          return chain if cursor == 'BasicObject'
          return nil
        end
        parents = @classes.select { |_candidate, metadata| metadata.is_a?(Hash) && metadata['id'] == parent_id }.keys
        return nil unless parents.one?
        cursor = parents.first
      end
      nil
    rescue StandardError
      nil
    end

    def core_split_storage_possibilities(fact, expected)
      return {valid: true, invalid: true} unless fact.is_a?(Hash) && fact['values'].is_a?(Array) &&
        fact['unknowns'].is_a?(Array) && !fact['values'].empty?
      possible = {valid: false, invalid: false}
      fact['values'].each do |value|
        if core_split_storage_value_valid?(value, expected)
          possible[:valid] = true
        elsif core_split_storage_value_invalid?(value, expected)
          possible[:invalid] = true
        else
          possible[:valid] = true
          possible[:invalid] = true
        end
      end
      unless fact['unknowns'].empty?
        possible[:valid] = true
        possible[:invalid] = true
      end
      if !possible[:valid] && !possible[:invalid]
        possible[:valid] = true
        possible[:invalid] = true
      end
      possible
    end

    def core_split_storage_value_valid?(value, expected)
      return false unless value.is_a?(Hash) && value['class_upper_bound'] != true
      case expected
      when :string then !proven_core_string_value(value).nil?
      when :integer then query_immediate_integer_fact?(value)
      else false
      end
    end

    def core_split_storage_value_invalid?(value, expected)
      return false unless value.is_a?(Hash) && value['class'].is_a?(String) &&
        value['class_upper_bound'] != true && @classes.key?(value['class'])
      return false if core_split_storage_value_valid?(value, expected)
      case expected
      when :string
        return false if value['class'] == 'String' || constant_ancestors(value['class']).include?('String')
        return %w[instance array hash class].include?(value['kind']) ||
          %w[Integer NilClass TrueClass FalseClass Symbol].include?(value['class'])
      when :integer
        return false if value['class'] == 'Integer'
        return %w[instance string array hash class].include?(value['kind']) ||
          %w[NilClass TrueClass FalseClass Symbol String Regexp].include?(value['class'])
      end
      false
    end

    def core_split_subject_empty_possibilities(value)
      if value.is_a?(Hash) && value['class'] == 'String' && value['kind'] == 'string' &&
          value['class_upper_bound'] != true && value['literal'].is_a?(String) &&
          !value['object_id'] && !value['allocation_id'] && value['fresh_instance'] != true
        empty = value['literal'].bytesize.zero?
        return [empty, !empty]
      end
      [true, true]
    rescue StandardError
      [true, true]
    end

    def core_split_limit_one_possibilities(value)
      return [true, false] unless value.is_a?(Hash) && query_immediate_integer_fact?(value)
      literal = value['integer_literal']
      return [literal == 1, literal != 1] if literal.is_a?(Integer)
      [true, true]
    end

    def core_split_limit_range_possibilities(value)
      return [true, true] unless value.is_a?(Hash) && query_immediate_integer_fact?(value)
      literal = value['integer_literal']
      return [true, true] unless literal.is_a?(Integer)
      in_range = literal.between?(-2_147_483_648, 2_147_483_647)
      [in_range, !in_range]
    end

    def core_array_operation_selected?(record, ins, receiver, arguments, world, argc:)
      operation = ins['core_operation']
      return false unless %w[__core_array_length __core_array_get].include?(operation)
      catalog = CoreOperations::CATALOG[operation]
      return false unless catalog && catalog[0] == 'Array' && catalog[3] == 'read' && catalog[4].empty?
      return false unless catalog[1] == call_selector(record, ins) && catalog[2] == argc && world['unknowns'].empty?
      return false unless %w[SEND SEND0 SSEND SSEND0].include?(ins['op'])
      return false unless receiver['unknowns'].empty? && receiver['values'].one?
      value = receiver['values'].first
      return false unless value['kind'] == 'array' && value['class'].is_a?(String) && value['class_upper_bound'] != true
      return false unless constant_ancestors(value['class']).include?('Array')
      return false if operation == '__core_array_get' &&
        (!arguments.is_a?(Array) || arguments.length != 1 || arguments.first['unknowns'].any? ||
          !arguments.first['values'].one? || !immediate_integer_fact?(arguments.first['values'].first))
      true
    rescue StandardError
      false
    end

    def core_array_operation_result(operation, receiver, argument, heap, in_bounds: false)
      value = receiver['values'].first
      identity = heap_identity(value)
      summary_key = value['array_summary_id'].is_a?(String) ? "split-summary:#{value['array_summary_id']}" : nil
      heap_known = heap.is_a?(Hash) && heap['unknown'] == false
      shape = if heap_known
        (identity && heap.fetch('arrays', {})[identity]) || (summary_key && heap.fetch('arrays', {})[summary_key])
      end
      if operation == '__core_array_length'
        return known([{'class' => 'Integer', 'kind' => 'instance', 'integer_nonnegative' => true,
          'integer_literal' => shape['fields'].length, 'immediate_integer' => true}]) if shape && !shape['unknown'] && shape['fields'].is_a?(Array)
        return shape['length_fact'] if shape && shape['length_fact']
        if heap_known && value['fresh_instance'] == true && value['array_length_literal'].is_a?(Integer) && value['array_length_literal'] >= 0
          return known([{'class' => 'Integer', 'kind' => 'instance', 'integer_nonnegative' => true,
            'integer_literal' => value['array_length_literal'], 'immediate_integer' => true}])
        end
        return known([{'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true,
          'integer_nonnegative' => true, 'array_length_of' => identity || summary_key}])
      end
      # Unknown heap state can contain a row re-created for a new Array that
      # reuses this summary id, while an older Array alias still carries that
      # same id. The row is therefore not a trustworthy element-type summary.
      # Keep the direct primitive NORMAL/world/heap effects, but do not narrow
      # an in-bounds read from the stale-or-reused row.
      return unknown('type', 'Array#[] cannot trust element summaries from an unknown heap') unless heap_known

      index_value = argument['values'].first
      index = index_value['integer_literal']
      if shape && !shape['unknown'] && shape['fields'].is_a?(Array)
        if index.is_a?(Integer)
          normalized = index.negative? ? shape['fields'].length + index : index
          return normalized >= 0 && normalized < shape['fields'].length ? shape['fields'][normalized] : known([{'class' => 'NilClass', 'kind' => 'instance'}])
        end
        slots = shape['fields'].dup
        slots << known([{'class' => 'NilClass', 'kind' => 'instance'}]) unless in_bounds
        return slots.reduce { |left, right| query_join(left, right) } || known([{'class' => 'NilClass', 'kind' => 'instance'}])
      end
      if shape && shape['element_fact']
        return shape['element_fact'] if in_bounds && shape['element_fact_closed'] == true
        return query_join(shape['element_fact'], known([{'class' => 'NilClass', 'kind' => 'instance'}]))
      end
      if (element_fact = array_projection_element_fact(value))
        length = value['array_length_literal']
        if length.is_a?(Integer) && length >= 0 && index.is_a?(Integer)
          normalized = index.negative? ? length + index : index
          return normalized >= 0 && normalized < length ? element_fact : known([{'class' => 'NilClass', 'kind' => 'instance'}])
        end
        return element_fact if in_bounds
        return query_join(element_fact, known([{'class' => 'NilClass', 'kind' => 'instance'}]))
      end
      unknown('type', 'compiler-annotated Array#[] has no proven element type')
    end

    def core_split_regexp_result(id, ins, chain, heap, block_context: nil, loose_block: false)
      allocation = Digest::SHA256.hexdigest([id, ins['pc'], chain].to_json)[0, 20]
      updated = heap_copy(heap)
      repeated = array_allocation_context_repeats?(id, ins['pc'], chain,
        block_context: block_context, loose_block: loose_block)
      identity = repeated ? "split-summary:#{allocation}" : "allocation:#{allocation}"
      length_fact = known([{'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true,
        'integer_nonnegative' => true, 'array_length_of' => identity}])
      if updated.fetch('arrays', {}).length < MAX_OUTCOME_HEAP_ROWS
        updated['arrays'][identity] = {'unknown' => true,
          'element_fact_closed' => true,
          # GuestHost.put creates a new base String for each Host array string.
          # The `limit == 1` fast path also returns vm_string_char_slice, whose
          # vm_string_share branch allocates a new kind-1 String header. Keep
          # only the no-singleton freshness fact, never per-element identity.
          'element_fact' => known([{'class' => 'String', 'kind' => 'string', 'fresh_string' => true}]),
          'length_fact' => length_fact}
      else
        identity = nil
      end
      value = {'class' => 'Array', 'kind' => 'array', 'fresh_instance' => true,
        'frozen' => false, 'array_shape' => 'dynamic'}
      if identity
        if repeated
          value['array_summary_id'] = allocation
        else
          value['allocation_id'] = allocation
        end
      end
      [known([value]), updated]
    end

    CORE_INTRINSICS = %w[__core_nil __core_type __core_block_given].freeze

    # A normalized compiler annotation is the authority for CORECALL lowering.
    # Validate it against the shared operation catalog and the rewritten
    # selector/arity/opcode; a user SEND that merely spells the same selector
    # has no such annotation and stays on ordinary dispatch.
    def core_intrinsic_annotation(record, ins, selector, argc, block_send)
      operation = ins['core_operation']
      return [nil, nil] unless CORE_INTRINSICS.include?(operation)
      catalog = CoreOperations::CATALOG[operation]
      return [nil, 'compiler intrinsic is absent from the operation catalog'] unless catalog
      expected_selector = catalog[1]
      expected_argc = catalog[2]
      return [nil, 'compiler intrinsic catalog owner is not Object'] unless catalog[0] == 'Object'
      return [nil, 'compiler intrinsic selector disagrees with annotation'] unless selector == expected_selector && call_selector(record, ins) == expected_selector
      return [nil, 'compiler intrinsic arity disagrees with catalog'] unless argc == expected_argc
      return [nil, 'compiler intrinsic block layout is unsupported'] if block_send
      opcode = ins['op']
      expected_opcodes = %w[SEND SEND0 SSEND SSEND0]
      return [nil, 'compiler intrinsic opcode/arity encoding is inconsistent'] unless expected_opcodes.include?(opcode)
      args = ins.fetch('args', [])
      expected_args = opcode.end_with?('0') ? 2 : 3
      return [nil, 'compiler intrinsic instruction operands are malformed'] unless args.length == expected_args && args.all? { |arg| arg.is_a?(Integer) && arg >= 0 }
      [operation, nil]
    end

    def boolean_fact(values)
      classes = values.uniq.map { |truth| {'class' => truth ? 'TrueClass' : 'FalseClass', 'kind' => 'instance'} }
      known(classes)
    end

    def exact_nil_value?(value)
      core_nil_tag_status(value) == :nil
    end

    def core_intrinsic_transfer(operation, receiver, argument, incoming, block_context, world, heap)
      case operation
      when '__core_nil'
        truths = if receiver['unknowns'].empty? && !receiver['values'].empty?
          receiver['values'].flat_map do |value|
            case core_nil_tag_status(value)
            when :nil then [true]
            when :nonnull then [false]
            else [true, false]
            end
          end
        else
          [true, false]
        end
        {'value' => boolean_fact(truths), 'world' => world, 'heap' => heap_copy(heap), 'closed' => true,
          'proof' => 'compiler __core_nil direct native-only nil? tag comparison'}
      when '__core_block_given'
        block = if block_context
          nil
        else
          incoming[-1]
        end
        truths = if block && block['unknowns'].empty? && !block['values'].empty?
          values = block['values']
          if values.all? { |value| exact_nil_value?(value) }
            [false]
          elsif values.none? { |value| exact_nil_value?(value) } && values.all? { |value| value['class_upper_bound'] != true }
            [true]
          else
            [true, false]
          end
        else
          [true, false]
        end
        {'value' => boolean_fact(truths), 'world' => world, 'heap' => heap_copy(heap), 'closed' => true,
          'proof' => 'compiler __core_block_given reads the active lexical frame block pointer'}
      when '__core_type'
        core_type_transfer(receiver, argument, world, heap)
      end
    end

    def core_type_transfer(receiver, argument, world, heap)
      truths = []
      receiver_known = receiver['unknowns'].empty? && !receiver['values'].empty?
      world_known = world['unknowns'].empty?
      ancestry_by_value = {}
      ancestry_complete = receiver_known
      if receiver_known
        receiver['values'].each do |value|
          ancestry, reason = core_type_receiver_ancestry(value)
          if ancestry
            ancestry_by_value[value] = ancestry
          else
            ancestry_complete = false
            @core_type_effect_reason ||= reason
          end
        end
      else
        @core_type_effect_reason = 'receiver fact is open and may include a ClassRef requiring singleton creation'
      end

      has_classref_receiver = receiver['values'].any? { |value| value['kind'] == 'class' }
      effect_safe = ancestry_complete && (!has_classref_receiver || world_known)
      precise_result = ancestry_complete && world_known

      arguments = argument && argument['unknowns'].empty? && argument['values'].one? ? argument['values'] : nil
      valid_class_arguments = arguments && arguments.all? { |klass| core_type_expected_class(klass).first }
      unless valid_class_arguments
        truths.concat([true, false])
        terminal_reason = 'compiler __core_type may raise TypeError because its argument is not a proven physical ClassRef'
      else
        receiver['values'].each do |value|
          ancestry = precise_result && ancestry_by_value[value]
          if ancestry
            arguments.each do |klass|
              if klass['class_upper_bound'] == true
                truths.concat([true, false])
              elsif klass['kind'] != 'class'
                truths << false
              else
                expected, reason = core_type_expected_class(klass)
                if expected
                  truths << ancestry.include?(expected)
                else
                  truths.concat([true, false])
                  effect_safe = false if reason
                  @core_type_effect_reason ||= reason
                end
              end
            end
          else
            truths.concat([true, false])
          end
        end
      end
      if !precise_result
        truths = [true, false]
      end
      truths = [true, false] if truths.empty?
      value = boolean_fact(truths)
      if effect_safe
        {'value' => value, 'world' => world, 'heap' => heap_copy(heap), 'closed' => !terminal_reason,
          'terminal_reason' => terminal_reason,
          'proof' => 'compiler __core_type native vm_is_a with validated receiver dispatch ancestry'}
      else
        reason = @core_type_effect_reason || 'vm_is_a receiver dispatch ancestry is unresolved'
        {'value' => value, 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason), 'closed' => false,
          'terminal_reason' => terminal_reason,
          'proof' => 'compiler __core_type result is Bool, but ClassRef singleton creation/effects are unresolved',
          'reason' => reason}
      end
    ensure
      @core_type_effect_reason = nil
    end

    def core_type_receiver_ancestry(value)
      return [nil, 'receiver upper-bound does not prove the vm_is_a dispatch class'] unless value.is_a?(Hash) && value['class_upper_bound'] != true
      if value['kind'] == 'class'
        object = exact_class_ref_object(value)
        return [nil, 'ClassRef identity/metadata is unresolved for vm_is_a'] unless object
        singleton = @classes.dig(object['name'], 'singleton_class') || object['singleton_class']
        return [nil, 'vm_is_a may create a missing ClassRef singleton metaclass'] unless singleton.is_a?(String)
        ancestry, error = core_type_validated_ancestry(singleton)
        return [nil, "ClassRef singleton ancestry is unresolved: #{error}"] if error
        return [ancestry, nil]
      end
      klass = value['class']
      return [nil, 'receiver class metadata is unresolved for vm_is_a'] unless klass.is_a?(String) && @classes.key?(klass)
      return [nil, 'physical String subclass semantics are not yet admitted by this summary'] if value['kind'] == 'string' && klass != 'String'
      if value['object_id'].is_a?(Integer)
        rows = @snapshot.fetch('objects', []).select { |object| object['id'] == value['object_id'] }
        return [nil, 'receiver identity is missing or duplicated for vm_is_a'] unless rows.length == 1
        object = rows.first
        return [nil, 'receiver row does not match exact vm_is_a class fact'] unless object['kind'] != 'ClassRef' && (object['class'].nil? || object['class'] == klass)
        if object['singleton_class']
          return [nil, 'receiver singleton class metadata is malformed'] unless object['singleton_class'].is_a?(String)
          ancestry, error = core_type_validated_ancestry(object['singleton_class'])
          return [nil, "receiver singleton ancestry is unresolved: #{error}"] if error
          return [ancestry, nil]
        end
      elsif !(value['immediate_integer'] == true || value['codec_primitive'] == true ||
          value['fresh_string'] == true || value['fresh_instance'] == true ||
          (value['literal'].is_a?(String) && %w[String Symbol].include?(klass)))
        return [nil, 'receiver identity is not proven to have no singleton class']
      end
      ancestry, error = core_type_validated_ancestry(klass)
      return [nil, "receiver class ancestry is unresolved: #{error}"] if error
      [ancestry, nil]
    end

    def core_type_validated_ancestry(owner)
      ancestry, error = validated_lookup_ancestry(owner)
      return [nil, error] if error
      rows = ancestry.map { |name| @classes[name] }
      ids = rows.map { |row| row && row['id'] }
      return [nil, 'receiver ancestry has missing or duplicate numeric class IDs'] unless
        ids.all? { |class_id| class_id.is_a?(Integer) } && ids.uniq.length == ids.length
      all_class_id_counts = @classes.values.filter_map { |row| row['id'] if row.is_a?(Hash) && row['id'].is_a?(Integer) }.tally
      return [nil, 'receiver ancestry class ID collides with another snapshot class'] unless ids.all? { |class_id| all_class_id_counts[class_id] == 1 }
      [ancestry, nil]
    end

    def exact_class_ref_object(value)
      return unless value.is_a?(Hash) && value['kind'] == 'class' && value['object_id'].is_a?(Integer)
      rows = @snapshot.fetch('objects', []).select { |object| object['id'] == value['object_id'] }
      return unless rows.length == 1
      object = rows.first
      return unless object['kind'] == 'ClassRef' && object['name'] == value['class'] && @classes.key?(object['name'])
      ids = @classes.select { |_name, row| row['id'] == @classes.dig(object['name'], 'id') }.keys
      return unless ids == [object['name']]
      object
    end

    def core_type_expected_class(value)
      object = exact_class_ref_object(value)
      return [nil, 'is_a? class operand is not an exact saved ClassRef'] unless object
      [object['name'], nil]
    end

    def core_string_operation_result(receiver, operation, heap, world)
      value = receiver['values'].first
      source = core_string_source_bytes(value, heap, world)
      if operation == '__core_string_empty'
        return boolean_fact([source.first.empty?]) if source
        return boolean_fact([true, false])
      end
      integer = {'class' => 'Integer', 'kind' => 'instance', 'immediate_integer' => true}
      if source
        bytes, mode = source
        if operation == '__core_string_bytesize'
          integer['integer_literal'] = bytes.bytesize
        elsif operation == '__core_string_length'
          integer['integer_literal'] = %w[binary us_ascii].include?(mode) ? bytes.bytesize : bytes.force_encoding(Encoding::UTF_8).length
        end
      end
      integer['integer_nonnegative'] = true if %w[__core_string_bytesize __core_string_length].include?(operation)
      known([integer])
    end

    def core_string_source_bytes(value, heap, world)
      return unless heap && !heap['unknown'] && world && world['unknowns'].empty?
      normalized = proven_core_string_value(value)
      return unless normalized
      # GuestHost accepts Uint8Array without an encoding validation step. Its
      # String class fact therefore does not establish UTF-8 bytes.
      return if value['host_codec_string_bytes_unknown'] == true

      if value['mrbc_string_literal'] == true
        mode = value['string_mode'] || 'utf8'
        literal = value['literal']
        return unless literal.is_a?(String)
        bytes = literal.b
        return if mode == 'utf8' && !bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
        return [bytes, mode]
      end

      if value['object_id'].is_a?(Integer)
        rows = @snapshot.fetch('objects', []).select { |object| object['id'] == value['object_id'] }
        return unless rows.length == 1
        object = rows.first
        return unless object['kind'] == 'String' && (object['class'].nil? || object['class'] == 'String')
        return if object['singleton_class'] || Array(object['singleton_methods']).any? || Array(object['singleton_prepend']).any?
        mode = object['string_mode']
        return unless mode.nil? || %w[utf8 binary us_ascii].include?(mode)
        bytes_hex = object['bytes']
        return unless bytes_hex.is_a?(String) && bytes_hex.match?(/\A(?:[0-9a-fA-F]{2})*\z/)
        bytes = [bytes_hex].pack('H*')
        return if (mode.nil? || mode == 'utf8') && !bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
        return [bytes, mode || 'utf8']
      end

      # These values are created by the snapshot STRING opcode, the host codec,
      # or a modeled native constructor. Those runtime paths create UTF-8 strings.
      if value['string_mode'] == 'utf8' || value['codec_primitive'] == true || value['fresh_string'] == true
        literal = value['literal']
        return [literal.b, 'utf8'] if literal.is_a?(String) && literal.valid_encoding?
      end
      nil
    end

    def symbol_equality_selected?
      row = @classes['Symbol']
      return false unless row && row['builtin']
      # vm_object_parity installs an exact Symbol-class native barrier for ==.
      # A prepended, local saved, removed, undefined, or aliased method runs
      # before or instead of that barrier and therefore invalidates the fact.
      return false unless Array(row['prepends']).empty?
      return false if @methods.key?('Symbol#==') || @snapshot.fetch('method_closures', {}).key?('Symbol#==')
      return false if Array(row['undefined_methods']).include?('==') || Array(row['removed_native_methods']).include?('==')
      return false if @snapshot.fetch('method_native_aliases', {}).key?('Symbol#==')
      return false if @snapshot.fetch('aot_lookup_methods', @methods).key?('Symbol#==')
      public_dispatch_entry?('Symbol', '==')
    end

    def class_new(receiver, call_in, id, ins, world, depth, chain, heap: heap_empty)
      klass = receiver['values'].first['class']
      argc = call_in.length - 1
      op = ins['op']
      if !%w[SEND0 SSEND0 SEND SSEND].include?(op) || argc.negative?
        reason = "IREP #{id} pc #{ins['pc']}: Class#new block/argument layout is unsupported"
        @query_fallback ||= reason
        return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
      end
      hash_subclass = constant_ancestors(klass).include?('Hash')
      allocation_contexts = [id] + chain.filter_map { |frame| frame['irep'] }
      allocation_id = if allocation_contexts.any? { |context_irep| irep_has_backedge?(context_irep) }
        nil
      else
        Digest::SHA256.hexdigest([id, ins['pc'], chain].to_json)[0, 20]
      end
      object = {'class' => klass, 'kind' => hash_subclass ? 'hash' : 'instance', 'fresh_instance' => true, 'frozen' => false}
      object['allocation_id'] = allocation_id if allocation_id
      allocation_heap = heap_copy(heap)
      if object['kind'] == 'instance' && allocation_id
        allocation_heap.fetch('fresh_nil_ivars')["allocation:#{allocation_id}"] = true
      end
      targets = lookup(klass, 'initialize')
      if targets == :unknown_lookup
        reason = "IREP #{id} pc #{ins['pc']}: initialize lookup crosses alias/native/undef barrier"
        @query_fallback ||= reason
        return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
      end
      if targets.empty?
        # Only the audited zero-argument native Hash initializer is covered.
        if hash_subclass && argc.zero? && !%w[SENDB SSENDB].include?(op) && native_hash_initialize_safe?(klass)
        return [known([object]), world, allocation_heap]
        end
        reason = "IREP #{id} pc #{ins['pc']}: initialize has no exact saved body or audited native no-op contract"
        @query_fallback ||= reason
        return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
      end
      return [unknown('type', "IREP #{id} pc #{ins['pc']}: ambiguous Hash initializer mapping"), unknown('dispatch_world', 'ambiguous initializer'), heap_unknown('ambiguous initializer')] unless targets.length == 1
      key = targets.first
      target_id = @methods[key]
      init_in = call_in.merge(0 => known([object]))
      # Full-direct replaces the generic initializer vm_exec call with
      # vm_object_exec_method, which sets vm_lexical_class to the actual
      # lookup owner. lexical_owner_for therefore resolves this target mapping.
      init_context = {'irep' => id, 'pc' => ins['pc'], 'target' => key}
      out = invoke(target_id, init_in, chain + [init_context], depth + 1, world, heap: allocation_heap)
      if !out['normal_return_reached'] || out['unknown_terminal_seen'] || out['normal_path_only']
        return [unknown('type', "IREP #{id} pc #{ins['pc']}: initializer normal return is not modeled"), out['world'], out['heap']]
      end
      [known([object]), out['world'], out['heap']]
    end

    def irep_has_backedge?(id)
      record = @records[id]
      return true unless record
      record.fetch('instructions', []).each_with_index.any? do |instruction, index|
        next false unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(instruction['op'])
        successors, error = validated_successors(record, index)
        error || successors.any? { |destination| destination <= index }
      end
    end

    # A fixed Array literal is a unique per-execution object only when its
    # allocation instruction and every callsite in its active chain are
    # outside a cyclic control-flow component. Native/block callbacks and
    # nonlocal control invalidate that conclusion. This is deliberately a
    # fail-closed identity check; repeated sites do not receive a summary token.
    def array_allocation_context_repeats?(id, pc, chain, block_context:, loose_block:)
      return true if block_context || loose_block
      return true unless chain.is_a?(Array) && id.is_a?(Integer) && pc.is_a?(Integer)
      # Native callback cardinality is not represented by a saved CFG edge.
      # A callback may invoke the same otherwise-acyclic method many times.
      return true if chain.any? do |frame|
        next true unless frame.is_a?(Hash)
        target = frame['target'].to_s
        frame['lexical_unknown'] || frame['native_callback_repeated'] || target.start_with?('block:')
      end

      context_ireps = chain.filter_map { |frame| frame.is_a?(Hash) ? frame['irep'] : nil }
      return true unless context_ireps.length == chain.length && context_ireps.all? { |irep| irep.is_a?(Integer) }
      # Recursion can revisit an otherwise acyclic callsite an unbounded number
      # of times. A repeated IREP in the active call chain is therefore open.
      return true unless ([id] + context_ireps).uniq.length == context_ireps.length + 1

      points = [[id, pc]] + chain.map { |frame| [frame['irep'], frame['pc']] }
      points.any? do |irep, point_pc|
        cfg = array_cfg_cycle_info(irep)
        cfg['invalid'] || !point_pc.is_a?(Integer) || !cfg['pc_to_index'].key?(point_pc) ||
          cfg['cyclic_pcs'].include?(point_pc)
      end
    rescue StandardError
      true
    end

    # Build SCCs over validated MRBC successors plus conservative exceptional
    # edges from every protected instruction to each rescue/ensure handler.
    # Invalid branch/catch metadata or unsupported nonlocal control is cached
    # as invalid so callers cannot accidentally infer a unique allocation.
    def array_cfg_cycle_info(id)
      record = @records[id]
      return {'invalid' => true, 'pc_to_index' => {}, 'cyclic_pcs' => Set.new} unless record.is_a?(Hash)
      cache_key = record.object_id
      return @array_cfg_cache[cache_key] if @array_cfg_cache.key?(cache_key)

      instructions = record['instructions']
      unless instructions.is_a?(Array) && !instructions.empty? && instructions.length <= MAX_ARRAY_CFG_NODES
        return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => {}, 'cyclic_pcs' => Set.new}
      end
      pcs = instructions.map { |instruction| instruction['pc'] }
      ilen = record['ilen']
      return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => {}, 'cyclic_pcs' => Set.new} if
        (record.key?('ilen') && (!ilen.is_a?(Integer) || ilen.negative?)) ||
        pcs.any? { |pc| !pc.is_a?(Integer) || pc.negative? } ||
        pcs.each_cons(2).any? { |left, right| right <= left } ||
        (ilen && pcs.any? { |pc| pc >= ilen })
      unless instructions.each_with_index.all? do |instruction, index|
          array_cfg_instruction_metadata_valid?(record, instruction) &&
            array_cfg_branch_metadata_valid?(record, instructions, index, pcs)
        end
        return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => {}, 'cyclic_pcs' => Set.new}
      end
      # STOP and nonlocal upvar depths are unsupported by this CFG proof.
      # RETURN_BLK and BREAK have terminal edges in the shared CFG adapter;
      # actual block execution is rejected by the context guard above, while
      # ordinary method RETURN_BLK remains available to the existing query.
      # JMPUW remains explicit and is validated like the other branch opcodes.
      return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => {}, 'cyclic_pcs' => Set.new} if instructions.any? do |instruction|
        instruction['op'] == 'STOP' ||
          (%w[GETUPVAR SETUPVAR].include?(instruction['op']) && instruction.fetch('args', [])[2] != 0)
      end

      pc_to_index = pcs.each_with_index.to_h
      edges = Array.new(instructions.length) { [] }
      instructions.each_with_index do |_instruction, index|
        successors, error = validated_successors(record, index)
        if error || !successors.is_a?(Array) || successors.any? { |destination| !destination.is_a?(Integer) || !destination.between?(0, instructions.length - 1) }
          return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => pc_to_index, 'cyclic_pcs' => Set.new}
        end
        edges[index].concat(successors)
      end

      handlers = if record.key?('catch_handlers')
        table = record['catch_handlers']
        return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => pc_to_index, 'cyclic_pcs' => Set.new} unless table.is_a?(Array)
        if record.key?('clen') && (!record['clen'].is_a?(Integer) || record['clen'].negative? || record['clen'] != table.length)
          return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => pc_to_index, 'cyclic_pcs' => Set.new}
        end
        table
      elsif record.key?('clen')
        record['clen'].is_a?(Integer) && record['clen'].zero? ? [] : nil
      else
        # Older/synthetic records omit the optional empty table and count.
        []
      end
      unless handlers.is_a?(Array)
        return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => pc_to_index, 'cyclic_pcs' => Set.new}
      end
      if !handlers.empty? && (!ilen.is_a?(Integer) || ilen.zero?)
        return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => pc_to_index, 'cyclic_pcs' => Set.new}
      end
      boundaries = pcs + (ilen ? [ilen] : [])
      handlers.each do |handler|
        unless handler.is_a?(Hash) && handler.keys.sort == %w[begin end target type] && [0, 1].include?(handler['type']) &&
            handler['begin'].is_a?(Integer) && handler['end'].is_a?(Integer) && handler['begin'] < handler['end'] &&
            boundaries.include?(handler['begin']) && boundaries.include?(handler['end']) &&
            handler['begin'] < ilen && handler['end'] <= ilen &&
            handler['target'].is_a?(Integer) && pc_to_index.key?(handler['target'])
          return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => pc_to_index, 'cyclic_pcs' => Set.new}
        end
        target_index = pc_to_index.fetch(handler['target'])
        protected_instructions = instructions.each_index.select do |index|
          instructions[index]['pc'] >= handler['begin'] && instructions[index]['pc'] < handler['end']
        end
        return @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => pc_to_index, 'cyclic_pcs' => Set.new} if protected_instructions.empty?
        protected_instructions.each { |index| edges[index] << target_index }
      end

      components = array_cfg_strongly_connected_components(edges)
      scc_by_index = Array.new(instructions.length)
      components.each_with_index { |component, component_id| component.each { |index| scc_by_index[index] = component_id } }
      cyclic_indices = components.flat_map do |component|
        component.length > 1 || edges[component.first].include?(component.first) ? component : []
      end
      @array_cfg_cache[cache_key] = {'invalid' => false, 'pc_to_index' => pc_to_index,
        'cyclic_pcs' => cyclic_indices.map { |index| pcs[index] }.to_set, 'scc_by_index' => scc_by_index}
    rescue SystemStackError, StandardError
      @array_cfg_cache[cache_key] = {'invalid' => true, 'pc_to_index' => {}, 'cyclic_pcs' => Set.new}
    end

    # The SCC proof consumes instruction shape only. Compiler annotations are
    # accepted only when their catalog/call ABI is structurally exact; their
    # native/effect meaning is deliberately irrelevant here.
    def array_cfg_instruction_metadata_valid?(record, instruction)
      return false unless instruction.is_a?(Hash) && instruction['op'].is_a?(String) &&
        MRBC_CAPTURE_AUDIT_OPCODES.include?(instruction['op']) && instruction['args'].is_a?(Array) &&
        instruction['args'].all? { |value| value.is_a?(Integer) }
      extra_annotations = instruction.keys & %w[core_operation core_fixed]
      return false if extra_annotations.length > 1
      base = instruction.reject { |key, _value| %w[core_operation core_fixed].include?(key) }
      return false unless valid_capture_instruction_metadata?(base)
      return false unless array_cfg_core_operation_valid?(record, instruction) if instruction.key?('core_operation')
      return false unless array_cfg_core_fixed_valid?(record, instruction) if instruction.key?('core_fixed')
      true
    rescue StandardError
      false
    end

    def array_cfg_core_operation_valid?(record, instruction)
      operation = instruction['core_operation']
      catalog = operation.is_a?(String) && CoreOperations::CATALOG[operation]
      return false unless catalog.is_a?(Array) && catalog.length == 5 && catalog[0].is_a?(String) &&
        catalog[1].is_a?(String) && catalog[2].is_a?(Integer) && catalog[3].is_a?(String) &&
        catalog[4].is_a?(Array) && catalog[4].all? { |value| value.is_a?(String) }
      array_cfg_annotated_call_valid?(record, instruction, selector: catalog[1], argc: catalog[2])
    end

    def array_cfg_core_fixed_valid?(record, instruction)
      target = instruction['core_fixed']
      return false unless target.is_a?(Hash) && target.keys.sort == %w[id name owner] &&
        target['owner'].is_a?(String) && target['name'].is_a?(String) && target['id'].is_a?(Integer) &&
        @classes.key?(target['owner']) && @records.key?(target['id']) &&
        @snapshot.fetch('core_fixed_definitions', {})[target['name']] == target
      array_cfg_annotated_call_valid?(record, instruction, selector: target['name'], argc: nil)
    end

    def array_cfg_annotated_call_valid?(record, instruction, selector:, argc:)
      op = instruction['op']
      args = instruction['args']
      return false unless %w[SEND SEND0 SSEND SSEND0].include?(op) && args.all? { |value| value >= 0 } &&
        call_selector(record, instruction) == selector
      call_count = call_argc(op, args)
      return false unless call_count.is_a?(Integer) && call_count.between?(0, 14) && (argc.nil? || call_count == argc)
      nregs = record['nregs']
      base = args[0]
      nregs.is_a?(Integer) && nregs.positive? && base.is_a?(Integer) && base.between?(0, [nregs - 1, 255].min) &&
        base + call_count < nregs && base + call_count <= 255
    end

    def array_cfg_branch_metadata_valid?(record, instructions, index, pcs)
      instruction = instructions[index]
      return true unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(instruction['op'])
      args = instruction['args']
      offset_index = %w[JMP JMPUW].include?(instruction['op']) ? 0 : 1
      raw = args[offset_index]
      return false unless raw.is_a?(Integer) && raw.between?(-32_768, 65_535)
      offset = raw >= 32_768 ? raw - 65_536 : raw
      following_pc = instructions[index + 1]&.fetch('pc', nil) || record['ilen']
      return false unless following_pc.is_a?(Integer)
      target_pc = following_pc + offset
      return false if instruction.key?('aot_jump_target') && instruction['aot_jump_target'] != target_pc
      pcs.include?(target_pc)
    rescue StandardError
      false
    end

    def array_cfg_strongly_connected_components(edges)
      next_index = 0
      indices = Array.new(edges.length)
      lowlinks = Array.new(edges.length)
      stack = []
      on_stack = Array.new(edges.length, false)
      components = []
      visit = nil
      visit = lambda do |node|
        indices[node] = lowlinks[node] = next_index
        next_index += 1
        stack << node
        on_stack[node] = true
        edges[node].uniq.each do |successor|
          if indices[successor].nil?
            visit.call(successor)
            lowlinks[node] = [lowlinks[node], lowlinks[successor]].min
          elsif on_stack[successor]
            lowlinks[node] = [lowlinks[node], indices[successor]].min
          end
        end
        if lowlinks[node] == indices[node]
          component = []
          loop do
            member = stack.pop
            on_stack[member] = false
            component << member
            break if member == node
          end
          components << component
        end
      end
      edges.length.times { |node| visit.call(node) if indices[node].nil? }
      components
    end

    def block_capture_env_key(depth, slot)
      depth.zero? ? slot : "upvar:#{depth}:#{slot}"
    end

    def block_capture_audit(child, parent_record, creation_index, regs, block_context,
      lexical_abi:, lexical_block:, lexical_depth:, incoming:)
      instructions = parent_record.fetch('instructions', [])
      creation_pc = instructions[creation_index]&.fetch('pc', nil)
      audit = {'status' => 'exact', 'creation_irep' => parent_record['id'], 'creation_pc' => creation_pc,
        'root_irep' => child, 'ireps' => [], 'requirements' => [], 'writes' => [],
        'block_pushes' => [], 'capture_sources' => {}, 'captured_env' => {}}
      creation = creation_index.is_a?(Integer) && creation_index >= 0 ? instructions[creation_index] : nil
      creation_args = creation.is_a?(Hash) ? creation['args'] : nil
      creation_error = if !parent_record.is_a?(Hash) ||
          !parent_record['nregs'].is_a?(Integer) || parent_record['nregs'] <= 0 ||
          !parent_record['nlocals'].is_a?(Integer) || parent_record['nlocals'] <= 0 ||
          parent_record['nlocals'] > parent_record['nregs'] || !parent_record.fetch('children', []).is_a?(Array)
        'defining IREP frame/child metadata is malformed'
      elsif !creation.is_a?(Hash) || !%w[BLOCK LAMBDA].include?(creation['op']) ||
          !creation_args.is_a?(Array) || !valid_capture_instruction_metadata?(creation) ||
          !creation_args.all? { |value| value.is_a?(Integer) && value >= 0 } ||
          creation_args[0] >= parent_record['nregs']
        'closure creation opcode/operand layout is malformed'
      elsif creation_args[1] >= parent_record['children'].length || parent_record['children'][creation_args[1]] != child
        'closure creation child index does not identify the audited IREP'
      end
      if creation_error
        audit['status'] = 'unknown'
        audit['refusal_reason'] = creation_error
        return audit
      end
      tree = {'requirements' => [], 'writes' => [], 'block_pushes' => [], 'ireps' => [], 'reason' => nil}
      scan_block_capture_tree(child, 0, [], tree)
      audit['ireps'] = tree['ireps'].uniq
      audit['writes'] = tree['writes'].uniq
      audit['block_pushes'] = tree['block_pushes']
      audit['requirements'] = tree['requirements'].uniq.sort_by { |row| [row['depth'], row['slot']] }
      refusal = tree['reason']
      if !refusal && audit['writes'].any?
        write = audit['writes'].first
        refusal = "closure subtree contains SETUPVAR at IREP #{write['irep']} pc #{write['pc']} depth #{write['depth']} slot #{write['slot']}"
      end

      audit['requirements'].each do |requirement|
        depth = requirement['depth']; slot = requirement['slot']; key = block_capture_env_key(depth, slot)
        if depth.zero?
          fact = regs.fetch(slot) { unknown('heap', "IREP #{parent_record['id']} pc #{creation_pc}: captured slot #{slot} is absent") }
          source = {'kind' => 'register', 'irep' => parent_record['id'], 'slot' => slot}
          stable_reason = if slot >= parent_record.fetch('nregs', 0) || slot >= parent_record.fetch('nlocals', 0)
            "captured slot #{slot} is outside the defining Env"
          elsif block_register_writes(instructions[creation_index]).nil?
            'closure creation instruction has unknown write metadata'
          elsif block_register_writes(instructions[creation_index]).include?(slot)
            "captured slot #{slot} is overwritten by closure creation"
          else
            block_register_stability_reason(parent_record, creation_index, slot)
          end
        else
          parent_key = block_capture_env_key(depth - 1, slot)
          fact = block_context&.fetch(:captured_env, {})&.fetch(parent_key, nil)
          source = (block_context&.fetch(:capture_sources, {}) || {})[parent_key]
          stable_reason = if fact.nil?
            "lexical parent capture depth #{depth - 1} slot #{slot} is absent"
          elsif !source || source['exact'] != true
            "lexical parent capture depth #{depth - 1} slot #{slot} has no stability proof"
          elsif !source['irep'].is_a?(Integer) || source['slot'] != slot || !@records[source['irep']] ||
              slot >= @records[source['irep']].fetch('nlocals', 0) || slot >= @records[source['irep']].fetch('nregs', 0)
            "lexical parent capture depth #{depth - 1} slot #{slot} is outside the owner Env"
          else
            block_upvar_stability_reason(parent_record, creation_index, depth - 1, slot)
          end
          fact ||= unknown('heap', "IREP #{parent_record['id']} pc #{creation_pc}: #{stable_reason}")
          source = source && source.merge('via_irep' => parent_record['id'])
        end
        stable_reason ||= block_sibling_write_reason(parent_record, depth, slot)
        stable_reason ||= 'captured value contains an unknown fact' unless fact && fact['unknowns'].empty?
        if stable_reason
          fact = unknown('heap', "IREP #{parent_record['id']} pc #{creation_pc}: capture depth #{depth} slot #{slot}: #{stable_reason}")
          refusal ||= stable_reason
        else
          audit['capture_sources'][key] = (source || {}).merge('exact' => true, 'depth' => depth, 'slot' => slot)
          fact = forget_hash_shapes(fact)
        end
        audit['captured_env'][key] = fact
      end

      lexical_pushes = audit['block_pushes'].select { |push| push['level'].positive? }
      unless lexical_pushes.empty?
        if !lexical_abi || lexical_abi['exact'] != true
          refusal ||= lexical_abi && lexical_abi['reason'] || 'lexical BLKPUSH defining method/block slot is not exact'
        elsif !lexical_block || lexical_block['unknowns'].any?
          refusal ||= 'lexical BLKPUSH defining block fact is unknown'
        end
        lexical_pushes.each do |push|
          expected_depth = lexical_depth + push['relative_depth']
          refusal ||= "BLKPUSH lexical depth #{push['level']} does not match defining depth #{expected_depth}" if push['level'] != expected_depth
          refusal ||= "BLKPUSH argument metadata #{push['ainfo']} does not match defining method metadata #{lexical_abi['ainfo']}" if lexical_abi && push['ainfo'] != lexical_abi['ainfo']
        end
        if !block_context && lexical_abi && lexical_abi['exact'] == true
          slot = lexical_abi['slot']
          refusal ||= 'lexical block source slot is outside the defining Env' unless
            slot < parent_record.fetch('nregs', 0) && slot < parent_record.fetch('nlocals', 0)
          refusal ||= 'lexical block block-lane register was rebound before closure creation' if
            block_register_write_between?(parent_record, 1, creation_index, slot)
          slot_reason = block_register_stability_reason(parent_record, creation_index, slot)
          refusal ||= "lexical block slot #{slot} is mutable: #{slot_reason}" if slot_reason
          sibling_reason = block_sibling_write_reason(parent_record, 0, slot)
          refusal ||= "lexical block slot #{slot} is mutable through a sibling closure: #{sibling_reason}" if sibling_reason
          audit['lexical_block'] = {'source_irep' => parent_record['id'], 'source_slot' => slot,
            'source_argument_count' => lexical_abi['argument_count'], 'defining_depth' => lexical_depth,
            'fact' => lexical_block}
        else
          audit['lexical_block'] = {'source_irep' => lexical_abi && lexical_abi['source_irep'],
            'source_slot' => lexical_abi && lexical_abi['slot'], 'defining_depth' => lexical_depth,
            'fact' => lexical_block}
        end
      end
      audit['refusal_reason'] = refusal if refusal
      audit['status'] = 'unknown' if refusal
      audit
    rescue StandardError => error
      {'status' => 'unknown', 'creation_irep' => parent_record['id'], 'creation_pc' => creation_pc,
        'root_irep' => child, 'ireps' => [], 'requirements' => [], 'writes' => [], 'block_pushes' => [],
        'captured_env' => {}, 'capture_sources' => {},
        'refusal_reason' => "capture audit failed closed: #{error.class}: #{error.message}"}
    end

    def scan_block_capture_tree(id, relative_depth, ancestry, tree, active = [])
      return if tree['reason']
      if active.include?(id)
        tree['reason'] = "closure child cycle at IREP #{id}"
        return
      end
      if tree['ireps'].length >= 128
        tree['reason'] = 'closure child tree exceeded the 128-IREP audit bound'
        return
      end
      record = @records[id]
      unless record.is_a?(Hash) && record['id'] == id && record['nregs'].is_a?(Integer) && record['nregs'].positive? &&
        record['nlocals'].is_a?(Integer) && record['nlocals'].positive? && record['nlocals'] <= record['nregs'] &&
        record['instructions'].is_a?(Array) && record.fetch('children', []).is_a?(Array) && record.fetch('catch_handlers', []).is_a?(Array)
        tree['reason'] = "IREP #{id} has missing or malformed closure metadata"
        return
      end
      tree['ireps'] << id
      record['instructions'].each_with_index do |instruction, instruction_index|
        unless instruction.is_a?(Hash) && instruction['op'].is_a?(String) &&
          MRBC_CAPTURE_AUDIT_OPCODES.include?(instruction['op']) && instruction['args'].is_a?(Array) &&
          valid_capture_instruction_metadata?(instruction) &&
          instruction['args'].all? { |value| value.is_a?(Integer) } && instruction['pc'].is_a?(Integer)
          tree['reason'] = "IREP #{id} contains an unknown opcode or instruction metadata"
          return
        end
        op = instruction['op']; args = instruction['args']
        if op == 'ENTER'
          unless instruction.equal?(record['instructions'].first) && args.length == 1 && args[0].is_a?(Integer) && args[0].between?(0, 0xffffff)
            tree['reason'] = "IREP #{id} pc #{instruction['pc']} has malformed/non-leading ENTER metadata"
            return
          end
        else
          writes = block_register_writes(instruction)
          unless writes && writes.all? { |slot| slot.is_a?(Integer) && slot >= 0 && slot < record['nregs'] }
            tree['reason'] = "IREP #{id} pc #{instruction['pc']} has an unsupported or out-of-range register write layout"
            return
          end
        end
        if %w[GETUPVAR SETUPVAR].include?(op)
          unless args.length == 3 && args.all? { |value| value.is_a?(Integer) && value >= 0 } && args[0] < record['nregs']
            tree['reason'] = "IREP #{id} pc #{instruction['pc'].inspect} has malformed #{op} operands"
            return
          end
          if op == 'GETUPVAR'
            if args[2] >= relative_depth
              tree['requirements'] << {'depth' => args[2] - relative_depth, 'slot' => args[1],
                'read_irep' => id, 'read_pc' => instruction['pc'], 'lexical_depth' => args[2]}
            else
              owner = ancestry[-1 - args[2]]
              unless owner && owner['nlocals'].is_a?(Integer) && args[1] < owner['nlocals']
                tree['reason'] = "IREP #{id} pc #{instruction['pc']} GETUPVAR internal owner/slot is outside the lexical Env"
                return
              end
            end
          else
            tree['writes'] << {'irep' => id, 'pc' => instruction['pc'], 'depth' => args[2] - relative_depth,
              'slot' => args[1], 'internal' => args[2] < relative_depth}
          end
        elsif %w[BLOCK LAMBDA].include?(op)
          unless args.length == 2 && args.all? { |value| value.is_a?(Integer) && value >= 0 } && args[0] < record['nregs']
            tree['reason'] = "IREP #{id} pc #{instruction['pc'].inspect} has malformed #{op} operands"
            return
          end
          child = record['children'][args[1]]
          unless child.is_a?(Integer) && @records[child]
            tree['reason'] = "IREP #{id} pc #{instruction['pc']} #{op} child index #{args[1]} is unresolved"
            return
          end
          scan_block_capture_tree(child, relative_depth + 1, ancestry + [record], tree, active + [id])
          return if tree['reason']
        elsif op == 'BLKPUSH'
          unless args.length == 2 && args[0].is_a?(Integer) && args[0] >= 0 && args[0] < record['nregs'] && args[1].is_a?(Integer) && args[1] >= 0
            tree['reason'] = "IREP #{id} pc #{instruction['pc'].inspect} has malformed BLKPUSH operands"
            return
          end
          packed = args[1]
          unless packed <= 65_535
            tree['reason'] = "IREP #{id} pc #{instruction['pc']} BLKPUSH packed operand exceeds 16 bits"
            return
          end
          level = packed & 15
          ainfo = packed >> 4
          if level.zero?
            signature = block_push_signature_abi(record)
            unless signature['exact'] && ainfo == signature['ainfo']
              tree['reason'] = "IREP #{id} pc #{instruction['pc']} BLKPUSH current-frame ABI is malformed: #{signature['reason'] || "ainfo #{ainfo} does not match #{signature['ainfo']}"}"
              return
            end
            lane_reason = block_push_lane_stability_reason(record, instruction_index, signature)
            if lane_reason
              tree['reason'] = "IREP #{id} pc #{instruction['pc']} BLKPUSH current block lane is not stable: #{lane_reason}"
              return
            end
          elsif ainfo > 0x0fff
            tree['reason'] = "IREP #{id} pc #{instruction['pc']} BLKPUSH ainfo exceeds the MRBC register-layout bits"
            return
          end
          tree['block_pushes'] << {'irep' => id, 'pc' => instruction['pc'], 'relative_depth' => relative_depth,
            'level' => level, 'ainfo' => ainfo}
        elsif op == 'EXEC'
          tree['reason'] = "IREP #{id} pc #{instruction['pc']} uses EXEC with unmodeled lexical environment"
          return
        elsif %w[CLASS MODULE METHOD DEF TDEF SDEF].include?(op)
          tree['reason'] = "IREP #{id} pc #{instruction['pc']} uses #{op} with a dynamic child environment"
          return
        end
      end
    end

    def block_push_signature_abi(record)
      first = record.fetch('instructions', []).first
      return {'exact' => false, 'reason' => 'defining IREP has no leading ENTER'} unless first && first['op'] == 'ENTER' && first.fetch('args', []).length == 1
      spec = first.fetch('args').first
      return {'exact' => false, 'reason' => 'defining ENTER metadata is malformed'} unless spec.is_a?(Integer) && spec.between?(0, 0xffffff)
      required = (spec >> 18) & 31; optional = (spec >> 13) & 31
      rest = (spec >> 12) & 1; post = (spec >> 7) & 31
      keys = (spec >> 2) & 31; keyrest = (spec >> 1) & 1
      noblock = (spec >> 23) & 1
      return {'exact' => false, 'reason' => 'defining ENTER uses rest/post/keyword arguments or &nil'} if
        rest.positive? || post.positive? || keys.positive? || keyrest.positive? || noblock.positive?
      count = required + optional
      return {'exact' => false, 'reason' => 'fixed BLKPUSH positional register offset exceeds the 12-bit packed layout'} if count > 31
      # BLKPUSH carries a 16-bit word: the VM uses only the low twelve ainfo
      # bits for its register offset. The explicit &block flag is above those
      # bits and does not change the hidden lane offset.
      ainfo = (count << 7) & 0x0fff
      slot = count + 1
      return {'exact' => false, 'reason' => 'BLKPUSH hidden block slot is outside the defining Env'} unless
        slot < record.fetch('nlocals', 0) && slot < record.fetch('nregs', 0)
      {'exact' => true, 'source_irep' => record['id'], 'enter' => spec, 'ainfo' => ainfo,
        'slot' => slot, 'required_argument_count' => required,
        'optional_argument_count' => optional, 'argument_count' => count}
    rescue StandardError => error
      {'exact' => false, 'reason' => "defining block ABI audit failed: #{error.class}"}
    end

    def lexical_block_abi(record, incoming)
      signature = block_push_signature_abi(record)
      return signature unless signature['exact']
      slots = incoming_argument_slots(incoming); count = slots.length
      return {'exact' => false, 'reason' => 'actual positional count is outside the fixed BLKPUSH argument range'} unless
        slots == (1..count).to_a && count.between?(signature['required_argument_count'], signature['argument_count'])
      signature
    rescue StandardError => error
      {'exact' => false, 'reason' => "defining block ABI audit failed: #{error.class}"}
    end

    def incoming_argument_slots(incoming)
      incoming.keys.select { |slot| slot.is_a?(Integer) && slot.positive? }.sort
    end

    def block_register_stability_reason(record, creation_index, slot)
      instructions = record.fetch('instructions', [])
      return "register #{slot} is outside nregs" unless slot.is_a?(Integer) && slot >= 0 && slot < record.fetch('nregs', 0)
      reason = block_backedge_reason(record, creation_index)
      return reason if reason
      (creation_index + 1...instructions.length).each do |index|
        instruction = instructions[index]; writes = block_register_writes(instruction)
        return "unknown or malformed write metadata at pc #{instruction && instruction['pc'].inspect}" unless writes
        return "write register is outside nregs at pc #{instruction['pc']}" if writes.any? do |written|
          written.negative? || written >= record.fetch('nregs', 0)
        end
        return "register #{slot} is written at pc #{instruction['pc']}" if writes.include?(slot)
      end
      nil
    end

    def block_register_unchanged_reason(record, first_index, last_index, slot)
      return nil if last_index < first_index
      instructions = record.fetch('instructions', []); first_index = [first_index, 0].max
      last_index = [last_index, instructions.length - 1].min
      (first_index..last_index).each do |index|
        instruction = instructions[index]; writes = block_register_writes(instruction)
        return "unknown or malformed write metadata at pc #{instruction && instruction['pc'].inspect}" unless writes
        return "write register is outside nregs at pc #{instruction['pc']}" if writes.any? do |written|
          written.negative? || written >= record.fetch('nregs', 0)
        end
        return "register #{slot} is written at pc #{instruction['pc']}" if writes.include?(slot)
      end
      nil
    end

    def block_register_write_between?(record, first_index, last_index, slot)
      block_register_unchanged_reason(record, first_index, last_index, slot)
    end

    def block_push_lane_stability_reason(record, push_index, abi)
      instructions = record.fetch('instructions', [])
      unless record['nregs'].is_a?(Integer) && record['nregs'].positive? &&
          record['nlocals'].is_a?(Integer) && record['nlocals'].positive? && record['nlocals'] <= record['nregs'] &&
          push_index.is_a?(Integer) && push_index.positive? && push_index < instructions.length &&
          abi.is_a?(Hash) && abi['exact'] == true && abi['slot'].is_a?(Integer) &&
          abi['slot'] >= 0 && abi['slot'] < record['nlocals'] && abi['slot'] < record['nregs']
        return 'current hidden block lane or instruction metadata is outside the defining Env'
      end
      lane_instructions = []
      instructions.each do |instruction|
        if instruction.is_a?(Hash) && instruction.key?('core_operation')
          annotation_reason = block_lane_core_annotation_reason(record, instruction)
          return annotation_reason if annotation_reason
          lane_instructions << instruction.reject { |key, _value| key == 'core_operation' }
        else
          lane_instructions << instruction
        end
      end
      lane_record = record.merge('instructions' => lane_instructions)
      push = lane_instructions[push_index]
      unless push.is_a?(Hash) && push['op'] == 'BLKPUSH' && push.fetch('args', []).length == 2 &&
          push['args'][0].is_a?(Integer) && push['args'][0].between?(0, record['nregs'] - 1) &&
          push['args'][1].is_a?(Integer) && push['args'][1].between?(0, 65_535) &&
          (push['args'][1] & 15).zero? && (push['args'][1] >> 4) == abi['ainfo']
        return "BLKPUSH at index #{push_index} has malformed current-frame ABI"
      end
      unless lane_instructions.all? { |row| row.is_a?(Hash) && row['pc'].is_a?(Integer) } &&
          lane_instructions.map { |row| row['pc'] }.uniq.length == lane_instructions.length
        return 'instruction PCs are missing or ambiguous for the current block lane proof'
      end

      backedge = block_backedge_reason(lane_record, push_index)
      scan_all = false
      if backedge
        if backedge.start_with?('control backedge may revisit closure creation pc ')
          scan_all = true
        else
          return backedge
        end
      end
      scan_range = scan_all ? (1...lane_instructions.length) : (1...push_index)
      scan_range.each do |index|
        instruction = lane_instructions[index]
        writes = block_register_writes(instruction)
        return "unknown or malformed register-write layout at pc #{instruction && instruction['pc'].inspect}" unless writes
        return "register-write layout is outside nregs at pc #{instruction['pc']}" if writes.any? do |slot|
          !slot.is_a?(Integer) || slot.negative? || slot >= record['nregs']
        end
        next unless writes.include?(abi['slot'])

        args = instruction.fetch('args', [])
        self_copy = instruction['op'] == 'BLKPUSH' && args.length == 2 && args[0] == abi['slot'] &&
          args[1].is_a?(Integer) && args[1].between?(0, 65_535) && (args[1] & 15).zero? &&
          (args[1] >> 4) == abi['ainfo']
        next if self_copy
        return "current hidden block lane slot #{abi['slot']} is written at pc #{instruction['pc']} by #{instruction['op']}"
      end
      nil
    rescue StandardError => error
      "current hidden block lane audit failed closed: #{error.class}: #{error.message}"
    end

    def block_lane_core_annotation_reason(record, instruction)
      operation = instruction['core_operation']
      base = instruction.reject { |key, _value| key == 'core_operation' }
      unless instruction.keys.sort == %w[args core_operation op pc] &&
          valid_capture_instruction_metadata?(base) && operation.is_a?(String)
        return "unsupported or malformed core_operation metadata at pc #{instruction['pc'].inspect}"
      end
      allowed = CORE_INTRINSICS + %w[__core_array_length __core_array_get]
      return "unsupported core_operation #{operation.inspect} at pc #{instruction['pc']}" unless allowed.include?(operation)

      op = instruction['op']; args = instruction['args']
      selector = call_selector(record, instruction)
      argc = call_argc(op, args)
      block_send = %w[SENDB SSENDB].include?(op)
      unless args.all? { |value| value.is_a?(Integer) && value >= 0 } &&
          %w[SEND SEND0 SSEND SSEND0].include?(op) && !block_send
        return "malformed core_operation #{operation} opcode or operands at pc #{instruction['pc']}"
      end

      if CORE_INTRINSICS.include?(operation)
        validated, error = core_intrinsic_annotation(record, instruction, selector, argc, block_send)
        unless validated == operation && error.nil?
          return "invalid core_operation #{operation} ABI at pc #{instruction['pc']}: #{error || 'annotation mismatch'}"
        end
      else
        expected_catalog = case operation
        when '__core_array_length' then ['Array', 'length', 0, 'read', []]
        when '__core_array_get' then ['Array', '[]', 1, 'read', []]
        end
        catalog = CoreOperations::CATALOG[operation]
        unless catalog == expected_catalog && selector == expected_catalog[1] && argc == expected_catalog[2]
          return "invalid core_operation #{operation} catalog/selector/arity at pc #{instruction['pc']}"
        end
      end

      a = args[0]
      unless a.is_a?(Integer) && a.between?(0, [record.fetch('nregs', 0) - 1, 255].min) &&
          argc.is_a?(Integer) && argc.between?(0, 14) && a + argc < record.fetch('nregs', 0) && a + argc <= 255
        return "core_operation #{operation} register window is outside the defining IREP at pc #{instruction['pc']}"
      end
      nil
    rescue StandardError => error
      "core_operation annotation audit failed closed at pc #{instruction && instruction['pc'].inspect}: #{error.class}"
    end

    def block_upvar_stability_reason(record, creation_index, depth, slot)
      reason = block_backedge_reason(record, creation_index); return reason if reason
      record.fetch('instructions', []).each_with_index do |instruction, index|
        next if index <= creation_index
        unless instruction.is_a?(Hash) && MRBC_CAPTURE_AUDIT_OPCODES.include?(instruction['op']) &&
          instruction['args'].is_a?(Array) && valid_capture_instruction_metadata?(instruction) &&
          instruction['args'].all? { |value| value.is_a?(Integer) } && instruction['pc'].is_a?(Integer)
          return "unknown instruction metadata at pc #{instruction && instruction['pc'].inspect}"
        end
        next unless instruction['op'] == 'SETUPVAR'
        args = instruction['args']
        return "malformed SETUPVAR at pc #{instruction['pc']}" unless args.length == 3 && args.all? { |value| value.is_a?(Integer) }
        return "captured ancestor depth #{depth} slot #{slot} is written at pc #{instruction['pc']}" if args[2] == depth && args[1] == slot
      end
      nil
    end

    def block_backedge_reason(record, creation_index)
      instructions = record.fetch('instructions', []); creation_pc = instructions[creation_index]&.fetch('pc', nil)
      return 'closure creation pc is missing' unless creation_pc.is_a?(Integer)
      backedge = nil
      instructions.each_with_index do |instruction, index|
        return "unknown instruction metadata at index #{index}" unless instruction.is_a?(Hash) &&
          MRBC_CAPTURE_AUDIT_OPCODES.include?(instruction['op']) && instruction['args'].is_a?(Array) &&
          valid_capture_instruction_metadata?(instruction) &&
          instruction['args'].all? { |value| value.is_a?(Integer) } && instruction['pc'].is_a?(Integer)
        next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(instruction['op'])
        args = instruction.fetch('args', []); offset = %w[JMPIF JMPNOT JMPNIL].include?(instruction['op']) ? args[1] : args[0]
        return "malformed branch metadata at pc #{instruction['pc'].inspect}" unless offset.is_a?(Integer) && offset.between?(-32_768, 65_535)
        offset -= 65_536 if offset >= 32_768
        following = instructions[index + 1]&.fetch('pc', nil) || record['ilen']
        computed_target = following && following + offset
        return "malformed branch target metadata at pc #{instruction['pc']}" if
          instruction.key?('aot_jump_target') && instruction['aot_jump_target'] != computed_target
        target = computed_target
        boundaries = instructions.filter_map { |row| row['pc'] } + [record['ilen']].compact
        return "branch target at pc #{instruction['pc']} is not an instruction boundary" unless
          target.is_a?(Integer) && boundaries.include?(target)
        backedge ||= "control backedge may revisit closure creation pc #{creation_pc}" if
          index > creation_index && target && target <= creation_pc
      end
      backedge
    end

    def block_register_writes(instruction)
      return nil unless instruction.is_a?(Hash) && MRBC_CAPTURE_AUDIT_OPCODES.include?(instruction['op']) && instruction['args'].is_a?(Array)
      op = instruction['op']; args = instruction['args']; a = args[0]
      return nil unless valid_capture_instruction_metadata?(instruction) && args.all? { |value| value.is_a?(Integer) }
      return nil if a.is_a?(Integer) && !a.between?(0, 255) && !%w[JMP JMPUW].include?(op)
      if %w[ENTER ARGARY APOST RESCUE].include?(op)
        return nil unless args.all? { |value| value.is_a?(Integer) }
      end
      dest_a = %w[MOVE LOADL LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADSELF LOADTRUE LOADFALSE GETGV GETSV GETIV GETCV GETCONST GETMCNST GETUPVAR GETIDX EXCEPT SSEND SSEND0 SSENDB SEND SEND0 SENDB BLKCALL SUPER BLKPUSH ADD ADDI SUB SUBI ADDILV SUBILV MUL DIV EQ LT LE GT GE ARRAY AREF ARYSPLAT INTERN SYMBOL STRING STRCAT HASH HASHCAT LAMBDA BLOCK METHOD RANGE_INC RANGE_EXC OCLASS CLASS MODULE DEF TDEF SDEF SCLASS TCLASS]
      return nil if dest_a.include?(op) && (!a.is_a?(Integer) || a < 0)
      return nil if op == 'ENTER' # Its destination set spans the frame layout.
      return [a, a + 1] if op == 'GETIDX0' && a.is_a?(Integer)
      return [a, a + 3] if op == 'SETIDX' && args.length == 1 && a.is_a?(Integer) && a >= 0 && a + 3 <= 255
      return [a] if dest_a.include?(op)
      return [a] if op == 'ARYCAT' && a.is_a?(Integer)
      return [a] if %w[KEY_P KARG].include?(op) && a.is_a?(Integer)
      if op == 'ARRAY2'
        return nil unless args.length == 3 && a.is_a?(Integer) && args[1].is_a?(Integer) && args[2].is_a?(Integer)
        return [a]
      end
      if op == 'ARGARY'
        return nil unless args.length == 2 && a.is_a?(Integer) && args[1].is_a?(Integer) && args[1] >= 0
        kd = (args[1] >> 4) & 1
        return [a, a + 1, a + 2].take(kd == 1 ? 3 : 2)
      end
      if op == 'APOST'
        return nil unless args.length == 3 && args.all? { |value| value.is_a?(Integer) && value.between?(0, 255) }
        return (a..(a + args[2])).to_a
      end
      return [args[1]] if op == 'RESCUE' && args.length == 2 && args[1].is_a?(Integer)
      return nil if op == 'RESCUE'
      no_register_write = %w[NOP SETGV SETSV SETIV SETCV SETCONST SETMCNST SETUPVAR JMP JMPIF JMPNOT JMPNIL JMPUW RAISEIF MATCHERR KEYEND RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE BREAK ARYPUSH ASET HASHADD ALIAS UNDEF DEBUG ERR EXT1 EXT2 EXT3 STOP]
      return [] if no_register_write.include?(op)
      nil
    end

    def valid_capture_instruction_metadata?(instruction)
      return false unless instruction['pc'].is_a?(Integer) &&
        instruction['args'].length == MRBC_CAPTURE_AUDIT_ARITY[instruction['op']]
      return false unless (instruction.keys - %w[pc op args aot_jump_target]).empty?
      return false if instruction.key?('aot_jump_target') &&
        (!%w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(instruction['op']) || !instruction['aot_jump_target'].is_a?(Integer))
      true
    end

    def block_sibling_write_reason(record, external_depth, slot)
      record.fetch('instructions', []).each do |instruction|
        return "parent IREP #{record['id']} has unknown instruction/annotation metadata" unless
          instruction.is_a?(Hash) && MRBC_CAPTURE_AUDIT_OPCODES.include?(instruction['op']) &&
          instruction['args'].is_a?(Array) && valid_capture_instruction_metadata?(instruction) &&
          instruction['args'].all? { |value| value.is_a?(Integer) }
        next unless instruction.is_a?(Hash) && %w[BLOCK LAMBDA].include?(instruction['op'])
        args = instruction['args']
        return 'sibling closure edge metadata is malformed' unless args.is_a?(Array) && args.length == 2 && args[1].is_a?(Integer)
        child = record.fetch('children', [])[args[1]]
        return "sibling closure child #{args[1]} is unresolved" unless child.is_a?(Integer) && @records[child]
        tree = {'requirements' => [], 'writes' => [], 'block_pushes' => [], 'ireps' => [], 'reason' => nil}
        scan_block_capture_tree(child, 0, [], tree)
        write = tree['writes'].find { |row| row['depth'] == external_depth && row['slot'] == slot }
        return "sibling closure IREP #{write['irep']} pc #{write['pc']} writes capture depth #{external_depth} slot #{slot}" if write
        return "sibling IREP #{child} cannot be audited: #{tree['reason']}" if tree['reason']
      end
      nil
    end

    def block_context_key(context)
      return nil unless context
      [context[:irep], fact_key(context[:self] || unknown('type', 'missing block self')),
        context.fetch(:captured_env, {}).sort_by { |slot, _| slot.to_s }.map { |slot, fact| [slot, fact_key(fact)] },
        context.fetch(:capture_sources, {}).sort_by { |slot, _| slot.to_s },
        fact_key(context[:lexical_block] || unknown('type', 'missing lexical block')),
        context[:lexical_abi], context[:lexical_depth], context[:lambda],
        block_context_key(context[:enclosing_context])]
    end

    def native_hash_each_selected?(receiver, method, block, world)
      return false unless %w[each each_pair].include?(method) && world['unknowns'].empty?
      return false unless receiver['unknowns'].empty? && receiver['values'].one?
      value = receiver['values'].first
      return false unless value['kind'] == 'instance' && value['class'] == 'Hash'
      return false unless block['unknowns'].empty? && block['values'].one? && block['values'].first['class'] == 'Proc' && block['values'].first['block_irep'].is_a?(Integer)
      return false unless lookup_receiver(value, method) == []
      aliases = @snapshot.fetch('method_native_aliases', {})
      ancestors = constant_ancestors('Hash')
      object = value['object_id'] && @objects[value['object_id']]
      singleton = object && object['singleton_class']
      ancestors = constant_ancestors(singleton) + ancestors if singleton.is_a?(String)
      return false if aliases.any? { |key, _| key.end_with?("##{method}") && ancestors.include?(key.split('#', 2).first) }
      return false if constant_ancestors('Hash').any? do |owner|
        row = @classes[owner] || {}
        Array(row['undefined_methods']).include?(method) || Array(row['removed_native_methods']).include?(method)
      end
      %w[keys values size method_missing].all? do |selector|
        lookup_receiver(value, selector) == [] && !aliases.any? { |key, _| key.end_with?("##{selector}") && ancestors.include?(key.split('#', 2).first) } &&
          ancestors.none? do |owner|
            row = @classes[owner] || {}
            Array(row['undefined_methods']).include?(selector) || Array(row['removed_native_methods']).include?(selector)
          end
      end
    end

    # Full-direct Hash GETIDX bypasses `[]`, but a miss is sent through
    # Hash#default. Only host-codec Hashes begin with both stored defaults
    # known nil; RBS return annotations do not establish storage/effects.
    def native_hash_default_selected?(value, shape, world)
      return false unless world['unknowns'].empty? && value['kind'] == 'hash' && value['class'] == 'Hash'
      return false unless value['class_upper_bound'] != true &&
        (value['input_contract_provenance'] || shape['snapshot_hash'] == true || shape['fresh_literal_hash'] == true)
      return false unless shape['default_nil'] == true && shape['default_proc_nil'] == true
      row = @classes['Hash']
      return false unless row && row['builtin'] == true
      object = value['object_id'] && @objects[value['object_id']]
      return false if value['object_id'] && (!object || object['kind'] != 'Hash' || (object['class'] || 'Hash') != 'Hash')
      return false if object && object['singleton_class']
      chain, error = validated_lookup_ancestry('Hash')
      return false if error || chain.empty?
      return false unless chain.all? { |owner| public_dispatch_entry?(owner, 'default') }
      # Reject every saved/interposed selector path, including aliases and
      # tombstones. The native Hash barrier is the remaining runtime arm.
      return false unless lookup_receiver(value, 'default') == []
      return false if @snapshot.fetch('aot_lookup_methods', {}).keys.any? do |key|
        key.end_with?('#default') && chain.include?(key.split('#', 2).first)
      end
      return false if @snapshot.fetch('method_native_aliases', {}).keys.any? do |key|
        key.end_with?('#default') && chain.include?(key.split('#', 2).first)
      end
      chain.none? do |owner|
        metadata = @classes[owner]
        !metadata || Array(metadata['undefined_methods']).include?('default') ||
          Array(metadata['removed_native_methods']).include?('default')
      end
    end

    # Validate the actual prepend/own/include/parent lookup graph. Missing
    # rows, cycles, or duplicate ancestors make native selection unresolved.
    def validated_lookup_ancestry(owner, active = [], output = [])
      return [nil, 'lookup cycle'] if active.include?(owner)
      row = @classes[owner]
      return [nil, "missing class metadata for #{owner}"] unless row
      return [nil, "duplicate lookup ancestor #{owner}"] if output.include?(owner)
      active = active + [owner]
      output = output + [owner]
      Array(row['prepends']).each do |ancestor|
        output, error = validated_lookup_ancestry(ancestor, active, output)
        return [nil, error] if error
      end
      Array(row['includes']).each do |ancestor|
        output, error = validated_lookup_ancestry(ancestor, active, output)
        return [nil, error] if error
      end
      parent_id = row['super']
      if parent_id
        parent = @classes.find { |_name, metadata| metadata['id'] == parent_id }&.first
        return [nil, "missing parent metadata for #{owner}"] unless parent
        output, error = validated_lookup_ancestry(parent, active, output)
        return [nil, error] if error
      end
      [output, nil]
    end

    def block_argument_supported?(fact)
      fact['unknowns'].empty? && !fact['values'].empty? && fact['values'].all? do |value|
        (value['class'] == 'NilClass' && value['kind'] == 'instance') ||
          (value['class'] == 'Proc' && ((value['kind'] == 'instance' && value['block_irep'].is_a?(Integer)) ||
            (value['kind'] == 'method_proc' && valid_method_descriptor?(value['method_value']))))
      end
    end

    def native_catch_selected?(receiver, block, world, argc:, op:)
      return false unless argc == 1 && op == 'SSENDB' && world['unknowns'].empty?
      return false unless block['unknowns'].empty? && !block['values'].empty? &&
        block['values'].all? { |value| value['class'] == 'Proc' && (value['block_irep'].is_a?(Integer) || value['kind'] == 'method_proc') }
      # Catch invokes each block through Proc#call(tag). Reuse the same
      # per-value dispatch guard used by ordinary Proc#call so object-specific
      # singleton overrides cannot slip through a synthetic Proc receiver.
      return false unless native_proc_call_selected?(block, 'call', world, argc: 1)
      kernel = @classes['Kernel']
      return false unless kernel && kernel['builtin'] && !kernel['reopened']
      return false if @snapshot.fetch('aot_lookup_methods', @methods).keys.any? { |key| key.end_with?('#catch') }
      receiver['unknowns'].empty? && !receiver['values'].empty? && receiver['values'].all? do |value|
        next false unless value['kind'] == 'instance' && (value['fresh_instance'] || (value['object_id'] && @objects[value['object_id']]))
        ancestors = constant_ancestors(value['class'])
        singleton = value['object_id'] && @objects[value['object_id']]&.fetch('singleton_class', nil)
        ancestors = constant_ancestors(singleton) + ancestors if singleton
        ancestors.include?('Kernel') && selected_native_owner(value, 'catch', 'Kernel') && public_dispatch_entry?('Kernel', 'catch') &&
          !@snapshot.fetch('method_native_aliases', {}).keys.any? { |key| key.end_with?('#catch') && ancestors.include?(key.split('#', 2).first) } &&
          ancestors.none? do |owner|
            row = @classes[owner] || {}
            Array(row['undefined_methods']).include?('catch') || Array(row['removed_native_methods']).include?('catch')
          end
      end
    end

    def native_proc_call_selected?(receiver, method, world, argc:)
      return false unless argc && receiver['unknowns'].empty? && world['unknowns'].empty? && !receiver['values'].empty?
      receiver['values'].all? do |value|
        value['class'] == 'Proc' && (value['block_irep'].is_a?(Integer) ||
          (value['kind'] == 'method_proc' && valid_method_descriptor?(value['method_value']))) &&
          selected_native_owner(value, method, 'Proc') && public_dispatch_entry?('Proc', method)
      end
    end

    # Runtime vm_catch invokes its block via Proc#call(tag), returning the
    # block value only for a normal completion. Any unmodeled status escapes
    # as unknown, so throw/raise/nonlocal control never becomes normal by fiat.
    def invoke_catch(block, call_in, id, ins, world, depth, chain, heap: heap_empty)
      tag = call_in.fetch(1) { unknown('type', 'catch tag argument is missing') }
      invoke_known_proc(block, {1 => tag,
        -1 => known([{'class' => 'NilClass', 'kind' => 'instance'}])}, id, ins, world, depth, chain,
        callsite: 'catch', heap: heap)
    end

    # BLKCALL is MRBC's indirect `call` on the block value loaded by BLKPUSH.
    # Keep callback completion families separate so a block's RAISE, RETURN_BLK,
    # or BREAK can never be mistaken for an ordinary method return.
    def invoke_known_proc_outcomes(proc_fact, call_in, id, ins, world, depth, chain, heap: heap_empty, callsite: 'Proc#call')
      heap = heap_copy(heap)
      outcomes = []
      unless proc_fact['unknowns'].empty? && !proc_fact['values'].empty? &&
        proc_fact['values'].all? { |value| value['class'] == 'Proc' }
        reason = "IREP #{id} pc #{ins['pc']}: #{callsite} receiver is not a known Proc union"
        @query_fallback ||= reason
        return [{'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
          'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}]
      end
      proc_fact['values'].each do |closure|
        callback = if closure['kind'] == 'method_proc'
          descriptor = closure['method_value']
          unless valid_method_descriptor?(descriptor)
            reason = "IREP #{id} pc #{ins['pc']}: #{callsite} Method#to_proc target is not exact"
            @query_fallback ||= reason
            merge_query_outcome!(outcomes, {'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
              'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason),
              'heap' => heap_unknown(reason)}, irep_id: id)
            next
          end
          callback_in = {0 => known([descriptor['receiver']]),
            -1 => call_in.fetch(-1, known([{'class' => 'NilClass', 'kind' => 'instance'}]))}
          call_in.each { |slot, fact| callback_in[slot] = fact if slot.is_a?(Integer) && slot.positive? }
          invoke(descriptor['target_irep'], callback_in,
            chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => "method-proc:#{descriptor['target_key']}"}],
            depth + 1, world, heap: heap)
        else
          child = closure['block_irep']
          unless child.is_a?(Integer) && @records[child] && !closure['capture_unknown'] &&
            closure['block_self'] && closure['captured_env'].is_a?(Hash) &&
            (!closure['capture_audit'] || closure.dig('capture_audit', 'status') == 'exact')
            detail = closure.dig('capture_audit', 'refusal_reason')
            reason = "IREP #{id} pc #{ins['pc']}: #{callsite} Proc closure/capture is not exact#{detail ? ": #{detail}" : ''}"
            @query_fallback ||= reason
            merge_query_outcome!(outcomes, {'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
              'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason),
              'heap' => heap_unknown(reason)}, irep_id: id)
            next
          end
          block_context = {irep: child, self: closure['block_self'],
            captured_env: closure['captured_env'], capture_sources: closure.fetch('capture_sources', {}),
            lexical_block: closure['lexical_block'], lexical_abi: closure['lexical_abi'],
            lexical_depth: closure['lexical_depth'], lambda: closure['block_lambda'], enclosing_context: nil}
          callback_in = {0 => closure['block_self'],
            -1 => call_in.fetch(-1, known([{'class' => 'NilClass', 'kind' => 'instance'}]))}
          callback_in[-2] = closure['lexical_block'] if closure['lexical_block']
          call_in.each { |slot, fact| callback_in[slot] = fact if slot.is_a?(Integer) && slot.positive? }
          invoke(child, callback_in,
            chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => "#{callsite}-block:#{child}"}],
            depth + 1, world, block_context, loose_block: !closure['block_lambda'], heap: heap)
        end
        variants = Array(callback && callback['outcomes'])
        if variants.empty?
          reason = "IREP #{id} pc #{ins['pc']}: #{callsite} callback has no modeled outcome"
          @query_fallback ||= reason
          variants = [{'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
            'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason), 'heap' => heap_unknown(reason)}]
        end
        variants.each { |variant| merge_proc_callback_outcome!(outcomes, variant, irep_id: id) }
      end
      outcomes
    end

    def merge_proc_callback_outcome!(outcomes, candidate, irep_id:)
      family = candidate['family']
      if family == 'NORMAL'
        existing = outcomes.find { |outcome| outcome['family'] == 'NORMAL' }
        unless existing
          outcomes << candidate
          return
        end
        reason = "IREP #{irep_id}: callback NORMAL alternatives were widened"
        existing['value'] = bounded_outcome_fact_join(existing['value'], candidate['value'], 'type', reason)
        existing['world'] = bounded_outcome_fact_join(existing['world'], candidate['world'], 'dispatch_world', reason)
        existing['heap'] = bounded_outcome_heap_join(existing['heap'], candidate['heap'], reason)
      elsif %w[RAISE UNKNOWN].include?(family)
        merge_query_outcome!(outcomes, candidate, irep_id: irep_id)
      else
        reason = "IREP #{irep_id}: callback outcome family #{family.inspect} is unsupported"
        @query_fallback ||= reason
        merge_query_outcome!(outcomes, {'family' => 'UNKNOWN', 'may_normal' => true, 'reason' => reason,
          'value' => unknown('type', reason), 'world' => unknown('dispatch_world', reason),
          'heap' => heap_unknown(reason)}, irep_id: irep_id)
      end
    end

    def invoke_known_proc(proc_fact, call_in, id, ins, world, depth, chain, callsite: 'Proc#call', heap: heap_empty)
      heap = heap_copy(heap)
      unless proc_fact['unknowns'].empty? && !proc_fact['values'].empty? &&
        proc_fact['values'].all? { |value| value['class'] == 'Proc' }
        reason = "IREP #{id} pc #{ins['pc']}: #{callsite} receiver is not a known Proc union"
        @query_fallback ||= reason
        return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
      end
      returned = nil
      returned_world = nil
      returned_heap = nil
      proc_fact['values'].each do |closure|
        if closure['kind'] == 'method_proc'
          descriptor = closure['method_value']
          unless valid_method_descriptor?(descriptor)
            reason = "IREP #{id} pc #{ins['pc']}: #{callsite} Method#to_proc target is not exact"
            @query_fallback ||= reason
            return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
          end
          callback_in = {0 => known([descriptor['receiver']]), -1 => call_in.fetch(-1, known([{'class' => 'NilClass', 'kind' => 'instance'}]))}
          call_in.each { |slot, fact| callback_in[slot] = fact if slot.is_a?(Integer) && slot.positive? }
          callback = invoke(descriptor['target_irep'], callback_in,
            chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => "method-proc:#{descriptor['target_key']}"}], depth + 1, world, heap: heap)
        else
          child = closure['block_irep']
          unless child.is_a?(Integer) && @records[child] && !closure['capture_unknown'] &&
            closure['block_self'] && closure['captured_env'].is_a?(Hash) &&
            (!closure['capture_audit'] || closure.dig('capture_audit', 'status') == 'exact')
            detail = closure.dig('capture_audit', 'refusal_reason')
            reason = "IREP #{id} pc #{ins['pc']}: #{callsite} Proc closure/capture is not exact#{detail ? ": #{detail}" : ''}"
            @query_fallback ||= reason
            return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
          end
          block_context = {irep: child, self: closure['block_self'],
            captured_env: closure['captured_env'], capture_sources: closure.fetch('capture_sources', {}),
            lexical_block: closure['lexical_block'], lexical_abi: closure['lexical_abi'],
            lexical_depth: closure['lexical_depth'], lambda: closure['block_lambda'], enclosing_context: nil}
          callback_in = {0 => closure['block_self'], -1 => call_in.fetch(-1, known([{'class' => 'NilClass', 'kind' => 'instance'}]))}
          callback_in[-2] = closure['lexical_block'] if closure['lexical_block']
          call_in.each { |slot, fact| callback_in[slot] = fact if slot.is_a?(Integer) && slot.positive? }
          callback = invoke(child, callback_in,
            chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => "#{callsite}-block:#{child}"}], depth + 1, world,
            block_context, loose_block: !closure['block_lambda'], heap: heap)
        end
        returned = query_join(returned, callback['value'])
        returned_world = query_join(returned_world, callback['world'])
        returned_heap = heap_accumulate(returned_heap, callback['heap'])
      end
      [returned || unknown('type', "#{callsite} has no callback outcome"),
        returned_world || unknown('dispatch_world', "#{callsite} has no callback world"),
        returned_heap || heap_unknown("#{callsite} has no callback heap")]
    end

    def invoke_hash_each(receiver, block, id, ins, world, depth, chain, heap: heap_empty)
      value = receiver['values'].first
      if value['hash_shape'] == 'empty' && value['hash_shape_token']
        return [receiver, world, heap]
      end
      blocks = block['values']
      reason = "IREP #{id} pc #{ins['pc']}: nonempty/unknown Hash callback requires a unique modeled Proc"
      unless block['unknowns'].empty? && blocks.one? && blocks.first['class'] == 'Proc' &&
        (blocks.first['block_irep'].is_a?(Integer) || blocks.first['kind'] == 'method_proc')
        @query_fallback ||= reason
        return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
      end
      closure = blocks.first
      child = closure['block_irep']
      proc_ancestors = constant_ancestors('Proc')
      proc_call_safe = lookup('Proc', 'call') == [] && !@snapshot.fetch('method_native_aliases', {}).any? do |key, _|
        key.end_with?('#call') && proc_ancestors.include?(key.split('#', 2).first)
      end && proc_ancestors.none? do |owner|
        row = @classes[owner] || {}
        Array(row['undefined_methods']).include?('call') || Array(row['removed_native_methods']).include?('call')
      end && public_dispatch_entry?('Proc', 'call')
      method_proc = closure['kind'] == 'method_proc'
      unless proc_call_safe && (method_proc || @records[child])
        reason = "IREP #{id} pc #{ins['pc']}: Proc#call lookup is not a proven native callback path"
        @query_fallback ||= reason
        return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
      end
      if method_proc
        descriptor = closure['method_value'] || {}
        key = descriptor['target_key']; target_id = descriptor['target_irep']; bound = descriptor['receiver']
        unless descriptor['bound'] && key && target_id.is_a?(Integer) && @methods[key] == target_id && @records[target_id] && bound
          reason = "IREP #{id} pc #{ins['pc']}: Method#to_proc callback target is not exact"
          @query_fallback ||= reason
          return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
        end
        pair_array = known([{'class' => 'Array', 'kind' => 'instance', 'array_shape' => 'unknown'}])
        callback_in = {0 => known([bound]), 1 => pair_array}
        callback_chain = chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => "method-proc:#{key}",
          'lexical_unknown' => true, 'native_callback_repeated' => true}]
        callback = invoke(target_id, callback_in, callback_chain, depth + 1, world, heap: heap)
        reason = "IREP #{id} pc #{ins['pc']}: repeated Hash callback through Method#to_proc lacks a verified fixed-point summary (callback world #{fact_key(callback['world'] || unknown('dispatch_world', 'callback has no NORMAL outcome'))})"
        @query_fallback ||= reason
        return [receiver, unknown('dispatch_world', reason), heap_unknown(reason)]
      end
      target = @records.fetch(child)
      enter = target.fetch('instructions', []).first
      spec = enter && enter['op'] == 'ENTER' ? enter.fetch('args', [nil])[0] : nil
      required = spec.is_a?(Integer) ? (spec >> 18) & 31 : nil
      optional = spec.is_a?(Integer) ? (spec >> 13) & 31 : nil
      if required.nil? || optional.nil? || required > 2 || optional != 0 || closure['block_lambda'] || closure['capture_unknown'] ||
          (closure['capture_audit'] && closure.dig('capture_audit', 'status') != 'exact')
        reason = "IREP #{id} pc #{ins['pc']}: callback block argument destructuring/arity is unsupported"
        @query_fallback ||= reason
        return [unknown('type', reason), unknown('dispatch_world', reason), heap_unknown(reason)]
      end
      self_fact = closure.fetch('block_self', unknown('type', 'block defining self is missing'))
      context = {irep: child, self: self_fact, captured_env: closure.fetch('captured_env', {}),
        capture_sources: closure.fetch('capture_sources', {}), lexical_block: closure['lexical_block'],
        lexical_abi: closure['lexical_abi'], lexical_depth: closure['lexical_depth'], lambda: false}
      callback_chain = chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => "block:#{child}", 'lexical_unknown' => true}]
      callback_in = {0 => self_fact, -1 => known([{'class' => 'NilClass', 'kind' => 'instance'}])}
      callback_in[-2] = closure['lexical_block'] if closure['lexical_block']
      pair_array = known([{'class' => 'Array', 'kind' => 'instance', 'array_shape' => 'unknown'}])
      if required + optional <= 1
        callback_in[1] = pair_array if required.positive?
      else
        callback_in[1] = unknown('type', 'Hash#each pair key is unknown')
        callback_in[2] = unknown('type', 'Hash#each pair value is unknown') if required + optional >= 2
      end
      callback = invoke(child, callback_in, callback_chain, depth + 1, world, context, heap: heap)
      # A single pass establishes callback reachability and context-specific
      # captures, but cannot summarize arbitrary repetition or heap effects.
      reason = "IREP #{id} pc #{ins['pc']}: repeated Hash callback lacks a verified fixed-point summary (callback world #{fact_key(callback['world'] || unknown('dispatch_world', 'callback has no NORMAL outcome'))})"
      @query_fallback ||= reason
      [receiver, unknown('dispatch_world', reason), heap_unknown(reason)]
    end

    def invalidate_hash_shapes!(regs, escaped_facts = regs.values)
      tokens = escaped_facts.flat_map { |fact| fact['values'].filter_map { |value| value['hash_shape_token'] } }.uniq
      return if tokens.empty?
      regs.transform_values! do |fact|
        next fact unless fact['values'].any? { |value| tokens.include?(value['hash_shape_token']) && value['hash_shape'] == 'empty' }
        {'values' => fact['values'].map do |value|
          tokens.include?(value['hash_shape_token']) && value['hash_shape'] == 'empty' ? value.merge('hash_shape' => 'unknown') : value
        end, 'unknowns' => fact['unknowns']}
      end
    end

    def forget_hash_shapes(fact)
      return fact unless fact['values'].any? { |value| value['hash_shape_token'] }
      {'values' => fact['values'].map { |value| value.key?('hash_shape_token') ? value.merge('hash_shape' => 'unknown') : value },
       'unknowns' => fact['unknowns']}
    end

    def native_hash_initialize_safe?(klass)
      return false if @snapshot.fetch('method_native_aliases', {}).any? { |key, _| key.end_with?('#initialize') && constant_ancestors(klass).include?(key.split('#', 2).first) }
      constant_ancestors(klass).none? do |ancestor|
        row = @classes[ancestor] || {}
        Array(row['undefined_methods']).include?('initialize') || Array(row['removed_native_methods']).include?('initialize')
      end
    end

    def call_argc(op, args)
      return 0 if %w[SEND0 SSEND0].include?(op)
      return args.length == 2 && args[1].is_a?(Integer) && args[1].between?(0, 14) ? args[1] : nil if op == 'BLKCALL'
      count = args[2]
      count.is_a?(Integer) && count < 15 ? count : nil
    end

    # MRuby emits BLKCALL only for fixed positional yields with fewer than 15
    # arguments. Its two-byte ABI uses B as a direct count (not SEND's packed
    # positional/keyword count), and codegen switches splat/keyword yields to
    # SEND. Refuse malformed register windows even when the callback ignores
    # an absent argument; otherwise an incomplete call could look closed.
    def blkcall_register_layout_supported?(record, ins, argc, regs)
      args = ins.fetch('args', [])
      base = args[0]
      nregs = record['nregs']
      return false unless args.length == 2 && base.is_a?(Integer) && base >= 0 &&
        argc.is_a?(Integer) && argc.between?(0, 14) && nregs.is_a?(Integer) && base + argc < nregs
      (0..argc).all? { |offset| regs.key?(base + offset) }
    end

    def dispatch(receiver, method, world)
      @last_lookup_unknown = false
      @last_dispatch_partial = false
      @last_dispatch_reason = nil
      @last_dispatch_receiver_bindings = {}
      return @by_selector.fetch(method, []) unless receiver['unknowns'].empty? && world['unknowns'].empty? && !receiver['values'].empty?
      targets = []
      missing_values = []
      unknown_values = []
      receiver['values'].each do |value|
        found = lookup_receiver(value, method)
        if found == :unknown_lookup
          unknown_values << value
        else
          mapped = found.filter_map do |key|
            target_id = @dispatch_methods[key]
            next unless target_id
            binding_key = [key, target_id]
            (@last_dispatch_receiver_bindings[binding_key] ||= []) << value
            [key, target_id]
          end
          if mapped.empty?
            missing_values << value
          else
            targets.concat(mapped)
          end
        end
      end
      targets = targets.uniq
      unless targets.empty? || (missing_values.empty? && unknown_values.empty?)
        @last_lookup_unknown = true
        @last_dispatch_partial = true
        cause = if missing_values.any?
          'one or more receiver values has no saved lookup target; method_missing/native behavior remains unresolved'
        else
          'one or more receiver values crosses an alias/native/undef lookup barrier'
        end
        @last_dispatch_reason = "#{cause} (#{missing_values.length + unknown_values.length} unresolved value(s))"
      end
      if targets.empty? && unknown_values.any?
        @last_lookup_unknown = true
        @last_dispatch_reason = 'all possible receiver values cross an alias/native/undef lookup barrier'
      end
      targets
    end

    # SUPER is bound to the active saved method entry, not merely the IREP
    # number. The full-direct runtime walks receiver ancestors after that
    # entry's owner while preserving the requested selector, arguments, and
    # current block.
    def invoke_super(record, ins, regs, incoming, chain, depth, world, heap, context_key, normal_path_only)
      id = record.fetch('id')
      args = ins.fetch('args', [])
      active_key = chain.last&.fetch('target', nil)
      owner, selector = active_key.to_s.split('#', 2)
      receiver = regs.fetch(0) { unknown('type', 'SUPER self is absent') }
      argc_word = args[1]
      count = argc_word.is_a?(Integer) ? argc_word & 15 : nil
      reason = nil
      bindings = []
      if !active_key || !selector || @methods[active_key] != id ||
          @snapshot.fetch('method_closures', {}).key?(active_key) ||
          saved_method_original_name(active_key) != selector ||
          receiver['unknowns'].any? || receiver['values'].empty? || world['unknowns'].any?
        reason = "IREP #{id} pc #{ins['pc']}: SUPER lacks a unique active method/receiver/world context"
      elsif !count || count >= 15 || argc_word != count
        reason = "IREP #{id} pc #{ins['pc']}: packed/rest/keyword SUPER arguments are unsupported"
      else
        receiver['values'].each do |value|
          candidate, error = super_mapping(value, owner, selector, id)
          if error
            reason ||= "IREP #{id} pc #{ins['pc']}: #{error}"
          else
            bindings << [candidate, value]
          end
        end
      end
      targets = bindings.map { |(key, _target_id), _value| key }.uniq.sort
      site = {'irep' => id, 'pc' => ins['pc'], 'method' => selector || 'SUPER',
        'call_context' => chain, 'receiver_values' => receiver['values'],
        'receiver_unknowns' => receiver['unknowns'], 'candidate_target_mappings' => targets,
        'dispatch_unknowns' => reason ? [{'kind' => 'dispatch_world', 'reason' => reason}] : [],
        'world_in' => world, 'world_effect' => nil,
        'call_context_id' => Digest::SHA256.hexdigest([id, chain, context_key].to_json)[0, 16],
        'receiver_fact_digest' => Digest::SHA256.hexdigest(fact_key(receiver).to_json)[0, 16],
        'world_fact_digest' => Digest::SHA256.hexdigest(fact_key(world).to_json)[0, 16],
        'dispatch_kind' => 'implicit SUPER'}
      site['normal_path_only'] = true if normal_path_only
      return {'unknown' => true, 'reason' => reason, 'site' => site} if reason

      returned = nil
      returned_world = nil
      returned_heap = nil
      outcomes = []
      bindings.each do |(key, target_id), target_receiver|
        unless @records.key?(target_id)
          reason = "IREP #{id} pc #{ins['pc']}: SUPER mapping #{key} has no saved IREP"
          break
        end
        invocation_in = {0 => known([target_receiver])}
        count.times do |n|
          invocation_in[n + 1] = regs.fetch(args[0] + n + 1) { unknown('type', "IREP #{id} pc #{ins['pc']}: SUPER argument #{n + 1} register is missing") }
        end
        invocation_in[-1] = incoming.fetch(-1) { unknown('type', 'SUPER current block is unknown') }
        child_chain = chain + [{'irep' => id, 'pc' => ins['pc'], 'target' => key}]
        child_chain.last['normal_path_only'] = true if normal_path_only
        out = invoke(target_id, invocation_in, child_chain, depth + 1, world, heap: heap)
        variants = Array(out['outcomes'])
        variants.each do |variant|
          if variant['family'] == 'NORMAL'
            returned = query_join(returned, variant['value'])
            returned_world = query_join(returned_world, variant['world'])
            returned_heap = heap_accumulate(returned_heap, variant['heap'])
          elsif variant['family'] == 'RAISE' || variant['family'] == 'UNKNOWN'
            outcomes << variant
          end
        end
      end
      if reason
        site['dispatch_unknowns'] = [{'kind' => 'dispatch_world', 'reason' => reason}]
        return {'unknown' => true, 'reason' => reason, 'site' => site}
      end
      site['world_out'] = returned_world || unknown('dispatch_world', 'SUPER target has no modeled normal result')
      normal_outcome = returned && {'family' => 'NORMAL', 'value' => returned,
        'world' => site['world_out'], 'heap' => returned_heap}
      all_outcomes = [normal_outcome, *outcomes].compact
      {'unknown' => false, 'value' => returned,
        'world' => site['world_out'], 'heap' => returned_heap,
        'outcomes' => all_outcomes, 'site' => site}
    end

    def super_mapping(value, owner, selector, active_id)
      return [nil, 'SUPER receiver is not a known instance or class'] unless %w[instance hash array string class].include?(value['kind']) && value['class']
      object = value['object_id'].is_a?(Integer) && @objects[value['object_id']]
      return [nil, 'SUPER receiver singleton ancestry is not modeled'] if object && object['singleton_class']
      start_owner = value['kind'] == 'class' ? "SingletonClass:#{value['class']}" : value['class']
      ancestry, ancestry_error = super_ancestor_sequence(start_owner)
      return [nil, ancestry_error] if ancestry_error
      return [nil, 'SUPER receiver ancestor chain is empty'] if ancestry.empty?
      positions = ancestry.each_index.select { |index| ancestry[index] == owner }
      return [nil, 'active SUPER owner is not unique in receiver ancestors'] unless positions.one?
      ancestry.drop(positions.first + 1).each do |ancestor|
        row = @classes[ancestor]
        return [nil, "SUPER ancestor metadata is missing for #{ancestor}"] unless row
        return [nil, "SUPER lookup crosses undef barrier at #{ancestor}##{selector}"] if Array(row['undefined_methods']).include?(selector)
        return [nil, "SUPER lookup crosses native alias barrier at #{ancestor}##{selector}"] if @snapshot.fetch('method_native_aliases', {}).key?(ancestor + '#' + selector)
        return [nil, "SUPER lookup reaches unmodeled native barrier at #{ancestor}##{selector}"] if Array(row['native_methods']).include?(selector) && !Array(row['removed_native_methods']).include?(selector)
        key = ancestor + '#' + selector
        next unless @methods.key?(key)
        target_id = @methods[key]
        return [nil, "SUPER target #{key} does not match exact saved IREP"] unless target_id.is_a?(Integer) && @records.key?(target_id)
        return [nil, "SUPER target #{key} has a saved closure environment"] if @snapshot.fetch('method_closures', {}).key?(key)
        return [[key, target_id], nil]
      end
      [nil, "SUPER target #{owner}##{selector} is not found after active owner"]
    end

    def saved_method_original_name(key)
      names = @snapshot.fetch('method_definition_names', {}).merge(@snapshot.fetch('saved_method_original_names', {}))
      names.key?(key) ? names[key] : key.split('#', 2).last
    end

    # Mirrors vm_object_append_ancestors: prepends, the owner, includes, then
    # the superclass. The query rejects cycles, missing metadata, and any
    # duplicate rather than guessing which runtime mixin occurrence wins.
    def super_ancestor_sequence(owner)
      result = []
      active = Set.new
      error = nil
      append = lambda do |name, depth|
        if depth > 128 || active.include?(name)
          error ||= "SUPER ancestor cycle/depth limit at #{name}"
          next
        end
        row = @classes[name]
        unless row
          error ||= "SUPER ancestor metadata is missing for #{name}"
          next
        end
        active << name
        Array(row['prepends']).each { |mixin| append.call(mixin, depth + 1) }
        if result.include?(name)
          error ||= "SUPER ancestry contains duplicate owner #{name}"
        else
          result << name
        end
        Array(row['includes']).each { |mixin| append.call(mixin, depth + 1) }
        parent_id = row['super']
        parent = if parent_id
          @classes.find { |_candidate, metadata| metadata['id'] == parent_id }&.first
        end
        if parent_id && !parent
          error ||= "SUPER parent class metadata is missing for #{name} (#{parent_id})"
        elsif parent
          append.call(parent, depth + 1)
        end
        active.delete(name)
      end
      append.call(owner, 0)
      [error ? [] : result, error]
    end

    def lookup_receiver(value, method)
      if value['kind'] == 'class'
        singleton = "SingletonClass:#{value['class']}"
        return lookup(singleton, method) if @classes.key?(singleton) && lookup(singleton, method) != []
        return lookup('Class', method)
      end
      object = value['object_id'] && @objects[value['object_id']]
      singleton = object && object['singleton_class']
      return lookup(singleton, method) if singleton && lookup(singleton, method) != []
      lookup(value['class'], method)
    end

    def enter_status(spec, incoming)
      return 'argument ENTER layout is unsupported' unless spec.is_a?(Integer)
      mandatory = (spec >> 18) & 31
      optional = (spec >> 13) & 31
      block_flag = spec & 1
      return 'argument ENTER keyword/rest/post layout is unsupported' unless spec == ((mandatory << 18) | (optional << 13) | block_flag)
      supplied = incoming.keys.count { |slot| slot.is_a?(Integer) && slot.positive? }
      return 'argument ENTER arity is outside runtime bounds' unless supplied >= mandatory && supplied <= mandatory + optional
      :supported
    end

    def normalize_loose_block_arguments(record, incoming)
      enter = record.fetch('instructions', []).first
      spec = enter && enter['op'] == 'ENTER' ? enter.fetch('args', [nil])[0] : nil
      return [incoming, 'block target has no modeled ENTER'] unless spec.is_a?(Integer)
      mandatory = (spec >> 18) & 31
      optional = (spec >> 13) & 31
      block_flag = spec & 1
      # Loose Proc/block calls discard extra positional values and supply nil
      # for missing required formals. Restrict this to the plain positional
      # ENTER encoding: optional/rest/post/keyword/destructure layouts need
      # the VM argument binder and stay open.
      return [incoming, 'block target ENTER has optional/rest/post/keyword/destructure layout'] unless
        spec == (mandatory << 18) && optional.zero? && block_flag.zero?
      positional = incoming.keys.select { |slot| slot.is_a?(Integer) && slot.positive? }.sort
      return [incoming, 'block positional argument slots are not contiguous'] unless positional == (1..positional.length).to_a
      mandatory.times do |index|
        incoming[index + 1] ||= known([{'class' => 'NilClass', 'kind' => 'instance'}])
      end
      incoming.keys.select { |slot| slot.is_a?(Integer) && slot.positive? && slot > mandatory }.each do |slot|
        incoming.delete(slot)
      end
      [incoming, nil]
    end

    def lookup(owner, method, seen = [])
      return [] unless owner && !seen.include?(owner)
      seen = seen + [owner]
      row = @classes[owner] || {}
      row.fetch('prepends', []).each do |ancestor|
        found = lookup(ancestor, method, seen); return found if found == :unknown_lookup || !found.empty?
      end
      key = "#{owner}##{method}"
      return :unknown_lookup if @core_methods.key?(key) && !@methods.key?(key) && !core_mapping_available?(key)
      return [key] if @dispatch_methods.key?(key) && core_mapping_available?(key)
      return :unknown_lookup if Array(row['undefined_methods']).include?(method)
      return :unknown_lookup if @snapshot.fetch('method_native_aliases', {}).key?(key)
      return :unknown_lookup if Array(row['native_methods']).include?(method) && !Array(row['removed_native_methods']).include?(method)
      row.fetch('includes', []).each do |ancestor|
        found = lookup(ancestor, method, seen); return found if found == :unknown_lookup || !found.empty?
      end
      parent = @classes.find { |_name, metadata| metadata['id'] == row['super'] }&.first
      lookup(parent, method, seen)
    end

    # core_methods is a fallback inventory, not an authority that bypasses
    # snapshot lookup barriers. App methods remain higher priority via
    # @dispatch_methods; a core-only row is usable only when the same owner
    # and selector have no closure/AOT/alias/undef/removal contradiction.
    def core_mapping_available?(key)
      return true if @methods.key?(key)
      return false unless @core_methods.key?(key)
      owner, selector = key.split('#', 2)
      return false unless owner && selector && @records.key?(@core_methods[key])
      return false if @snapshot.fetch('method_closures', {}).key?(key) ||
        @snapshot.fetch('aot_lookup_methods', {}).key?(key) ||
        @snapshot.fetch('method_native_aliases', {}).key?(key)
      ancestry, error = validated_lookup_ancestry(owner)
      return false if error
      ancestry.none? do |ancestor|
        row = @classes[ancestor] || {}
        Array(row['undefined_methods']).include?(selector) ||
          Array(row['removed_native_methods']).include?(selector)
      end
    end

    def native_result(method, receiver, id, ins, world, chain)
      if method == 'dup' && native_dup_selected_fact?(receiver, world)
        # Runtime vm_object_copy preserves ordinary class on normal return;
        # callback return values are ignored, but callback status/effects are not.
        return known(receiver['values'].map do |value|
          allocation = Digest::SHA256.hexdigest([id, ins['pc'], chain, heap_identity(value)].to_json)[0, 20]
          value.reject { |key, _| %w[object_id allocation_id].include?(key) }.merge('fresh_instance' => true, 'frozen' => false, 'allocation_id' => allocation)
        end)
      end
      unknown('type', "native #{method} return/callback contract is not modeled at IREP #{id} pc #{ins['pc']}")
    end

    def native_dup_heap(heap, source, result, id, ins, chain)
      return heap_unknown('native dup receiver/result identity is ambiguous') unless source['unknowns'].empty? && result['unknowns'].empty? && source['values'].length == result['values'].length
      return heap_unknown('native dup site may repeat under a loop') if ([id] + chain.filter_map { |entry| entry['irep'] }).any? { |irep| irep_has_backedge?(irep) }
      updated = heap_copy(heap)
      source['values'].zip(result['values']).each do |old_value, new_value|
        old_id = heap_identity(old_value); new_id = heap_identity(new_value)
        return heap_unknown('native dup identity is unavailable') unless old_id && new_id
        updated['fields'].to_a.each do |(identity, field), fact|
          updated['fields'][[new_id, field]] = fact if identity == old_id
        end
        object = old_value['object_id'].is_a?(Integer) && @objects[old_value['object_id']]
        if object
          object.fetch('ivars', {}).each do |field, encoded|
            next unless field.is_a?(String) && field.match?(/\A@[A-Za-z_]\w*\z/)
            key = [old_id, field]
            next if updated['fields'].key?(key)
            updated['fields'][[new_id, field]] = snapshot_field_fact(encoded)
          end
        end
      end
      updated
    end

    # Kernel#method performs lookup and allocates a Method wrapper; it does not
    # execute the selected method body. Only exact saved mappings are modeled.
    def native_method_factory_selected?(receiver, name_fact, world, argc:)
      return false unless argc == 1 && receiver['unknowns'].empty? && name_fact['unknowns'].empty? &&
        world['unknowns'].empty? && receiver['values'].length == 1 && name_fact['values'].length == 1
      name = name_fact['values'].first
      return false unless name['class'] == 'Symbol' && name['literal'].is_a?(String)
      value = receiver['values'].first
      return false unless value['kind'] == 'instance' && value['class'] && (value['object_id'] || value['fresh_instance'])
      return false unless selected_native_owner(value, 'method', 'Kernel') && public_dispatch_entry?('Kernel', 'method')
      !resolve_method_value_target(receiver, name['literal'], world).nil?
    end

    def selected_native_owner(value, selector, expected_owner)
      object = value['object_id'] && @objects[value['object_id']]
      start = if value['kind'] == 'class'
        singleton = @classes.dig(value['class'], 'singleton_class') || "SingletonClass:#{value['class']}"
        @classes.key?(singleton) ? singleton : 'Class'
      else
        object && object['singleton_class'] || value['class']
      end
      selected = lookup_selected(start, selector, [])
      selected == [expected_owner, :native]
    end

    # Mirror runtime dispatch from generic_runtime.wat::$vm_send: it asks
    # vm_lookup before running generated builtins. vm_object_parity.wat's
    # vm_object_lookup searches prepends, owner entries/native barriers,
    # includes, the native-class barrier, then parents. String/Integer to_s
    # are explicit owner barriers; Nil/Bool scalar text and Array/Hash
    # inspection are generated builtin fallbacks after saved lookup. Array/Hash
    # conversion uses vm_inspect_native and can invoke callbacks. Explicit
    # row-native entries still occupy their owner's lookup position.
    def lookup_selected(owner, selector, seen)
      return nil unless owner && !seen.include?(owner)
      seen = seen + [owner]
      row = @classes[owner] || {}
      row.fetch('prepends', []).each do |ancestor|
        result = lookup_selected(ancestor, selector, seen)
        return result if result
      end
      key = "#{owner}##{selector}"
      orphan_closure = @snapshot.fetch('method_closures', {}).key?(key) && !@dispatch_methods.key?(key)
      orphan_aot = @snapshot.fetch('aot_lookup_methods', {}).key?(key) && !@dispatch_methods.key?(key)
      return [owner, :blocked] if orphan_closure || orphan_aot
      return [owner, :blocked] if @core_methods.key?(key) && !@methods.key?(key) && !core_mapping_available?(key)
      return [owner, :saved] if @dispatch_methods.key?(key) && core_mapping_available?(key)
      return [owner, :blocked] if Array(row['undefined_methods']).include?(selector)
      return [owner, :blocked] if @snapshot.fetch('method_native_aliases', {}).key?(key)
      scalar_owner_native = selector == 'to_s' && %w[String Integer NilClass TrueClass FalseClass Array Hash].include?(owner)
      if Array(row['native_methods']).include?(selector) || METHOD_VALUE_NATIVE_ENTRIES.fetch(owner, []).include?(selector)
        return Array(row['removed_native_methods']).include?(selector) ? [owner, :blocked] : [owner, :native]
      end
      # vm_object_parity.rb installs the seven builtin to_s methods as native
      # owner barriers. vm_object_parity.wat checks that owner tier after
      # prepend/local saved/undef/alias entries but before included modules or
      # parents. Container execution can still be callback-bearing, so this
      # selects lookup only; it does not close Array/Hash conversion effects.
      if scalar_owner_native
        return [owner, :blocked] if Array(row['removed_native_methods']).include?(selector)
        return [owner, :native]
      end
      row.fetch('includes', []).each do |ancestor|
        result = lookup_selected(ancestor, selector, seen)
        return result if result
      end
      parent = @classes.find { |_name, metadata| metadata['id'] == row['super'] }&.first
      inherited = lookup_selected(parent, selector, seen)
      return inherited if inherited
      nil
    end

    def build_method_value_fact(receiver, name_fact, id, ins, world)
      name = name_fact['values'].first['literal']
      resolved = resolve_method_value_target(receiver, name, world)
      unless resolved
        reason = "IREP #{id} pc #{ins['pc']}: method(:#{name}) does not resolve to one exact saved mapping"
        @query_fallback ||= reason
        return unknown('dispatch_world', reason)
      end
      key, target_id = resolved
      owner, selector = key.split('#', 2)
      bound_receiver = receiver['values'].first.reject { |field, _| %w[hash_shape hash_shape_token].include?(field) }
      known([{'class' => 'Method', 'kind' => 'method_value',
        'method_value' => {'bound' => true, 'receiver' => bound_receiver,
          'owner' => owner, 'selector' => selector, 'target_key' => key,
          'target_irep' => target_id}}])
    end

    def resolve_method_value_target(receiver, name, world)
      mappings = dispatch(receiver, name, world)
      return nil unless !@last_lookup_unknown && mappings.length == 1
      key, target_id = mappings.first
      return nil unless target_id.is_a?(Integer) && @records[target_id]
      return nil if @snapshot.fetch('method_closures', {}).key?(key)
      [key, target_id]
    end

    def native_method_call_selected?(receiver, method, world, argc:)
      return false unless argc && receiver['unknowns'].empty? && world['unknowns'].empty? && !receiver['values'].empty?
      receiver['values'].all? { |value| value['kind'] == 'method_value' && valid_method_descriptor?(value['method_value']) } &&
        lookup_selected('Method', method, []) == ['Method', :native] && public_dispatch_entry?('Method', method)
    end

    def native_method_proc_call_selected?(receiver, method, world, argc:)
      return false unless argc && receiver['unknowns'].empty? && world['unknowns'].empty? && !receiver['values'].empty?
      receiver['values'].all? { |value| value['kind'] == 'method_proc' && valid_method_descriptor?(value['method_value']) } &&
        lookup_selected('Proc', method, []) == ['Proc', :native] && public_dispatch_entry?('Proc', method)
    end

    def native_block_given_selected?(receiver, world, incoming, block_context, chain, op)
      return false unless %w[SSEND SSEND0].include?(op)
      return false if block_context || chain.empty? || receiver['unknowns'].any? || world['unknowns'].any? || receiver['values'].empty?
      current_irep = chain.last['target']
      return false unless current_irep.is_a?(String) && !@snapshot.fetch('method_closures', {}).key?(current_irep)
      no_block = incoming[-1]
      return false unless no_block && no_block['unknowns'].empty? && no_block['values'].one? && no_block['values'].first['class'] == 'NilClass'
      kernel = @classes['Kernel'] || {}
      return false unless kernel['builtin'] && !kernel['reopened']
      return false if @snapshot.fetch('aot_lookup_methods', @methods).keys.any? { |key| key.end_with?('#block_given?') }
      receiver['values'].all? { |value| selected_native_owner(value, 'block_given?', 'Kernel') }
    end

    def native_object_class_selected?(receiver, world)
      receiver['unknowns'].empty? && world['unknowns'].empty? && !receiver['values'].empty? &&
        receiver['values'].all? do |value|
          supported = if value['kind'] == 'instance'
            value['class'].is_a?(String) && (value['object_id'] || value['fresh_instance'])
          elsif value['kind'] == 'class'
            value['class'].is_a?(String)
          else
            false
          end
          supported && selected_native_owner(value, 'class', 'Kernel') && public_dispatch_entry?('Kernel', 'class')
        end
    end

    def public_dispatch_entry?(owner, selector)
      visibility = @snapshot.fetch('method_visibility', {})[owner + '#' + selector]
      visibility.nil? || visibility == 'public'
    end

    def method_value_call_targets(receiver)
      descriptors = receiver['values'].map { |value| value['method_value'] }
      return [] if descriptors.any?(&:nil?)
      descriptors.filter_map do |descriptor|
        key = descriptor['target_key']; target = descriptor['target_irep']
        [key, target] if descriptor['bound'] && key && target.is_a?(Integer) && @methods[key] == target && @records[target]
      end.uniq
    end

    def method_value_call_bindings(receiver)
      receiver['values'].map do |value|
        descriptor = value['method_value']
        return [] unless valid_method_descriptor?(descriptor)
        key = descriptor['target_key']; target = descriptor['target_irep']; bound_receiver = descriptor['receiver']
        [key, target, known([bound_receiver])]
      end
    end

    def valid_method_descriptor?(descriptor)
      return false unless descriptor.is_a?(Hash) && descriptor['bound'] && descriptor['receiver'].is_a?(Hash)
      key = descriptor['target_key']; target = descriptor['target_irep']
      key.is_a?(String) && target.is_a?(Integer) && @methods[key] == target && @records[target] &&
        !@snapshot.fetch('method_closures', {}).key?(key)
    end

    def build_method_proc_fact(receiver, id, ins)
      descriptors = receiver['values'].map { |value| value['method_value'] }
      if descriptors.any? { |descriptor| !valid_method_descriptor?(descriptor) }
        reason = "IREP #{id} pc #{ins['pc']}: Method#to_proc has a non-exact bound target in its input union"
        @query_fallback ||= reason
        return unknown('type', reason)
      end
      return known(descriptors.map { |descriptor| {'class' => 'Proc', 'kind' => 'method_proc', 'method_value' => descriptor} })
    end

    def method_value_call_receiver(receiver)
      values = receiver['values'].filter_map { |value| value.dig('method_value', 'receiver') }
      return unknown('type', 'Method value has no exact bound receiver') if values.length != receiver['values'].length
      known(values)
    end

    def native_dup_selected_fact?(receiver, world)
      receiver['unknowns'].empty? && world['unknowns'].empty? && !receiver['values'].empty? &&
        receiver['values'].all? { |value| value['kind'] == 'instance' && native_dup_selected?(value) }
    end

    def native_dup_world_effect(receiver, world)
      callback_overridden = receiver['values'].any? do |value|
        owner_ancestors(value['class']).any? do |ancestor|
          %w[initialize_dup initialize_copy].any? do |selector|
            lookup(ancestor, selector) != [] || @snapshot.fetch('method_native_aliases', {}).key?(ancestor + '#' + selector)
          end
        end
      end
      callback_overridden ? unknown('dispatch_world', 'native dup callback can execute saved Ruby/native alias code') : world
    end

    def native_dup_selected?(value)
      owner = value['class']
      object = value['object_id'] && @objects[value['object_id']]
      return false unless owner && @classes.key?(owner)
      return false if %w[Array Hash String Range Enumerator Mutex].include?(owner)
      return false unless lookup(owner, 'dup') == []
      singleton = object && object['singleton_class']
      return false if singleton && lookup(singleton, 'dup') != []
      if singleton
        owner_ancestors(singleton).each do |ancestor|
          return false if Array(@classes.dig(ancestor, 'undefined_methods')).include?('dup')
          return false if @snapshot.fetch('method_native_aliases', {}).key?(ancestor + '#dup')
        end
      end
      aliases = @snapshot.fetch('method_native_aliases', {})
      owner_ancestors(owner).each do |ancestor|
        return false if Array(@classes.dig(ancestor, 'undefined_methods')).include?('dup')
        return false if aliases.key?(ancestor + '#dup')
        return false if Array(@classes.dig(ancestor, 'native_methods')).include?('dup')
      end
      true
    end

    def owner_ancestors(owner)
      result = []; queue = [owner]
      until queue.empty?
        name = queue.shift
        next unless name && !result.include?(name)
        result << name
        row = @classes[name] || {}
        queue.concat(Array(row['prepends']) + Array(row['includes']))
        queue << @classes.find { |_candidate, metadata| metadata['id'] == row['super'] }&.first
      end
      result
    end
  end
end
