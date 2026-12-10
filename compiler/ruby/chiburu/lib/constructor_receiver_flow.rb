# frozen_string_literal: true
require 'set'
require_relative 'callable_body_closure'
require_relative 'handler_free_prefix'
require_relative 'receiver_dispatch_context'
require_relative 'native_self_class_result'
require_relative 'generic_reachability'
require_relative 'fact_effects'
require_relative 'rbs_normal_return_contracts'
require_relative 'method_entry_name_flow'
require_relative 'fresh_array_hashcat_name_flow'
require_relative 'opcode_register_effects'
require_relative 'positional_sequence'
require_relative 'rbs_generic_bindings'
require_relative 'rbs_instance_return_types'

module ChiburuPrototype
  # A bounded, intraprocedural provenance analysis for the receiver at direct
  # `.new` sends. It supplies candidate facts only; it does not prove that a
  # send dispatches to native Class#new or authorize body/mapping deletion.
  class ConstructorReceiverFlow
    VERSION = 'constructor-receiver-flow-v147'.freeze
    MAX_CLASSREF_CANDIDATES = 64
    SENDS = GenericReachability::SENDS.freeze
    WORLD_MUTATION_OPS = GenericReachability::MUTABLE_WORLD.freeze
    WORLD_MUTATION_SELECTORS = %w[
      eval class_eval module_eval instance_eval instance_exec class_exec module_exec
      const_get const_set const_missing remove_const autoload require require_relative load
      define_method define_singleton_method alias_method remove_method undef_method
      include prepend extend attr_reader attr_writer attr_accessor module_function
    ].freeze
    SEND_OPS = %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    # These instructions may enter Ruby code through implicit dispatch or a
    # runtime helper. If this IREP owns a child closure, that code can invoke a
    # saved child and mutate captured locals through SETUPVAR. Keep the set in
    # sync with GenericReachability's implicit selector inventory, and include
    # the generic hash/rescue helpers whose WAT paths can call user methods.
    CALLBACK_BARRIER_OPS = (SEND_OPS + GenericReachability::IMPLICIT.keys + %w[
      CALL SUPER EXEC CLASS MODULE TCLASS SCLASS CORECALL CORESELF
      FIXEDCALL FIXEDSELF FIXEDCALLB FIXEDSELFB HASH HASHADD HASHCAT RESCUE
    ]).uniq.freeze
    # Opcodes whose first operand names a destination register. Unknown or
    # malformed opcodes fail the whole record closed below. For opcodes whose
    # destination may also be an input, replacing its old fact with TOP is
    # conservative.
    DEST_A_OPS = %w[
      LOADL LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4
      LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADSELF LOADTRUE
      LOADFALSE GETGV GETSV GETIV GETCV GETCONST GETMCNST GETUPVAR GETIDX GETIDX0 SETIDX
      SSEND SSEND0 SSENDB SEND SEND0 SENDB BLKCALL SUPER ARGARY KEY_P KARG
      EXCEPT RESCUE MATCHERR BLKPUSH ADD ADDI SUB SUBI ADDILV SUBILV MUL DIV EQ LT LE GT
      GE ARRAY ARRAY2 ARYCAT ARYPUSH ARYSPLAT AREF ASET APOST INTERN SYMBOL STRING
      STRCAT HASH HASHADD HASHCAT LAMBDA BLOCK METHOD OCLASS CLASS MODULE EXEC DEF
      TDEF SDEF SCLASS TCLASS
    ].freeze
    PRESERVE_OPS = %w[
      NOP JMP JMPIF JMPNOT JMPNIL JMPUW ENTER KEYEND RAISEIF DEBUG
      RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK STOP CALL ALIAS UNDEF
      SETGV SETSV SETIV SETCV SETCONST SETMCNST SETUPVAR
    ].freeze

    Fact = Struct.new(:state, :classrefs, :excludes_class_constructor, :reason, :symbol_names, :symbols_nullable, :scalar_kinds, :instance_type, keyword_init: true) do
      def with_instance_type(type)
        copy = dup
        copy.instance_type = type
        copy.freeze
      end
      def self.top(excludes_class_constructor: false, reason: nil)
        new(state: 'top'.freeze, classrefs: nil,
          excludes_class_constructor: excludes_class_constructor == true,
          reason: reason&.to_s&.freeze).freeze
      end

      def self.definitely_not_classref(reason: nil)
        new(state: 'definitely_not_classref'.freeze, classrefs: [].freeze,
          excludes_class_constructor: true, reason: reason&.to_s&.freeze).freeze
      end

      def self.exact_classrefs(names, reason: nil)
        values = names.to_a.uniq.sort
        return definitely_not_classref(reason: reason) if values.empty?
        new(state: 'exact_classrefs'.freeze, classrefs: values.freeze,
          excludes_class_constructor: !values.include?('Class'),
          reason: reason&.to_s&.freeze).freeze
      end

      def self.immutable_symbols(names, nullable: false)
        values = names.to_a.uniq.sort
        return top if (values.empty? && !nullable) || values.length > MAX_CLASSREF_CANDIDATES ||
          !values.all? { |n| n.is_a?(String) && !n.empty? }
        new(state: 'definitely_not_classref'.freeze, classrefs: [].freeze,
          excludes_class_constructor: true, symbol_names: values.map { |n| n.dup.freeze }.freeze, symbols_nullable: nullable == true).freeze
      end

      # A finite union of class objects and immediate scalar kinds. Keep this
      # distinct from exact_classrefs: nil/Symbol must retain ordinary lookup,
      # missing hooks and overrides, and cannot be used as a constant owner.
      def self.classrefs_or_scalars(names, kinds:, reason: nil)
        names = names.to_a.uniq.sort
        kinds = kinds.to_a.uniq.sort
        return top(reason: 'invalid finite ClassRef/scalar union') unless
          names.length <= MAX_CLASSREF_CANDIDATES && names.all? { |n| n.is_a?(String) && !n.empty? } &&
          !kinds.empty? && (kinds - %w[nil symbol]).empty?
        new(state: 'classrefs_or_scalars'.freeze, classrefs: names.freeze,
          scalar_kinds: kinds.freeze, excludes_class_constructor: !names.include?('Class'),
          reason: reason&.to_s&.freeze).freeze
      end

      def classrefs_or_scalars? = state == 'classrefs_or_scalars'

      def finite_lookup_parts
        return [classrefs, []] if exact_classrefs?
        return [classrefs, scalar_kinds] if classrefs_or_scalars?
        return unless symbol_names
        [[], (symbol_names.empty? ? [] : ['symbol']) + (symbols_nullable == true ? ['nil'] : [])]
      end

      def exact_classrefs? = state == 'exact_classrefs'
      def definitely_not_classref? = state == 'definitely_not_classref'
      def top? = state == 'top'

      def excludes_class_constructor? = excludes_class_constructor == true

      def argument_type
        return {'classrefs'=>classrefs} if exact_classrefs?
        return {'instance_type'=>instance_type} if instance_type
        return {'non_classref'=>true} if definitely_not_classref?
        nil
      end

      def to_h
        {'state'=>state, 'classrefs'=>classrefs,
          'excludes_class_constructor'=>excludes_class_constructor?,
          'reason'=>reason, 'symbol_names'=>symbol_names, 'symbols_nullable'=>symbols_nullable == true,
          'scalar_kinds'=>scalar_kinds, 'instance_type'=>instance_type&.to_h}
      end

      def join(other)
        joined = join_physical(other)
        type = instance_type&.join(other.instance_type) if other.is_a?(Fact)
        type ? joined.with_instance_type(type) : joined
      end

      def join_physical(other)
        return Fact.top(reason: 'invalid receiver fact join') unless other.is_a?(Fact)
        if symbol_names && other.symbol_names
          return Fact.immutable_symbols(symbol_names + other.symbol_names, nullable: symbols_nullable == true || other.symbols_nullable == true)
        end
        left = finite_lookup_parts; right = other.finite_lookup_parts
        if left && right && (classrefs_or_scalars? || other.classrefs_or_scalars? ||
            exact_classrefs? != other.exact_classrefs?)
          return Fact.classrefs_or_scalars(left[0] + right[0], kinds: left[1] + right[1])
        end
        excludes = excludes_class_constructor? && other.excludes_class_constructor?
        if exact_classrefs? && other.exact_classrefs?
          names = (classrefs + other.classrefs).uniq
          return Fact.top(excludes_class_constructor: excludes,
            reason: 'finite ClassRef candidate limit exceeded') if names.length > MAX_CLASSREF_CANDIDATES
          return Fact.exact_classrefs(names)
        end
        return Fact.definitely_not_classref if definitely_not_classref? && other.definitely_not_classref?
        return Fact.top(excludes_class_constructor: excludes) if top? || other.top?
        # A class-reference candidate joined with a non-ClassRef value is an
        # unknown mixed value, while the exact Class constructor can still be
        # excluded if both incoming paths exclude it.
        Fact.top(excludes_class_constructor: excludes,
          reason: 'ClassRef and non-ClassRef paths meet')
      end
    end

    Result = Struct.new(:irep_id, :new_sites, :stability_breakers, :complete,
      :fallback_reason, :constant_world_stable, :noncallback_constant_sites, :dispatch_sites,
      :callback_reference_preservations,
      keyword_init: true) do
      def complete? = complete == true
      def to_h
        {'irep_id'=>irep_id, 'new_sites'=>new_sites.map do |site|
            converted = site.dup
            %w[receiver_fact first_argument_fact].each do |key|
              converted[key] = converted[key].to_h if converted[key].is_a?(Fact)
            end
            converted
          end,
          'stability_breakers'=>stability_breakers,
          'complete'=>complete?, 'fallback_reason'=>fallback_reason,
          'constant_world_stable'=>constant_world_stable == true,
          'noncallback_constant_sites'=>Array(noncallback_constant_sites),
          'callback_reference_preservations'=>Array(callback_reference_preservations),
          'selection_authorized'=>false, 'retention_authorized'=>false}
      end
    end

    def initialize(snapshot, source_profile: nil, runtime_bound: false,
        setupvar_targets: nil, setupvar_targets_complete: false, rbs_normal_returns: nil)
      @rbs_normal_returns = rbs_normal_returns
      @rbs_type_contracts = rbs_normal_returns&.type_contracts
      @snapshot = snapshot.is_a?(Hash) ? snapshot : {}
      ireps = @snapshot['ireps']
      @records = {}
      @records_valid = ireps.is_a?(Array) && ireps.all? do |record|
        valid = record.is_a?(Hash) && record['id'].is_a?(Integer) && !@records.key?(record['id'])
        @records[record['id']] = record if valid
        valid
      end
      @classes = @snapshot['classes'].is_a?(Hash) ? @snapshot['classes'] : {}
      @objects = {}
      objects = @snapshot['objects']
      @objects_valid = objects.is_a?(Array) && objects.all? do |object|
        valid = object.is_a?(Hash) && object['id'].is_a?(Integer) && !@objects.key?(object['id'])
        @objects[object['id']] = object if valid
        valid
      end
      @methods = @snapshot['methods'].is_a?(Hash) ? @snapshot['methods'] : {}
      @core_methods = @snapshot['core_methods'].is_a?(Hash) ? @snapshot['core_methods'] : {}
      @dispatch_methods = @core_methods.merge(@methods)
      @receiver_dispatch_context = ReceiverDispatchContext.new(@snapshot)
      @callable_body_closure = CallableBodyClosure.new('ireps'=>ireps.is_a?(Array) ? ireps : [])
      @classrefs_by_object_id = {}
      @class_graph_valid = @receiver_dispatch_context.metadata_complete?
      # OCLASS precision is valid only when this flow was created inside a
      # runtime-bound audit with a freshly reverified source profile. The
      # profile pins the active GenericGenerator/VmObjectParity emitter and
      # runtime, including OCLASS's direct use of the Object class catalog.
      @runtime_source_profile_verified = runtime_bound == true &&
        FactEffects.valid_source_profile?(source_profile) &&
        FactEffects.verify_source_profile(source_profile)
      current_targets, current_census_complete = current_setupvar_census
      @setupvar_targets = current_targets
      @setupvar_targets_complete = setupvar_targets_complete == true &&
        current_census_complete && valid_setupvar_targets?(setupvar_targets) &&
        canonical_setupvar_targets(setupvar_targets) == canonical_setupvar_targets(current_targets)
      @self_fact_survives_callbacks = @runtime_source_profile_verified && @setupvar_targets_complete &&
        snapshot_contains_no_published_frame?
    rescue StandardError
      @records ||= {}
      @records_valid = false
      @classes ||= {}
      @objects ||= {}
      @objects_valid = false
      @methods ||= {}
      @core_methods ||= {}
      @dispatch_methods ||= {}
      @receiver_dispatch_context ||= ReceiverDispatchContext.new({'classes'=>{}})
      @callable_body_closure ||= CallableBodyClosure.new('ireps'=>[])
      @classrefs_by_object_id ||= {}
      @class_graph_valid = false
      @runtime_source_profile_verified = false
      @setupvar_targets = nil
      @setupvar_targets_complete = false
      @self_fact_survives_callbacks = false
    end

    def top_fact(reason: nil) = Fact.top(reason: reason)

    # Convert a saved mapping owner into the only self fact this pass uses:
    # an owner-ancestry constraint. It does not infer exact self identity.
    def self_fact_for_mapping(mapping)
      return Fact.top(reason: 'invalid mapping owner') unless mapping.is_a?(String) && mapping.include?('#')
      owner = mapping.split('#', 2).first
      self_fact_for_owner(owner)
    rescue StandardError
      Fact.top(reason: 'mapping self context failed closed')
    end

    def self_fact_for_context(context)
      return Fact.top(reason: 'unbound self context') unless context.is_a?(ReceiverDispatchContext::Bound)
      self_fact_for_owner(context.anchor)
    rescue StandardError
      Fact.top(reason: 'owner context failed closed')
    end

    def self_fact_for_owner(owner)
      return Fact.top(reason: 'class lookup graph is incomplete') unless
        @class_graph_valid && owner.is_a?(String) && @classes.key?(owner)
      bound = ReceiverDispatchContext::Bound.new(kind: 'owner_ancestor'.freeze, anchor: owner.freeze).freeze
      owners = @receiver_dispatch_context.possible_lookup_owners(bound)
      class_owners = exact_class_constructor_lookup_owners
      return Fact.top(reason: 'class constructor lookup ancestry is incomplete') unless owners && class_owners
      # The saved mapping proves that this owner is somewhere on self's lookup
      # ancestry. If it cannot occur on the unique `Class` ClassRef's complete
      # lookup ancestry, self cannot be that exact constructor receiver.
      excludes = !class_owners.include?(owner)
      Fact.top(excludes_class_constructor: excludes,
        reason: 'mapped self has owner-ancestry context only')
    rescue StandardError
      Fact.top(reason: 'owner ancestry proof failed closed')
    end

    # Candidate lookup roots for ordinary instances allocated by `.new` on an
    # exact ClassRef. The returned set includes every validated superclass,
    # prepend, and include owner; it does not choose a winner.
    def instance_lookup_owners(classref_name)
      return unless @class_graph_valid && classref_name.is_a?(String)
      return unless @classes.key?(classref_name)
      # The runtime generic ClassRef allocator can also receive a module.
      # Restrict its initialize lookup to that module's actual ancestry,
      # rather than treating it as every class in the snapshot. Require an
      # explicit RBS nominal declaration checked against the current graph.
      if @classes.dig(classref_name, 'module') == true
        return unless @rbs_normal_returns&.type_contracts&.hierarchy_receipt(@snapshot, classref_name)
      elsif @rbs_normal_returns&.type_contracts&.hierarchy_declared?(classref_name)
        return unless @rbs_normal_returns.type_contracts.hierarchy_receipt(@snapshot, classref_name)
      end
      owners = constant_ancestors(classref_name)
      owners && Set.new(owners).freeze
    rescue StandardError
      nil
    end

    def initialize_candidate_owners(fact)
      fact = normalize_fact(fact)
      return unless fact&.exact_classrefs?
      sets = fact.classrefs.map { |name| instance_lookup_owners(name) }
      return if sets.any?(&:nil?)
      sets.reduce(Set.new) { |all, owners| all | owners }.freeze
    rescue StandardError
      nil
    end

    # Candidate owners for a ClassRef used as a receiver, such as
    # `Foo.inherited`: the named singleton chain plus Class's ordinary method
    # chain. This remains a may-owner superset without selecting a winner.
    def singleton_lookup_owners(classref_name)
      return unless @class_graph_valid && classref_name.is_a?(String) && @classes.key?(classref_name)
      row = @classes.fetch(classref_name)
      singleton = row['singleton_class'] || "SingletonClass:#{classref_name}"
      return unless singleton.is_a?(String) && @classes.key?(singleton) && @classes.key?('Class')
      singleton_owners = constant_ancestors(singleton)
      class_owners = constant_ancestors('Class')
      return unless singleton_owners && class_owners
      (Set.new(singleton_owners) | Set.new(class_owners)).freeze
    rescue StandardError
      nil
    end

    def analyze_irep(irep_id, mapping: nil, self_fact: nil, constants_stable: false, self_classref_names: nil, preserve_classref_locals: false, first_argument_context: nil, ordinary_method_entry: false, instance_new_result: nil)
      record = @records[irep_id]
      return fallback_result(irep_id, nil, 'IREP catalog is malformed or duplicated', constants_stable) unless
        @records_valid && record
      entry_self_fact = normalize_fact(self_fact) || (mapping ? self_fact_for_mapping(mapping) : Fact.top(reason: 'raw or closure entry'))
      fallback = validate_context(record, mapping, entry_self_fact)
      return fallback_result(irep_id, record, fallback, constants_stable) if fallback

      @callback_reference_profile = nil
      @callback_reference_preservations = []
      cfg = @callable_body_closure.analyze_record(record)
      handler_region = nil
      if cfg.complete?
        indices = cfg.reachable_indices
      else
        handler_region = HandlerFreePrefix.new(@snapshot).analyze(record)
        return fallback_result(irep_id, record,
          "callable CFG is incomplete: #{cfg.fallback_reason}; site prefix unavailable: #{handler_region.failure_reason}",
          constants_stable) unless handler_region.valid?
        indices = handler_region.reachable_indices.to_a
      end
      instructions = record.fetch('instructions')
      entry_symbol = entry_symbol_fact(record, first_argument_context)
      entry_arguments = entry_argument_facts(record, first_argument_context,
        ordinary_method_entry: ordinary_method_entry)
      keyword_facts = entry_keyword_facts(record, mapping)
      if indices.empty?
        return Result.new(irep_id: irep_id, new_sites: [].freeze,
          stability_breakers: [].freeze, complete: cfg.complete?,
          fallback_reason: cfg.complete? ? nil :
            "handler-bearing IREP; no validated normal-entry site precedes pc #{handler_region.boundary_pc}",
          constant_world_stable: constants_stable == true).freeze
      end
      by_pc = if handler_region
        handler_region.by_pc.dup
      else
        instructions.each_with_index.to_h { |instruction, index| [instruction.fetch('pc'), index] }
      end
      by_pc[record.fetch('ilen')] = instructions.length
      successors = if handler_region
        handler_region.successors
      else
        built = {}
        indices.each do |index|
          edge_result = @callable_body_closure.send(:successors, record, index, by_pc)
          return fallback_result(irep_id, record, 'validated CFG successor lookup failed', constants_stable) if edge_result[:error]
          built[index] = edge_result.fetch(:indices).select { |target| indices.include?(target) }
        end
        built
      end

      nregs = record['nregs']
      return fallback_result(irep_id, record, 'register table is malformed', constants_stable) unless
        nregs.is_a?(Integer) && nregs.positive? && nregs <= 65_535
      start = Array.new(nregs) { Fact.top(reason: 'unknown argument or local register') }
      start[0] = entry_self_fact
      has_children = !record.fetch('children').empty?
      incoming = {0=>start}
      queue = [0]
      queued = Set[0]
      new_sites = {}
      dispatch_sites = {}
      stability_breakers = {}
      constant_sites = {}
      iterations = 0
      iteration_limit = [indices.length * (MAX_CLASSREF_CANDIDATES + 8), 20_000].min

      while (index = queue.shift)
        queued.delete(index)
        iterations += 1
        return fallback_result(irep_id, record, 'receiver provenance worklist budget exceeded', constants_stable) if iterations > iteration_limit
        state = incoming.fetch(index)
        instruction = instructions.fetch(index)
        op = instruction.fetch('op')
        args = instruction.fetch('args')
        return fallback_result(irep_id, record, "malformed register operands at pc #{instruction['pc']}", constants_stable) unless
          valid_register_operands?(record, op, args, nregs)

        if SENDS.include?(op)
          selector = record.fetch('symbols', [])[args[1]]
          unless selector.is_a?(String) && selector.valid_encoding?
            return fallback_result(irep_id, record, "malformed selector at pc #{instruction['pc']}", constants_stable)
          end
          if SENDS.include?(op)
            receiver = op.start_with?('SSEND') ? state.fetch(0) : state.fetch(args[0])
            argc = %w[SEND0 SSEND0].include?(op) ? 0 : args[2]
            positional = argc & 15
            first_argument = if positional.positive? && positional < 15
              state.fetch(args[0] + 1, Fact.top(reason: 'first argument register is missing'))
            else
              Fact.top(reason: positional == 0 ? 'no first argument' : 'splat or unknown first argument')
            end
            site = {'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op},
              'selector'=>selector, 'implicit_self'=>op.start_with?('SSEND'),
              'receiver_fact'=>receiver,
              'first_argument_fact'=>first_argument, 'argc'=>positional,
              'packed_argc'=>argc,
              'positional_sequence'=>argc.between?(0,14) ? PositionalSequence.new(
                prefix:(1..positional).map { |n| state[args[0]+n]&.argument_type },
                length:positional) : nil,
              'block_send'=>%w[SENDB SSENDB].include?(op),
              'constant_world_premise'=>constants_stable == true ?
                'initially_stable_snapshot_constants' : 'disabled',
              'direct_static'=>true}
            receipt = handler_region&.site_receipt(instruction.fetch('pc'))
            site['site_scope'] = receipt if receipt
            key = [irep_id, instruction.fetch('pc'), op]
            dispatch_sites[key] = dispatch_sites.key?(key) ? merge_site_fact(dispatch_sites[key], site) : site
            new_sites[key] = dispatch_sites[key] if selector == 'new'
          end
          if WORLD_MUTATION_SELECTORS.include?(selector)
            stability_breakers[[irep_id, instruction.fetch('pc'), op]] = {
              'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op},
              'selector'=>selector, 'reason'=>'reachable method or constant world mutator'}
          end
        elsif op == 'SUPER'
          # SUPER changes the lookup start, never the receiver: use the R0
          # fact at this instruction, after all preceding callback effects.
          key = [irep_id, instruction.fetch('pc'), op]
          site = {'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op},
            'selector'=>nil, 'implicit_self'=>true, 'receiver_fact'=>state.fetch(0),
            'first_argument_fact'=>Fact.top(reason: 'SUPER arguments tracked separately')}
          receipt = handler_region&.site_receipt(instruction.fetch('pc'))
          site['site_scope'] = receipt if receipt
          dispatch_sites[key] = dispatch_sites.key?(key) ? merge_site_fact(dispatch_sites[key], site) : site
        elsif WORLD_MUTATION_OPS.include?(op)
          stability_breakers[[irep_id, instruction.fetch('pc'), op]] = {
            'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op},
            'selector'=>nil, 'reason'=>'reachable method or constant world mutation opcode'}
        end

        output = transfer(record, instruction, state, constants_stable: constants_stable == true)
        if op == 'GETIV' && constants_stable == true && entry_self_fact.instance_type && mapping && @rbs_type_contracts
          generic = RbsGenericBindings.new(@rbs_type_contracts, classes: @classes)
          type = generic.field(entry_self_fact.instance_type, mapping.split('#',2).first, record.fetch('symbols')[args[1]])
          output[args[0]] = Fact.top(reason: 'per-value RBS generic field substitution').with_instance_type(type) if type
        end
        entry_arguments.each { |register, fact| output[register] = fact } if op == 'ENTER'
        if op == 'ENTER' && entry_symbol
          type = entry_arguments[1]&.instance_type
          output[1] = type ? entry_symbol.with_instance_type(type) : entry_symbol
        end
        output[args[0]] = keyword_facts[args[1]] if op == 'KARG' && keyword_facts.key?(args[1])
        # The explicit API contract applies on normal return, after callback
        # register effects. It does not erase the callee's effects or edges.
        declared_return = rbs_return_at(record, instruction, state,
          constants_stable: constants_stable == true)
        if %w[GETCONST GETMCNST].include?(op)
          key = [instruction.fetch('pc'), op]
          resolved = output.fetch(args[0])
          row = if constants_stable == true && resolved.exact_classrefs?
            {'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op}.freeze,
              'resolved_classrefs'=>resolved.classrefs,
              'constant_world_stable'=>true,
              'normal_lookup_callback_excluded'=>true}.freeze
          end
          # A later wider incoming state must revoke the exemption. A nil
          # observation is sticky; worklist iteration never grants a site
          # permission that failed on an earlier incoming path.
          constant_sites[key] = if constant_sites.key?(key) && constant_sites[key].nil?
            nil
          else
            row
          end
        end
        if op == 'GETMCNST' && output.fetch(args[0]).top? &&
            !qualified_lookup_excludes_ruby_callback?(state.fetch(args[0]), record.fetch('symbols')[args[1]], constants_stable: constants_stable)
          stability_breakers[[irep_id, instruction.fetch('pc'), op]] = {
            'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op},
            'selector'=>'const_missing', 'reason'=>'reachable GETMCNST may miss and invoke const_missing'}
        end
        if has_children && CALLBACK_BARRIER_OPS.include?(op)
          # Any call may invoke a saved child closure. A child can write an
          # enclosing local through SETUPVAR, so ordinary register facts
          # expire. A source-bound SETUPVAR census can preserve only a
          # post-transfer R0 fact: callbacks cannot reassign Ruby `self`, and
          # the census must rule out malformed bytecode writing that slot.
          output = clear_after_callback(output, record, instruction: instruction,
            preserve_classrefs: preserve_classref_locals == true && constants_stable == true)
        elsif has_children && %w[GETCONST GETMCNST].include?(op) && output.fetch(args[0]).top?
          output = clear_after_callback(output, record,
            reason: 'unresolved constant lookup may call back')
        end
        if constants_stable == true && op == 'SSEND0' && selector == 'class' &&
            !instruction.key?('core_fixed') && !instruction.key?('core_operation') &&
            self_classref_names.is_a?(Array) && !self_classref_names.empty? &&
            self_classref_names.all? { |name| @classes.key?(name) }
          # The caller binds this normal-return intrinsic to the current
          # native implementation and rules out every class override.
          output[args[0]] = Fact.exact_classrefs(self_classref_names)
        end
        output[args[0]] = declared_return if declared_return
        if @rbs_type_contracts && constants_stable == true && %w[SEND SEND0 SSEND SSEND0].include?(op) &&
            receiver.instance_type && argc.between?(0,14)
          bound = @receiver_dispatch_context.for_instance_type(receiver.instance_type)
          @instance_returns ||= RbsInstanceReturnTypes.new(@snapshot, types: @rbs_type_contracts)
          contract = @instance_returns.call_return(bound, selector, positional_count: argc)
          if contract
            generic = RbsGenericBindings.new(@rbs_type_contracts, classes: @classes)
            type = generic.method_return(contract.first, receiver.instance_type,
              (1..argc).map { |n| state[args[0]+n]&.instance_type })
            output[args[0]] = Fact.top(reason: 'trusted RBS generic normal return').with_instance_type(type) if type
          end
        end
        if instance_new_result && constants_stable == true && SEND_OPS.include?(op) && selector == 'new'
          actuals = argc.between?(0,14) && (1..argc).map { |n| state[args[0]+n]&.instance_type }
          type = actuals && instance_new_result.call(receiver, actuals, instruction)
          output[args[0]] = Fact.definitely_not_classref(reason: 'source-bound ordinary native instance construction').with_instance_type(type) if type
        end
        successors.fetch(index, []).each do |target|
          edge_output = refine_symbol_edge(record, index, target, output, successors)
          joined = incoming.key?(target) ? join_registers(incoming.fetch(target), edge_output) : edge_output
          next if register_states_equal?(incoming[target], joined)
          incoming[target] = joined
          unless queued.include?(target)
            queue << target
            queued << target
          end
        end
      end

      # A handler-bearing IREP remains globally incomplete. Still scan the
      # complete body for method/constant world changes so a prefix site can
      # never consume a snapshot ClassRef graph when a later handler/suffix
      # path can mutate that graph.
      if handler_region
        instructions.each do |instruction|
          op = instruction.fetch('op')
          args = instruction.fetch('args')
          if WORLD_MUTATION_OPS.include?(op)
            stability_breakers[[irep_id, instruction.fetch('pc'), op]] ||= {
              'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op},
              'selector'=>nil, 'reason'=>'whole-body method or constant world mutation opcode'}
          elsif SENDS.include?(op)
            selector = record.fetch('symbols', [])[args.fetch(1)]
            unless selector.is_a?(String) && selector.valid_encoding?
              return fallback_result(irep_id, record,
                "malformed selector at pc #{instruction['pc']} prevents whole-body stability census",
                constants_stable)
            end
            if WORLD_MUTATION_SELECTORS.include?(selector)
              stability_breakers[[irep_id, instruction.fetch('pc'), op]] ||= {
                'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op},
                'selector'=>selector,
                'reason'=>'whole-body reachable method or constant world mutator candidate'}
            end
          end
        end
      end

      ordered_sites = new_sites.values.sort_by { |row| [row.dig('site','pc'), row.dig('site','op')] }
      Result.new(irep_id: irep_id, new_sites: ordered_sites.freeze,
        callback_reference_preservations: @callback_reference_preservations.uniq.freeze,
        dispatch_sites: dispatch_sites.values.sort_by { |row| row.dig('site','pc') }.freeze,
        stability_breakers: stability_breakers.values.sort_by { |row| [row.dig('site','pc'), row.dig('site','op')] }.freeze,
        complete: cfg.complete?,
        fallback_reason: cfg.complete? ? nil :
          "handler-bearing IREP; only validated sites before pc #{handler_region.boundary_pc} are analyzed",
        constant_world_stable: constants_stable == true,
        noncallback_constant_sites: constant_sites.values.compact.sort_by do |row|
          [row.dig('site','pc'), row.dig('site','op')]
        end.freeze).freeze
    rescue StandardError, SystemStackError => error
      fallback_result(irep_id, record, "receiver provenance failed closed: #{error.class}", constants_stable)
    end

    private

    def entry_keyword_facts(record, mapping)
      return {} unless mapping && @rbs_normal_returns && @runtime_source_profile_verified
      aspec = MethodEntryNameFlow.send(:enter_aspec, record)
      return {} unless aspec
      spec = ClosureValues::PositionalEntry.decode(aspec)
      return {} unless spec[:keywords].positive? && spec[:no_block].zero?
      record.fetch('instructions').each_with_object({}) do |instruction, facts|
        next unless instruction['op'] == 'KARG'
        dest, sym = instruction['args']
        next unless dest.is_a?(Integer) && dest.positive? && dest < record['nlocals'] &&
          sym.is_a?(Integer) && sym >= 0 && sym < record.fetch('symbols').length
        row = @rbs_normal_returns.type_contracts.finite_keyword_symbols(mapping, record['symbols'][sym])
        facts[sym] = Fact.immutable_symbols(row[:names], nullable: row[:nullable]) if row
      end
    rescue StandardError
      {}
    end

    # Symbols are truthy. A nullable finite domain can be refined on each
    # branch. An immediately preceding MOVE with no alternate entry proves
    # the tested copy and its source still hold the same physical value.
    def refine_symbol_edge(record, index, target, state, successors)
      instruction = record['instructions'][index]
      return state unless %w[JMPIF JMPNOT JMPNIL].include?(instruction['op'])
      return state unless successors.fetch(index, []).length == 2
      reg = instruction['args'][0]; fact = state[reg]
      return state unless fact&.symbol_names && fact.symbols_nullable == true
      taken = target != index + 1
      truthy = instruction['op'] == 'JMPIF' ? taken : !taken
      names = truthy ? fact.symbol_names : []
      return state if truthy && names.empty?
      refined = Fact.immutable_symbols(names, nullable: !truthy)
      output = state.dup; output[reg] = refined
      previous = index.positive? && record['instructions'][index - 1]
      if previous && previous['op'] == 'MOVE' && previous['args'][0] == reg &&
          successors.select { |_from, targets| targets.include?(index) }.keys == [index - 1]
        output[previous['args'][1]] = refined
      end
      output
    end

    # Bind caller value types to required formals. This is a per-invocation
    # environment, not an invariant for every invocation of this IREP. Proc
    # autosplat, optional/rest/post placement and unknown tails are not guessed.
    def entry_argument_facts(record, context, ordinary_method_entry:)
      return {} unless ordinary_method_entry == true && context.is_a?(Hash) &&
        context['argument_type_binding'] == 'fixed_call'
      sequence = context['positional_sequence']
      return {} unless sequence.is_a?(PositionalSequence) && sequence.length.is_a?(Integer)
      aspec = MethodEntryNameFlow.send(:enter_aspec, record)
      return {} unless aspec
      spec = ClosureValues::PositionalEntry.decode(aspec)
      required = spec[:required]
      slots = spec.values_at(:required, :optional, :rest, :post, :keywords, :keyword_rest, :block).sum
      return {} unless spec[:no_block].zero? && required.positive? &&
        sequence.length >= required + spec[:post] &&
        slots < record['nregs'] && slots < record['nlocals']
      (0...required).each_with_object({}) do |index, out|
        value = sequence.prefix[index]
        if value.is_a?(Hash) && value['instance_type'].is_a?(InstanceType)
          type = value['instance_type']
          next unless instance_type_known?(type)
          out[index + 1] = Fact.top(reason: 'caller nominal type; physical ClassRef kind not inferred').with_instance_type(type)
          next
        end
        if value == {'non_classref'=>true}
          out[index + 1] = Fact.definitely_not_classref(reason: 'caller non-ClassRef type bound to required formal')
          next
        end
        next unless value.is_a?(Hash) && value['classrefs'].is_a?(Array) &&
          value['classrefs'].all? { |name| @classes.key?(name) }
        out[index + 1] = Fact.exact_classrefs(value['classrefs'],
          reason: 'caller positional type bound to required formal')
      end
    rescue StandardError
      {}
    end

    def instance_type_known?(type)
      type.alternatives.all? do |row|
        @classes.key?(row['name']) && row['args'].all? { |arg| arg.nil? || instance_type_known?(arg) }
      end
    end

    def entry_symbol_fact(record, context)
      return unless context.is_a?(Hash) && context['present'] == true &&
        context['names'].is_a?(MethodEntryNameFlow::SymbolNameSet)
      aspec = MethodEntryNameFlow.send(:enter_aspec, record)
      return unless aspec
      spec = ClosureValues::PositionalEntry.decode(aspec)
      # Required positional argument 0 is R1, including mixed rest/keyword
      # layouts. Unlike a rest-only prefix it is never packed into an Array.
      slots = spec.values_at(:required, :optional, :rest, :post, :keywords, :keyword_rest, :block).sum
      return unless spec[:required].positive? && spec[:no_block].zero? &&
        slots < record['nregs'] && slots < record['nlocals']
      Fact.immutable_symbols(context['names'].names)
    rescue StandardError
      nil
    end

    def rbs_return_at(record, instruction, state, constants_stable:)
      return unless @rbs_normal_returns && constants_stable
      return if instruction.key?('core_operation') || instruction.key?('core_fixed')
      op = instruction['op']; args = instruction['args']; a = args[0]
      selector = if op == 'GETIDX'
        '[]'
      elsif %w[SEND SSEND].include?(op) && args[2] == 1
        record['symbols'][args[1]]
      end
      return unless selector
      receiver = state[op == 'SSEND' ? 0 : a]
      return unless receiver&.exact_classrefs?
      argument = state[a + 1]
      return if argument&.symbols_nullable == true
      symbol = argument&.symbol_names
      row = @rbs_normal_returns.normal_return(receiver_names: receiver.classrefs,
        selector: selector, symbol_names: symbol, classes: @classes)
      return unless row
      if row['nullable']
        Fact.classrefs_or_scalars(row['classrefs'], kinds: ['nil'],
          reason: 'trusted RBS singleton normal return or nil; nil lookup remains included')
      else
        Fact.exact_classrefs(row['classrefs'], reason: 'trusted RBS singleton normal return')
      end
    end

    def normalize_fact(value)
      return value if value.is_a?(Fact)
      return unless value.is_a?(Hash)
      case value['state']
      when 'exact_classrefs'
        values = value['classrefs']
        return unless values.is_a?(Array) && values.all? { |name| name.is_a?(String) && @classes.key?(name) }
        Fact.exact_classrefs(values)
      when 'definitely_not_classref'
        Fact.definitely_not_classref(reason: value['reason'])
      when 'top'
        Fact.top(excludes_class_constructor: value['excludes_class_constructor'] == true,
          reason: value['reason'])
      end
    rescue StandardError
      nil
    end

    def validate_context(record, mapping, self_fact)
      return 'IREP record is malformed or absent' unless record.is_a?(Hash) && record['id'].is_a?(Integer)
      return 'IREP has malformed instruction, symbol, or pool table' unless
        record['instructions'].is_a?(Array) && record['symbols'].is_a?(Array) && record['pool'].is_a?(Array)
      return 'method map is malformed' unless @methods.is_a?(Hash) && @core_methods.is_a?(Hash)
      return 'self fact is malformed' unless self_fact.is_a?(Fact)
      if mapping
        return 'mapping is malformed' unless mapping.is_a?(String) && mapping.include?('#')
        target = @dispatch_methods[mapping]
        return 'mapping does not point at the requested IREP' unless target == record['id']
      end
      nil
    end

    def fallback_result(irep_id, record, reason, constants_stable)
      sites = []
      if record.is_a?(Hash) && record['instructions'].is_a?(Array)
        record['instructions'].each do |instruction|
          next unless instruction.is_a?(Hash) && SEND_OPS.include?(instruction['op']) &&
            instruction['args'].is_a?(Array) && instruction['args'][1].is_a?(Integer)
          selector = record.fetch('symbols', [])[instruction['args'][1]] rescue nil
          next unless selector == 'new'
          sites << {'site'=>{'irep'=>irep_id,'pc'=>instruction['pc'],'op'=>instruction['op']},
            'selector'=>'new', 'implicit_self'=>instruction['op'].start_with?('SSEND'),
            'receiver_fact'=>Fact.top(reason: reason), 'constant_world_premise'=>'disabled',
            'direct_static'=>true}
        end
      end
      Result.new(irep_id: irep_id, new_sites: sites.freeze, stability_breakers: [].freeze,
        complete: false, fallback_reason: reason.to_s.freeze,
        constant_world_stable: constants_stable == true).freeze
    end

    def merge_site_fact(left, right)
      left.merge('receiver_fact'=>left.fetch('receiver_fact').join(right.fetch('receiver_fact')),
        'positional_sequence'=>left['positional_sequence'] && right['positional_sequence'] &&
          left['positional_sequence'].join(right['positional_sequence']),
        'first_argument_fact'=>left.fetch('first_argument_fact').join(right.fetch('first_argument_fact')))
    end

    def valid_register_operands?(record, op, args, nregs)
      return false unless op.is_a?(String) && args.is_a?(Array) && args.all? { |arg| arg.is_a?(Integer) }
      return false unless CallableBodyClosure::KNOWN_OPCODES.include?(op)
      opcode = Chiburu::OPCODES.find { |name, _format| name == op }
      return false unless opcode # synthetic/core opcodes have no RITE register contract
      expected_arity = {'Z'=>0, 'B'=>1, 'BB'=>2, 'BBB'=>3, 'BS'=>2, 'BSS'=>3, 'S'=>1, 'W'=>1}[opcode[1]]
      return false unless expected_arity && args.length == expected_arity
      return true if PRESERVE_OPS.include?(op)
      if DEST_A_OPS.include?(op)
        return false unless args.length.positive? && register?(args[0], nregs)
      end
      case op
      when 'MOVE' then register?(args.fetch(1, -1), nregs)
      when 'RESCUE' then register?(args[1], nregs)
      when 'GETMCNST' then register?(args[0], nregs)
      when 'SEND', 'SEND0', 'SENDB', 'SSEND', 'SSEND0', 'SSENDB'
        return false unless args[1] >= 0 && register?(args[0], nregs)
        count = %w[SEND0 SSEND0].include?(op) ? 0 : args[2]
        return false unless count.is_a?(Integer) && count.between?(0, 255)
        positional = count & 15
        keywords = (count >> 4) & 15
        inline_count = (positional == 15 ? 1 : positional) +
          (keywords == 15 ? 1 : keywords * 2)
        return false unless (1..inline_count).all? { |offset| register?(args[0] + offset, nregs) }
        if %w[SENDB SSENDB].include?(op)
          return false unless register?(args[0] + inline_count + 1, nregs)
        end
        true
      when 'LOADL'
        args[1] >= 0 && args[1] < record.fetch('pool', []).length
      when 'LOADSYM', 'GETCONST', 'GETMCNST'
        args[-1] >= 0 && args[-1] < record.fetch('symbols', []).length
      when 'STRING'
        args[1] >= 0 && args[1] < record.fetch('pool', []).length
      else
        true
      end
    rescue IndexError
      false
    end

    def register?(value, nregs) = value.is_a?(Integer) && value >= 0 && value < nregs

    def transfer(record, instruction, state, constants_stable:)
      op = instruction.fetch('op')
      args = instruction.fetch('args')
      output = state.dup
      case op
      when 'MOVE'
        output[args[0]] = state.fetch(args[1], Fact.top(reason: 'MOVE source register missing'))
      when 'LOADSELF'
        output[args[0]] = state.fetch(0, Fact.top(reason: 'self register missing'))
      when 'LOADSYM'
        output[args[0]] = Fact.immutable_symbols([record.fetch('symbols')[args[1]]])
        output[args[0]] = output[args[0]].with_instance_type(InstanceType.nominal('Symbol')) if @classes.key?('Symbol')
      when 'LOADNIL'
        output[args[0]] = Fact.immutable_symbols([], nullable: true)
        output[args[0]] = output[args[0]].with_instance_type(InstanceType.nominal('NilClass')) if @classes.key?('NilClass')
      when 'LOADTRUE', 'LOADFALSE', 'LOADI8', 'LOADINEG', 'LOADI__1',
          'LOADI_0', 'LOADI_1', 'LOADI_2', 'LOADI_3', 'LOADI_4', 'LOADI_5',
          'LOADI_6', 'LOADI_7', 'LOADI16', 'LOADI32', 'LOADL', 'STRING'
        output[args[0]] = literal_non_classref?(record, op, args) ?
          Fact.definitely_not_classref(reason: 'literal opcode cannot produce a ClassRef') :
          Fact.top(reason: 'malformed literal operand')
        name = case op
        when 'STRING' then 'String'
        when 'LOADTRUE' then 'TrueClass'
        when 'LOADFALSE' then 'FalseClass'
        when 'LOADL'
          {0=>'String',2=>'String',1=>'Integer',3=>'Integer',7=>'Integer',5=>'Float'}[record.fetch('pool')[args[1]]['type']]
        else 'Integer'
        end
        if name && @classes.key?(name) && output[args[0]].definitely_not_classref?
          output[args[0]] = output[args[0]].with_instance_type(InstanceType.nominal(name))
        end
      when 'ARRAY', 'ARRAY2'
        # Contents can mutate through aliases. Infer only the physical Array
        # class, never an element-type parameter from current contents.
        output[args[0]] = @classes.key?('Array') ?
          Fact.definitely_not_classref.with_instance_type(InstanceType.nominal('Array')) : Fact.top
      when 'GETCONST'
        output[args[0]] = constants_stable ? constant_lookup(record.fetch('symbols')[args[1]]) :
          Fact.top(reason: 'constant world is not stable')
      when 'GETMCNST'
        receiver = state.fetch(args[0], Fact.top(reason: 'GETMCNST receiver register missing'))
        output[args[0]] = constants_stable ? qualified_constant_lookup(receiver, record.fetch('symbols')[args[1]]) :
          Fact.top(reason: 'constant world is not stable')
      when 'OCLASS'
        output[args[0]] = source_bound_object_class_fact
      when 'ENTER'
        output[1..] = Array.new([output.length - 1, 0].max) { Fact.top(reason: 'formal arguments are TOP') }
      when 'RESCUE'
        output[args[1]] = Fact.top(reason: 'RESCUE result is not a ClassRef')
      when 'CALL'
        # OP_CALL invokes the Proc in R0 and returns its value in R0.
        output[0] = Fact.top(reason: 'CALL result overwrites R0')
      when 'APOST'
        output.map! { Fact.top(reason: 'APOST destructuring register effects are not modeled') }
      else
        local_effect = OpcodeRegisterEffects.describe(record, instruction)
        if local_effect.local_normal?
          local_effect.writes.each { |register| output[register] = Fact.top(reason: "unmodeled #{op} result") }
        elsif DEST_A_OPS.include?(op)
          output[args[0]] = Fact.top(reason: "unmodeled #{op} result")
        elsif !PRESERVE_OPS.include?(op)
          # A new opcode or unfamiliar write shape may change any tracked
          # register. Keep the record alive for the caller's full fallback.
          output.map! { Fact.top(reason: "unmodeled #{op} register effects") }
        end
      end
      output
    end

    def clear_after_callback(output, record, reason: 'callback may mutate captured registers',
        instruction: nil, preserve_classrefs: false)
      cleared = Array.new(output.length) { Fact.top(reason: reason) }
      if preserve_classrefs && @self_fact_survives_callbacks && instruction &&
          NativeSelfClassResult.reviewed? &&
          NativeSelfClassResult.declaration.dig('normal_callback_preservation','opcodes').include?(instruction['op']) &&
          !instruction.key?('core_fixed') && !instruction.key?('core_operation')
        destination=instruction['args'][0]
        output.each_with_index do |fact, index|
          next unless index < destination && fact.is_a?(Fact) && (fact.exact_classrefs? || fact.classrefs_or_scalars? || fact.symbol_names || fact.instance_type)
          next if @setupvar_targets.any? { |target, _writer, _pc| target == [record['id'],index] }
          cleared[index]=fact
        end
      end
      if preserve_classrefs && @self_fact_survives_callbacks && instruction && instruction['op'] == 'HASHCAT'
        @callback_reference_profile ||= FreshArrayHashcatNameFlow.source_profile
        destination = instruction['args'][0]
        output.each_with_index do |fact, index|
          next unless index < destination && fact.is_a?(Fact) && (fact.exact_classrefs? || fact.classrefs_or_scalars? || fact.symbol_names)
          next if @setupvar_targets.any? { |target, _writer, _pc| target == [record['id'],index] }
          proof = FreshArrayHashcatNameFlow.prove_callback_reference_slot(
            record: record, instruction: instruction, register: index,
            records: @records, snapshot: @snapshot, expanded_runtime_bound: true,
            candidate_registers: [index], source_profile: @callback_reference_profile)
          next unless proof[:supported]
          cleared[index] = fact
          @callback_reference_preservations << {'site'=>{'irep'=>record['id'],'pc'=>instruction['pc'],'op'=>'HASHCAT'},
            'register'=>index, 'classrefs'=>fact.classrefs, 'symbol_names'=>fact.symbol_names,
            'symbols_nullable'=>fact.symbols_nullable == true,
            'scope'=>'normal return; physical reference only; callback/world effects retained',
            'proof'=>'source-bound reference slot; complete captured-write census; no published frame'}
        end
      end
      self_fact = output[0]
      if cleared[0].top? && @self_fact_survives_callbacks && self_slot_has_no_captured_writer?(record) &&
          self_fact.is_a?(Fact) && self_fact.excludes_class_constructor?
        cleared[0] = Fact.top(excludes_class_constructor: true,
          reason: 'source-bound immutable self slot preserves Class-constructor exclusion')
      end
      cleared
    rescue StandardError
      Array.new(output.length) { Fact.top(reason: 'callback effect proof failed closed') }
    end

    def self_slot_has_no_captured_writer?(record)
      return false unless @setupvar_targets_complete && record.is_a?(Hash) && record['id'].is_a?(Integer)
      @setupvar_targets.none? do |target, _writer, _pc|
        target == [record['id'], 0]
      end
    rescue StandardError
      false
    end

    def valid_setupvar_targets?(targets)
      targets.is_a?(Array) && targets.all? do |row|
        row.is_a?(Array) && row.length == 3 &&
          row[0].is_a?(Array) && row[0].length == 2 &&
          row[0].all? { |value| value.is_a?(Integer) && value >= 0 } &&
          row[1].is_a?(Integer) && row[1] >= 0 &&
          row[2].is_a?(Integer) && row[2] >= 0
      end
    rescue StandardError
      false
    end

    # Recompute the lexical write census against this flow's current snapshot.
    # Selector diagnostics can mutate the snapshot between analyses, so a
    # previously-computed census is usable only when it exactly matches these
    # instruction and child tables.
    def current_setupvar_census
      return [[], false] unless @records_valid && @snapshot['ireps'].is_a?(Array)
      parents = {}
      @records.each_value do |record|
        children = record['children']
        return [[], false] unless children.is_a?(Array) && children.all? do |child_id|
          child_id.is_a?(Integer) && @records.key?(child_id)
        end
        children.each do |child_id|
          if parents.key?(child_id) && parents[child_id] != record['id']
            return [[], false]
          end
          parents[child_id] = record['id']
        end
      end

      targets = []
      @records.each_value do |record|
        instructions = record['instructions']
        return [[], false] unless instructions.is_a?(Array)
        instructions.each do |instruction|
          return [[], false] unless instruction.is_a?(Hash) &&
            instruction['op'].is_a?(String) && instruction['args'].is_a?(Array)
          next unless instruction['op'] == 'SETUPVAR'
          args = instruction['args']
          return [[], false] unless args.is_a?(Array) && args.length == 3 &&
            args.all? { |value| value.is_a?(Integer) && value.between?(0, 255) } &&
            instruction['pc'].is_a?(Integer) && instruction['pc'] >= 0
          target_scope = parents[record['id']]
          args[2].times do
            return [[], false] unless target_scope.is_a?(Integer) && parents.key?(target_scope)
            target_scope = parents[target_scope]
          end
          return [[], false] unless target_scope.is_a?(Integer)
          source_nregs = record['nregs']
          target_record = @records[target_scope]
          target_nregs = target_record.is_a?(Hash) ? target_record['nregs'] : nil
          return [[], false] unless source_nregs.is_a?(Integer) && source_nregs.positive? &&
            args[0] < source_nregs && target_nregs.is_a?(Integer) && target_nregs.positive? &&
            args[1] < target_nregs
          targets << [[target_scope, args[1]], record['id'], instruction['pc']]
        end
      end
      [targets, true]
    rescue StandardError
      [[], false]
    end

    def canonical_setupvar_targets(targets)
      return unless valid_setupvar_targets?(targets)
      targets.map { |target, writer, pc| [target.dup, writer, pc] }
        .sort_by { |target, writer, pc| [target[0], target[1], writer, pc] }
    rescue StandardError
      nil
    end

    def snapshot_contains_no_published_frame?
      objects = @snapshot['objects']
      objects.is_a?(Array) && objects.all? do |object|
        object.is_a?(Hash) && !%w[Frame CallFrame Binding].include?(object['kind'])
      end
    rescue StandardError
      false
    end

    def literal_non_classref?(record, op, args)
      case op
      when 'LOADSYM'
        record.fetch('symbols')[args[1]].is_a?(String)
      when 'LOADL'
        pool = record.fetch('pool')[args[1]]
        pool.is_a?(Hash) && case pool['type']
          when 0, 2 then pool['bytes'].is_a?(String) && pool['bytes'].match?(/\A(?:[0-9a-fA-F]{2})*\z/)
          when 1, 3, 7 then pool['integer'].is_a?(Integer)
          when 5 then pool['float_bits'].is_a?(Integer)
          else false
        end
      when 'STRING'
        pool = record.fetch('pool')[args[1]]
        pool.is_a?(Hash) && [0, 2].include?(pool['type']) &&
          pool['bytes'].is_a?(String) && pool['bytes'].match?(/\A(?:[0-9a-fA-F]{2})*\z/)
      else
        true
      end
    rescue StandardError
      false
    end

    def constant_lookup(name)
      return Fact.top(reason: 'constant world or class graph is unresolved') unless
        name.is_a?(String) && @class_graph_valid && constant_tables_valid?
      return Fact.top(reason: 'GETCONST may resolve a pending autoload') if autoload_may_resolve?(@classes.keys, name)
      # The active WAT GETCONST path resolves from vm_lexical_class and the
      # saved class-owner chain. IREP nesting is not a reliable substitute for
      # that runtime owner. Until both paths share a pinned semantic model,
      # retain every possible saved value for this name across the complete
      # class table. Shadowing can widen the result, but cannot choose a wrong
      # exact value.
      values = @classes.filter_map do |owner, row|
        constants = row.fetch('constants', {})
        next unless constants.key?(name)
        value = constant_value_fact(owner, name, constants[name])
        return Fact.top(reason: "GETCONST #{name} has a dynamic or unsupported saved value") unless value
        value
      end
      values << Fact.exact_classrefs([name], reason: 'generic runtime class-table constant fallback') if @classes.key?(name)
      scalar_constants = @snapshot.fetch('scalar_constants', {})
      return Fact.top(reason: 'scalar constant table is malformed') unless scalar_constants.is_a?(Hash)
      if scalar_constants.key?(name)
        scalar = scalar_constants[name]
        return Fact.top(reason: 'scalar constant value is malformed') unless
          scalar.nil? || scalar.equal?(true) || scalar.equal?(false)
        values << Fact.definitely_not_classref(reason: 'generic runtime scalar constant fallback')
      end
      return Fact.top(reason: "GETCONST #{name} has no saved constant value") if values.empty?
      values.reduce { |left, right| left.join(right) }
    rescue StandardError
      Fact.top(reason: 'GETCONST lookup failed closed')
    end

    # The active VmObjectParity emitter lowers OCLASS through
    # `vm_class_value(object_class)`, and `object_class` reads `cid('Object')`
    # directly from the saved class catalog. Do not model it as a Ruby
    # constant lookup: require the runtime source profile and a unique,
    # validated non-module Object row in the current class graph.
    def source_bound_object_class_fact
      return Fact.top(reason: 'OCLASS runtime semantics are not source-bound') unless
        @runtime_source_profile_verified
      return Fact.top(reason: 'OCLASS class graph is incomplete') unless @class_graph_valid

      row = @classes['Object']
      class_id = row.is_a?(Hash) ? row['id'] : nil
      return Fact.top(reason: 'OCLASS Object class catalog row is malformed') unless
        class_id.is_a?(Integer) && class_id.positive? && !row['module'] && !row['singleton_of']
      return Fact.top(reason: 'OCLASS Object class catalog id is ambiguous') unless
        @classes.count { |_name, candidate| candidate['id'] == class_id } == 1

      Fact.exact_classrefs(['Object'], reason: 'source-bound OCLASS resolves the Object class catalog entry')
    rescue StandardError
      Fact.top(reason: 'OCLASS class catalog lookup failed closed')
    end

    # A qualified lookup may raise without calling Ruby. This does not make
    # its value known: it only excludes a const_missing mutation barrier.
    # Class-row singleton pointers win in the pinned dispatch implementation;
    # require them so object-specific/lazy singleton variants stay unsupported.
    def qualified_lookup_excludes_ruby_callback?(receiver, name, constants_stable:)
      return false unless constants_stable == true && @runtime_source_profile_verified && @class_graph_valid && @objects_valid &&
        receiver.is_a?(Fact) && receiver.exact_classrefs? && name.is_a?(String)
      # Bind the error constructor and all lookup helpers as well as GETMCNST.
      @qualified_callback_source_verified ||= NativeConstantMutationEffects.runtime_source_identity['supported'] == true
      return false unless @qualified_callback_source_verified
      return false if autoload_may_resolve?(@classes.keys, name)
      owners = receiver.classrefs.map do |classref|
        pointer = @classes.dig(classref, 'singleton_class')
        return false unless pointer.is_a?(String) && @classes.key?(pointer)
        singleton_lookup_owners(classref)
      end
      return false if owners.empty? || owners.any?(&:nil?)
      possible = owners.reduce(Set.new, :|)
      %w[methods core_methods method_native_aliases].all? do |field|
        table = @snapshot.fetch(field, {})
        table.is_a?(Hash) && table.all? do |mapping, _value|
          next false unless mapping.is_a?(String) && mapping.include?('#')
          owner, selector = mapping.split('#', 2)
          @classes.key?(owner) && !(selector == 'const_missing' && possible.include?(owner))
        end
      end
    rescue StandardError
      false
    end

    def qualified_constant_lookup(receiver, name)
      return Fact.top(reason: 'GETMCNST has no exact ClassRef receiver') unless receiver.is_a?(Fact) && receiver.exact_classrefs?
      return Fact.top(reason: 'constant world or class graph is unresolved') unless
        name.is_a?(String) && @class_graph_valid && constant_tables_valid?
      facts = receiver.classrefs.map do |owner|
        return Fact.top(reason: 'GETMCNST owner is malformed') unless @classes.key?(owner) && !owner.start_with?('SingletonClass:', 'SingletonObject:')
        row = @classes.fetch(owner)
        ancestors = constant_ancestors(owner)
        return Fact.top(reason: 'GETMCNST ancestry is malformed') unless ancestors
        # vm_object_constant checks the exact receiver owner before walking
        # vm_object_full_ancestors (whose order puts prepends first). Retain
        # all values on both paths as candidates, while keeping the exact
        # owner first only for malformed/removed-entry checks. Never select a
        # winner based on our approximation.
        search = ([owner] + ancestors).uniq
        return Fact.top(reason: 'GETMCNST may resolve a pending autoload') if autoload_may_resolve?(search, name)
        candidates = search.filter_map do |candidate|
          constants = @classes.fetch(candidate).fetch('constants', {})
          next unless constants.key?(name)
          value = constant_value_fact(candidate, name, constants[name])
          return Fact.top(reason: 'GETMCNST has an unsupported saved constant value') unless value
          value
        end
        if row['module'] != true
          candidates << Fact.exact_classrefs([name], reason: 'generic runtime class-table constant fallback') if @classes.key?(name)
          scalar_constants = @snapshot.fetch('scalar_constants', {})
          return Fact.top(reason: 'scalar constant table is malformed') unless scalar_constants.is_a?(Hash)
          if scalar_constants.key?(name)
            scalar = scalar_constants[name]
            return Fact.top(reason: 'scalar constant value is malformed') unless
              scalar.nil? || scalar.equal?(true) || scalar.equal?(false)
            candidates << Fact.definitely_not_classref(reason: 'generic runtime scalar constant fallback')
          end
        end
        candidates.empty? ? nil : candidates.reduce { |left, right| left.join(right) }
      end
      return Fact.top(reason: "GETMCNST #{name} may miss for one receiver") if facts.any?(&:nil?)
      facts.reduce { |left, right| left.join(right) } || Fact.top(reason: 'GETMCNST has no receiver candidates')
    rescue StandardError
      Fact.top(reason: 'GETMCNST lookup failed closed')
    end

    def autoload_may_resolve?(owners, name)
      owner_set = owners.to_set
      loader = @snapshot['source_loader']
      return true if !loader.nil? && !loader.is_a?(Hash)
      rows = if loader.is_a?(Hash) && loader.key?('autoloads')
        loader['autoloads']
      else
        @snapshot.fetch('autoloads', [])
      end
      return true unless rows.is_a?(Array)
      rows.any? do |row|
        return true unless row.is_a?(Hash) && row['owner'].is_a?(String) && row['name'].is_a?(String)
        next false unless row['name'] == name && owner_set.include?(row['owner'])
        # The pinned constant runtime returns an existing owner-table value
        # before any missing-constant path. Captured loader registrations may
        # outlive their initialization load; the registration alone does not
        # override a resolved saved constant. Keep pending/malformed values TOP.
        resolved = @runtime_source_profile_verified &&
          saved_value_fact(@classes.dig(row['owner'], 'constants', name))
        !resolved
      end
    rescue StandardError
      true
    end

    # A signature describes the value, not the existence of a binding or its
    # lookup effects. This is called only after a saved owner-table key was
    # found and pending autoloads were excluded. Verify primitive encoding
    # under the source-bound runtime before using the declared type.
    def constant_value_fact(owner, name, encoded)
      if @runtime_source_profile_verified && @rbs_type_contracts&.constant_integer_type?(owner, name, classes: @classes)
        return unless encoded.is_a?(Integer)
        return Fact.definitely_not_classref(reason: 'RBS Integer constant with validated saved binding')
      end
      saved_value_fact(encoded)
    end

    def saved_value_fact(encoded)
      if encoded.is_a?(Integer) && @runtime_source_profile_verified
        return Fact.definitely_not_classref(reason: 'saved Integer constant cannot be a ClassRef')
      end
      if encoded.is_a?(Hash) && encoded.keys == ['symbol'] && @runtime_source_profile_verified
        id = encoded['symbol']
        symbols = @snapshot['symbols']
        return unless id.is_a?(Integer) && id.positive? && symbols.is_a?(Array)
        rows = symbols.select { |row| row.is_a?(Hash) && row['id'] == id }
        return unless rows.one? && rows.first['name'].is_a?(String) && rows.first['name'].valid_encoding?
        return unless symbols.count { |row| row.is_a?(Hash) && row['name'] == rows.first['name'] } == 1
        return Fact.immutable_symbols([rows.first['name']])
      end
      return unless encoded.is_a?(Hash) && encoded.keys == ['ref'] && encoded['ref'].is_a?(Integer) && @objects_valid
      object = @objects[encoded['ref']]
      return unless object
      if object['kind'] == 'ClassRef'
        name = object['name']
        return unless name.is_a?(String) && @classes.key?(name)
        return Fact.exact_classrefs([name], reason: 'unique saved ClassRef constant')
      end
      if %w[Instance Hash Array String].include?(object['kind'])
        return Fact.definitely_not_classref(reason: 'unique saved non-ClassRef constant')
      end
      nil
    end

    def constant_ancestors(owner, seen = Set.new)
      return [] if !owner || !@classes.key?(owner)
      return nil if seen.include?(owner)
      row = @classes.fetch(owner)
      return nil unless row.is_a?(Hash)
      next_seen = seen.dup.add(owner)
      prepends = row.fetch('prepends', [])
      includes = row.fetch('includes', [])
      return nil unless prepends.is_a?(Array) && includes.is_a?(Array)
      prepended = prepends.flat_map do |name|
        value = constant_ancestors(name, next_seen)
        return nil unless value
        value
      end
      included = includes.flat_map do |name|
        value = constant_ancestors(name, next_seen)
        return nil unless value
        value
      end
      parent_id = row['super']
      parent = if parent_id.nil? || parent_id == 0
        nil
      elsif parent_id.is_a?(Integer)
        matches = @classes.filter_map { |name, entry| name if entry.is_a?(Hash) && entry['id'] == parent_id }
        return nil unless matches.one?
        matches.first
      else
        return nil
      end
      parent_chain = parent ? constant_ancestors(parent, next_seen) : []
      return nil unless parent_chain
      (prepended + [owner] + included + parent_chain).uniq
    rescue StandardError
      nil
    end

    def constant_tables_valid?
      @classes.all? do |_name, row|
        row.is_a?(Hash) && (!row.key?('constants') || row['constants'].is_a?(Hash)) &&
          (!row.key?('module') || [true, false].include?(row['module']))
      end && @snapshot.fetch('scalar_constants', {}).is_a?(Hash) &&
        @snapshot.fetch('scalar_constants', {}).all? do |_name, value|
          value.nil? || value.equal?(true) || value.equal?(false)
        end
    end

    def exact_class_constructor_lookup_owners
      return unless @class_graph_valid && @classes.key?('Class')
      singleton = @classes.dig('Class', 'singleton_class')
      return unless singleton.is_a?(String) && @classes.key?(singleton)
      ordinary = @receiver_dispatch_context.send(:owner_closure, 'Class')
      singleton_chain = @receiver_dispatch_context.send(:owner_closure, singleton)
      return unless ordinary && singleton_chain
      ordinary | singleton_chain
    rescue StandardError
      nil
    end

    def join_registers(left, right)
      return right unless left
      return Array.new([left.length, right.length].max) { Fact.top(reason: 'register width mismatch') } unless left.length == right.length
      left.each_index.map { |index| left[index].join(right[index]) }
    end

    def register_states_equal?(left, right)
      return false unless left && right && left.length == right.length
      left.each_index.all? do |index|
        a = left[index]
        b = right[index]
        [a.state, a.classrefs, a.excludes_class_constructor?, a.symbol_names, a.symbols_nullable == true, a.scalar_kinds, a.instance_type] ==
          [b.state, b.classrefs, b.excludes_class_constructor?, b.symbol_names, b.symbols_nullable == true, b.scalar_kinds, b.instance_type]
      end
    end
  end
end
