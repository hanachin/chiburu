# frozen_string_literal: true

require 'digest'
require 'json'
require 'set'
require_relative 'native_runtime_edge_audit'

module ChiburuPrototype
  # Contextual may-call activation for native selector edges in exact emitted
  # WAT. The result is diagnostic candidate evidence only: root completeness,
  # compiler selection, and retention are deliberately outside this class.
  class NativeContextExecutionClosure
    VERSION = 'native-context-execution-closure-v1'
    DEFAULT_MAX_STEPS = 200_000
    DEFAULT_MAX_CONTEXTS_PER_FUNCTION = 128
    DEFAULT_MAX_FINITE_VALUES = 256
    NATIVE_SELECTOR_CALLEES = %w[$vm_send $vm_lookup $vm_object_hook].freeze
    IREP_REENTRY_CLASSES = %w[direct_irep_reentry aot_generated_indirect_call].freeze
    IREP_EXECUTION_BOUNDARIES = %w[
      $vm_exec $vm_object_exec_method $vm_object_exec_body $vm_resume $vm_object_call_closure
    ].freeze

    class ActivationRejected < StandardError; end

    # Static diagnostics can test the transfer function, but they never create
    # a capability. Only #analyze accepts a source-bound audit Result.
    def self.diagnose(wat:, symbol_ids:, roots:, max_steps: DEFAULT_MAX_STEPS,
                      max_contexts_per_function: DEFAULT_MAX_CONTEXTS_PER_FUNCTION)
      Analyzer.new(wat, symbol_ids, roots,
        max_steps: max_steps,
        max_contexts_per_function: max_contexts_per_function).analyze
    end

    def self.analyze(runtime_edge_audit:, generator:, snapshot:, roots:,
                     max_steps: DEFAULT_MAX_STEPS,
                     max_contexts_per_function: DEFAULT_MAX_CONTEXTS_PER_FUNCTION)
      audit_class = ChiburuPrototype.const_get(:NativeRuntimeEdgeAudit, false)::Result
      unless runtime_edge_audit.instance_of?(audit_class)
        raise ActivationRejected, 'only an in-process NativeRuntimeEdgeAudit::Result is accepted'
      end
      unless runtime_edge_audit.coverage_complete?
        raise ActivationRejected, 'native edge audit coverage is incomplete'
      end
      unless runtime_edge_audit.respond_to?(:emitted_symbol_ids)
        raise ActivationRejected, 'source-bound audit Result does not expose its final emitted symbol table'
      end
      emitted_wat = runtime_edge_audit.emitted_wat
      unless runtime_edge_audit.validate_for_compiler_context(
        generator: generator, snapshot: snapshot, emitted_wat: emitted_wat)
        raise ActivationRejected, 'native audit Result did not validate against the exact compiler context'
      end
      symbol_ids = runtime_edge_audit.emitted_symbol_ids
      unless symbol_ids.instance_of?(Hash) && symbol_ids.frozen?
        raise ActivationRejected, 'final emitted symbol table must be an immutable in-process Hash'
      end
      report = Analyzer.new(emitted_wat, symbol_ids, roots,
        max_steps: max_steps,
        max_contexts_per_function: max_contexts_per_function).analyze
      Result.send(:new, token: ISSUANCE_TOKEN,
        runtime_edge_audit: runtime_edge_audit, generator: generator,
        snapshot: snapshot, roots: roots, report: report)
    rescue NativeRuntimeEdgeAudit::AuditRejected => error
      raise ActivationRejected, "source-bound audit validation failed: #{error.class}"
    end

    class Result
      attr_reader :version, :report

      def initialize(token:, runtime_edge_audit:, generator:, snapshot:, roots:, report:)
        raise ActivationRejected, 'invalid in-process issuance token' unless
          token.equal?(NativeContextExecutionClosure.const_get(:ISSUANCE_TOKEN, false))
        audit_class = ChiburuPrototype.const_get(:NativeRuntimeEdgeAudit, false)::Result
        raise ActivationRejected, 'Result must be bound to an exact NativeRuntimeEdgeAudit::Result' unless
          runtime_edge_audit.instance_of?(audit_class)
        raise ActivationRejected, 'audit Result does not expose final emitted symbols' unless
          runtime_edge_audit.respond_to?(:emitted_symbol_ids)
        raise ActivationRejected, 'report WAT digest differs from bound emission' unless
          report.dig('source', 'wat_sha256') == runtime_edge_audit.wat_sha256

        @version = VERSION.freeze
        @runtime_edge_audit = runtime_edge_audit
        @generator = generator
        @snapshot = snapshot
        @roots = canonical_roots(roots)
        @report = deep_freeze(report)
        @report_sha256 = Digest::SHA256.hexdigest(JSON.generate(@report)).freeze
        freeze
      end

      def source_bound? = true
      def selection_authorized? = false
      def retention_authorized? = false
      def root_proof_complete? = false

      def validate_for_compiler_context(generator:, snapshot:, emitted_wat:)
        return false unless generator.equal?(@generator) && snapshot.equal?(@snapshot)
        return false unless emitted_wat.is_a?(String)
        return false unless Digest::SHA256.hexdigest(emitted_wat.b) == @report.dig('source', 'wat_sha256')
        return false unless @runtime_edge_audit.validate_for_compiler_context(
          generator: generator, snapshot: snapshot, emitted_wat: emitted_wat)
        return false unless Digest::SHA256.hexdigest(JSON.generate(@report)) == @report_sha256

        fresh = Analyzer.new(emitted_wat, @runtime_edge_audit.emitted_symbol_ids, @roots,
          max_steps: @report.dig('analysis_options', 'max_steps'),
          max_contexts_per_function: @report.dig('analysis_options', 'max_contexts_per_function')).analyze
        Digest::SHA256.hexdigest(JSON.generate(fresh)) == @report_sha256
      rescue StandardError, SystemStackError
        false
      end

      def to_h
        deep_freeze({
          'version' => @version,
          'status' => 'SOURCE_BOUND_CONTEXT_CANDIDATE_ONLY',
          'source_bound' => true,
          'selection_authorized' => false,
          'retention_authorized' => false,
          'root_proof_complete' => false,
          'report' => @report
        })
      end

      private

      def canonical_roots(roots)
        roots.map do |root|
          root.keys.sort.to_h do |key|
            value = root.fetch(key)
            [key, value.is_a?(Hash) ? value.keys.sort.to_h { |name| [name, value.fetch(name).dup.freeze] }.freeze : value]
          end.freeze
        end.freeze
      end

      def deep_freeze(value)
        case value
        when Hash
          value.each { |key, item| deep_freeze(key); deep_freeze(item) }
        when Array
          value.each { |item| deep_freeze(item) }
        end
        value.freeze
      end

      private_class_method :new
    end

    ISSUANCE_TOKEN = Object.new.freeze
    private_constant :ISSUANCE_TOKEN

    class Node
      attr_reader :start, :finish, :children
      def initialize(start:, finish:, children:)
        @start = start
        @finish = finish
        @children = children
        freeze
      end
    end

    class Analyzer
      def initialize(wat, symbol_ids, roots, max_steps:, max_contexts_per_function:)
        raise ActivationRejected, 'WAT input must be a String' unless wat.is_a?(String)
        raise ActivationRejected, 'final symbol table must be a Hash' unless symbol_ids.is_a?(Hash)
        raise ActivationRejected, 'roots must be an Array of context Hashes' unless roots.is_a?(Array)
        raise ActivationRejected, 'invalid work budget' unless max_steps.is_a?(Integer) && max_steps.positive?
        raise ActivationRejected, 'invalid context budget' unless
          max_contexts_per_function.is_a?(Integer) && max_contexts_per_function.positive?

        @raw = wat.b
        @code = mask_noncode(@raw)
        @symbol_ids = validate_symbols(symbol_ids)
        @id_names = @symbol_ids.to_h { |name, id| [id, name] }
        @max_steps = max_steps
        @max_contexts_per_function = max_contexts_per_function
        @spans = parse_functions
        @functions = @spans.to_h { |span| [span.fetch(:name), span] }
        raise ActivationRejected, 'duplicate named WAT function' unless @functions.length == @spans.length
        @roots = canonicalize_roots(roots)
        @edge_rows, @indirect_rows = native_audit_rows
        @edge_rows_by_offset = @edge_rows.group_by { |row| row.fetch('offset') }
      end

      def analyze
        @worklist = []
        @queued = Set.new
        @processed = Set.new
        @contexts_by_function = Hash.new { |hash, key| hash[key] = Set.new }
        @reachable_edges = Hash.new { |hash, key| hash[key] = [] }
        @widen_events = []
        @unsupported_control = []
        @external_call_obligations = []
        @reachable_indirect_call_obligations = []
        @irep_execution_boundary_obligations = []
        @step_count = 0
        @budget_exceeded = false

        @roots.each { |root| enqueue_root(root) }
        if @roots.empty?
          @widen_events << {'category' => 'root', 'reason' => 'no externally supplied context roots'}
        end

        until @worklist.empty?
          function_name, values = @worklist.shift
          context_key = context_signature(function_name, values)
          @queued.delete(context_key)
          next if @processed.include?(context_key)

          @processed << context_key
          @step_count += 1
          if @step_count > @max_steps
            @budget_exceeded = true
            @widen_events << {'category' => 'budget', 'function' => function_name,
              'reason' => 'interprocedural context step budget exceeded; activation is unknown'}
            enqueue_all_native_contexts_unknown
            break
          end
          span = @functions[function_name]
          unless span
            @widen_events << {'category' => 'missing_function', 'function' => function_name,
              'reason' => 'root or direct call names a function absent from the exact WAT'}
            next
          end
          process_function(span, values)
        end

        rows = @edge_rows.sort_by { |row| [row.fetch('offset'), row.fetch('callee')] }.map do |row|
          contexts = @reachable_edges[row.fetch('offset')]
          activation_row(row, contexts)
        end
        reached = rows.select { |row| row['activated'] }
        dispatch_rows = reached.select { |row| row['selector_role'] == 'ruby_dispatch' }
        unknown_dispatch = dispatch_rows.select { |row| row['selector_ids'].nil? }
        finite_dispatch_ids = dispatch_rows.flat_map { |row| row['selector_ids'] || [] }.uniq.sort
        root_coverage = @roots.map { |root| root.fetch('function') }.all? { |name| @functions.key?(name) }
        complete = !@budget_exceeded && @unsupported_control.empty? && @external_call_obligations.empty? &&
          @reachable_indirect_call_obligations.empty? && @irep_execution_boundary_obligations.empty? &&
          root_coverage && @widen_events.empty?
        {
          'version' => VERSION,
          'status' => 'CONTEXTUAL_MAY_CALL_CANDIDATES_NOT_AUTHORIZED',
          'proof_scope' => 'exact emitted-WAT interprocedural call and finite selector context only; no root completeness, IREP roots, type/effect, heap/world, callback-body, or compiler-selection proof',
          'selection_authorized' => false,
          'retention_authorized' => false,
          'root_proof_complete' => false,
          'context_activation_complete' => complete,
          'safe_mapping_retention' => 'retain_all_until_root_closure_and_all_runtime_effect_edges_are_joined',
          'reachable_context_requires_full_mapping' => unknown_dispatch.any? ||
            @external_call_obligations.any? { |obligation| obligation['recognized_native_edge'] != true } ||
            !@widen_events.empty? || !@unsupported_control.empty? ||
            !@reachable_indirect_call_obligations.empty? || !@irep_execution_boundary_obligations.empty?,
          'analysis_options' => {'max_steps' => @max_steps,
            'max_contexts_per_function' => @max_contexts_per_function},
          'source' => {'wat_sha256' => Digest::SHA256.hexdigest(@raw),
            'symbol_ids_sha256' => NativeRuntimeEdgeAudit.stable_digest(@symbol_ids),
            'function_count' => @spans.length,
            'parsed_function_count' => @spans.count { |span| !span[:ast].nil? },
            'native_edge_inventory_count' => @edge_rows.length},
          'roots' => @roots,
          'activated_native_edges' => rows,
          'candidate_active_dispatch_selector_ids' => finite_dispatch_ids,
          'candidate_active_dispatch_selector_names' => finite_dispatch_ids.map { |id| @id_names[id] || "@unresolved-symbol-id:#{id}" }.uniq.sort,
          'unactivated_native_edge_offsets' => rows.reject { |row| row['activated'] }.map { |row| row.fetch('offset') },
          'all_native_runtime_obligations_retained' => @edge_rows,
          'all_indirect_runtime_obligations_retained' => @indirect_rows,
          'preserved_execution_obligations' => @edge_rows.select do |row|
            IREP_REENTRY_CLASSES.include?(row['classification']) ||
              row['selector_role'] == 'metadata_observation' ||
              row['callee'] == '$vm_resume' || row['callee'] == '$vm_object_call_closure'
          end + @indirect_rows,
          'widen_events' => @widen_events,
          'unsupported_control_sites' => @unsupported_control,
          'external_or_missing_call_obligations' => @external_call_obligations,
          'reachable_indirect_call_obligations' => @reachable_indirect_call_obligations,
          'irep_execution_boundary_obligations' => @irep_execution_boundary_obligations,
          'statistics' => {'processed_function_contexts' => @processed.length,
            'activated_native_edge_count' => reached.length,
            'unactivated_native_edge_count' => rows.length - reached.length,
            'activated_ruby_dispatch_edge_count' => dispatch_rows.length,
            'unknown_reachable_dispatch_edge_count' => unknown_dispatch.length,
            'candidate_active_dispatch_selector_count' => finite_dispatch_ids.length,
            'external_or_missing_call_obligation_count' => @external_call_obligations.length,
            'reachable_indirect_call_obligation_count' => @reachable_indirect_call_obligations.length,
            'irep_execution_boundary_obligation_count' => @irep_execution_boundary_obligations.length,
            'work_steps' => @step_count}
        }
      end

      private

      def validate_symbols(symbol_ids)
        names = {}
        ids = {}
        symbol_ids.each do |name, id|
          raise ActivationRejected, 'symbol names and IDs must be String/Integer pairs' unless
            name.is_a?(String) && id.is_a?(Integer) && id >= 0
          raise ActivationRejected, 'duplicate emitted symbol ID' if ids.key?(id)
          names[name] = id
          ids[id] = name
        end
        names.freeze
      end

      def canonicalize_roots(roots)
        roots.map do |root|
          raise ActivationRejected, 'root context must be a Hash' unless root.is_a?(Hash)
          export = root['export']
          function = root['function']
          if export
            raise ActivationRejected, 'root export must be a String' unless export.is_a?(String)
            matches = @spans.select { |span| span.fetch(:exports).include?(export) }
            raise ActivationRejected, "root export #{export.inspect} does not resolve to exactly one emitted function" unless matches.length == 1
            function = matches.first.fetch(:name)
          end
          valid_function_name = function.is_a?(String) &&
            (function.start_with?('$') || function.match?(/\A@anonymous:\d+\z/))
          raise ActivationRejected, 'root function must be a named or exact emitted anonymous WAT function' unless valid_function_name
          raise ActivationRejected, 'root must specify function or export' unless root.key?('function') || root.key?('export')
          parameters = root.fetch('parameters', {})
          raise ActivationRejected, 'root parameters must be a Hash' unless parameters.is_a?(Hash)
          normalized = parameters.keys.sort.to_h do |name|
            values = parameters.fetch(name)
            raise ActivationRejected, 'root parameter names must be WAT local names' unless
              name.is_a?(String) && name.start_with?('$')
            raise ActivationRejected, 'root finite parameter values must be nonempty Integer Arrays' unless
              values.is_a?(Array) && !values.empty? && values.all? { |value| value.is_a?(Integer) && value >= 0 }
            [name, values.uniq.sort.freeze]
          end
          normalized_root = {'function' => function, 'parameters' => normalized}
          normalized_root['export'] = export if export
          normalized_root
        end.freeze
      end

      def native_audit_rows
        # Static diagnose has no audit Result. It still computes rows locally
        # using exact call offsets and the same classification boundaries.
        audit = NativeRuntimeEdgeAudit.diagnose(wat: @raw, symbol_ids: @symbol_ids)
        unless audit.dig('coverage', 'native_runtime_edge_coverage_complete') == true
          raise ActivationRejected, 'native runtime edge inventory is incomplete for this WAT'
        end
        [audit.fetch('native_edges'), audit.fetch('native_indirect_edges')]
      end

      def enqueue_root(root)
        if IREP_EXECUTION_BOUNDARIES.include?(root.fetch('function'))
          @irep_execution_boundary_obligations << {'owner' => nil,
            'callee' => root.fetch('function'), 'offset' => nil,
            'reason' => 'externally supplied root is an IREP execution boundary; root-to-IREP provenance is outside this context slice'}
          return
        end
        span = @functions[root.fetch('function')]
        unless span
          @widen_events << {'category' => 'root', 'function' => root.fetch('function'),
            'reason' => 'externally supplied root does not name a function in the exact WAT'}
          return
        end
        values = parameter_names(span).to_h { |name| [name, nil] }
        root.fetch('parameters').each do |name, ids|
          raise ActivationRejected, "root parameter #{name} is not a named parameter of #{root.fetch('function')}" unless values.key?(name)
          values[name] = bounded(ids.to_set, root.fetch('function'), 'root parameter')
        end
        enqueue(root.fetch('function'), values)
      end

      def enqueue(function_name, values)
        span = @functions[function_name]
        return unless span
        params = parameter_names(span)
        normalized = params.to_h { |name| [name, values.fetch(name, nil)] }
        signature = context_signature(function_name, normalized)
        return if @processed.include?(signature) || @queued.include?(signature)
        contexts = @contexts_by_function[function_name]
        context_tuple = context_values_signature(normalized)
        unless contexts.include?(context_tuple)
          contexts << context_tuple
          if contexts.length > @max_contexts_per_function
            @widen_events << {'category' => 'context_budget', 'function' => function_name,
              'reason' => 'per-function selector context budget exceeded; unknown parameter context added'}
            normalized = params.to_h { |name| [name, nil] }
            signature = context_signature(function_name, normalized)
            return if @processed.include?(signature) || @queued.include?(signature)
          end
        end
        @queued << signature
        @worklist << [function_name, normalized]
      end

      def enqueue_all_native_contexts_unknown
        @edge_rows.map { |row| row['owner'] }.uniq.each do |owner|
          preserve_unknown_owner_edges(owner, 'interprocedural budget exceeded before this native edge context was analyzed')
        end
      end

      def context_signature(function_name, values)
        [function_name, context_values_signature(values)]
      end

      def context_values_signature(values)
        values.keys.sort.map do |name|
          value = values.fetch(name)
          [name, value.nil? ? nil : value.to_a.sort]
        end
      end

      def process_function(span, parameters)
        env = parameters.dup
        local_names(span).each { |name| env[name] = Set[0] unless env.key?(name) }
        body_nodes(span).each do |node|
          if node.is_a?(String) && flat_instruction_atom?(node)
            @unsupported_control << {'owner' => span.fetch(:name), 'offset' => span.fetch(:start),
              'construct' => 'flat stack instruction',
              'reason' => 'flat instruction stack effects are not interpreted; selector locals widened to unknown'}
            preserve_flat_call_obligations(node, span.fetch(:name))
            env = env.transform_values { nil }
            next
          end
          _, env = process_expression(node, env, span.fetch(:name))
        end
      end

      # Returns [abstract i32 value, updated environment]. Unknown values are
      # nil; finite values are Sets. Calls and both unknown IF arms are walked.
      def process_expression(node, env, owner)
        return [nil, env] unless node.is_a?(Node)
        head = node.children[0]
        case head
        when 'if'
          process_if(node, env, owner)
        when 'loop'
          @unsupported_control << {'owner' => owner, 'offset' => node.start,
            'construct' => 'loop', 'reason' => 'loop iteration fixpoint is not modeled; all selector mappings must remain'}
          value, updated = process_sequence(node.children.drop(1), env.dup, owner)
          [value, merge_envs([env, updated])]
        when 'block', 'then', 'else'
          process_sequence(node.children.drop(1), env, owner)
        when 'local.set', 'local.tee'
          local_name = node.children[1]
          expr = node.children[2]
          value, updated = process_expression(expr, env, owner)
          updated = updated.dup
          updated[local_name] = bounded(value, owner, 'local assignment')
          [head == 'local.tee' ? value : nil, updated]
        when 'local.get'
          [env.fetch(node.children[1], nil)&.dup, env]
        when 'i32.const'
          value = integer_atom(node.children[1])
          [value.nil? ? nil : Set[canonical_i32(value)], env]
        when 'select'
          operands = []
          updated = env
          node.children.drop(1).each do |operand|
            value, updated = process_expression(operand, updated, owner)
            operands << value
          end
          selected = if operands.length == 3
            truth = condition_truth(operands[2])
            truth == :true ? operands[0] : truth == :false ? operands[1] : union(operands.take(2))
          end
          [selected, updated]
        when 'i32.eq', 'i32.ne', 'i32.lt_s', 'i32.lt_u', 'i32.gt_s', 'i32.gt_u',
             'i32.le_s', 'i32.le_u', 'i32.ge_s', 'i32.ge_u', 'i32.and', 'i32.or',
             'i32.xor', 'i32.add', 'i32.sub', 'i32.mul', 'i32.shl', 'i32.shr_s',
             'i32.shr_u', 'i32.div_s', 'i32.div_u', 'i32.rem_s', 'i32.rem_u'
          operands = []
          updated = env
          node.children.drop(1).each do |operand|
            value, updated = process_expression(operand, updated, owner)
            operands << value
          end
          [evaluate_i32_operation(head, operands), updated]
        when 'i32.eqz'
          value, updated = process_expression(node.children[1], env, owner)
          [value && Set.new(value.map { |item| item.zero? ? 1 : 0 }), updated]
        when 'i32.wrap_i64'
          value, updated = process_expression(node.children[1], env, owner)
          [value && Set.new(value.map { |item| canonical_i32(item) }), updated]
        when 'call', 'return_call'
          arguments = node.children.drop(2)
          arg_values = []
          updated = env
          arguments.each do |argument|
            value, updated = process_expression(argument, updated, owner)
            arg_values << value
          end
          callee = node.children[1]
          record_native_edge(node, owner, callee, arg_values)
          if IREP_EXECUTION_BOUNDARIES.include?(callee)
            @irep_execution_boundary_obligations << {'owner' => owner, 'callee' => callee,
              'offset' => node.start,
              'reason' => 'callee dispatches or resumes an IREP whose root provenance is not resolved here; preserve the execution boundary and all unresolved targets'}
          elsif callee.is_a?(String) && @functions.key?(callee)
            target_span = @functions.fetch(callee)
            values = parameter_names(target_span).each_with_index.to_h do |name, index|
              [name, bounded(arg_values[index], owner, "argument to #{callee}")]
            end
            enqueue(callee, values)
          elsif callee.is_a?(String) && callee.start_with?('$')
            recognized_native_edge = Array(@edge_rows_by_offset[node.start]).any? do |row|
              row['owner'] == owner && row['callee'] == callee
            end
            @external_call_obligations << {'owner' => owner, 'callee' => callee,
              'offset' => node.start,
              'recognized_native_edge' => recognized_native_edge,
              'reason' => 'imported or absent direct-call body is retained as an external execution obligation'}
          elsif !callee.is_a?(String) || callee !~ /\A\$[A-Za-z0-9_.$-]+\z/
            @unsupported_control << {'owner' => owner, 'offset' => node.start,
              'construct' => 'unsupported direct call syntax', 'reason' => 'target is not a named direct function'}
          end
          [nil, updated]
        when 'call_indirect', 'return_call_indirect', 'call_ref', 'return_call_ref'
          updated = env
          node.children.drop(1).each do |argument|
            _, updated = process_expression(argument, updated, owner) if argument.is_a?(Node)
          end
          @reachable_indirect_call_obligations << {'owner' => owner, 'offset' => node.start,
            'operation' => head,
            'reason' => 'indirect target is not resolved by selector-context analysis; retain all indirect execution obligations'}
          [nil, updated]
        when 'br_if'
          updated = env
          node.children.drop(1).each do |argument|
            _, updated = process_expression(argument, updated, owner) if argument.is_a?(Node)
          end
          @unsupported_control << {'owner' => owner, 'offset' => node.start,
            'construct' => head, 'reason' => 'conditional branch target/control stack is not resolved; both paths remain candidates'}
          [nil, updated]
        when 'br', 'br_table'
          node.children.drop(1).each do |child|
            _, env = process_expression(child, env, owner) if child.is_a?(Node)
          end
          @unsupported_control << {'owner' => owner, 'offset' => node.start,
            'construct' => head, 'reason' => 'branch target/control stack is not resolved; preserve all mappings'}
          [nil, env]
        when 'return', 'unreachable'
          node.children.drop(1).each do |child|
            _, env = process_expression(child, env, owner) if child.is_a?(Node)
          end
          [nil, env]
        else
          updated = env
          values = []
          node.children.each do |child|
            next unless child.is_a?(Node)
            next if child.equal?(node.children.last) && %w[param result local type export import].include?(head)
            value, updated = process_expression(child, updated, owner)
            values << value
          end
          [nil, updated]
        end
      end

      def process_if(node, env, owner)
        children = node.children.drop(1)
        children.shift if children.first.is_a?(Node) && children.first.children.first == 'result'
        condition = children.shift
        unless condition.is_a?(Node)
          @unsupported_control << {'owner' => owner, 'offset' => node.start,
            'construct' => 'if', 'reason' => 'unknown folded IF condition shape; both arms widened'}
          condition_atoms = [condition] + children.take_while do |child|
            !(child.is_a?(Node) && %w[then else].include?(child.children.first))
          end
          with_condition_effects = process_sequence(condition_atoms, env.dup, owner).last
          arms_start = condition_atoms.length - 1
          arm_nodes = children.drop(arms_start)
          arms = arm_nodes.select { |child| child.is_a?(Node) && %w[then else].include?(child.children.first) }
          arm_envs = arms.map { |arm| process_sequence(arm.children.drop(1), with_condition_effects.dup, owner).last }
          return [nil, merge_envs([with_condition_effects] + arm_envs)]
        end

        condition_value, with_condition_effects = process_expression(condition, env, owner)
        truth = condition_truth(condition_value)
        has_condition_side_effect = side_effecting_expression?(condition)
        then_node = children.find { |child| child.is_a?(Node) && child.children.first == 'then' }
        else_node = children.find { |child| child.is_a?(Node) && child.children.first == 'else' }
        unless then_node
          @unsupported_control << {'owner' => owner, 'offset' => node.start,
            'construct' => 'if', 'reason' => 'missing folded then arm; both arms widened'}
          preserve_unknown_owner_edges(owner, 'missing folded IF arm prevents determining which direct calls execute')
          arm_envs = [then_node, else_node].compact.map do |arm|
            process_sequence(arm.children.drop(1), with_condition_effects.dup, owner).last
          end
          return [nil, merge_envs([with_condition_effects] + arm_envs)]
        end

        envs = []
        values = []
        if truth != :false
          narrowed = has_condition_side_effect ? with_condition_effects.dup : refine(with_condition_effects, condition, true)
          if narrowed
            value, then_env = process_sequence(then_node.children.drop(1), narrowed, owner)
            envs << then_env
            values << value
          end
        end
        if truth != :true
          narrowed = has_condition_side_effect ? with_condition_effects.dup : refine(with_condition_effects, condition, false)
          if narrowed
            if else_node
              value, else_env = process_sequence(else_node.children.drop(1), narrowed, owner)
              envs << else_env
              values << value
            else
              envs << narrowed
              values << nil
            end
          end
        end
        [union(values), merge_envs(envs.empty? ? [with_condition_effects] : envs)]
      end

      def process_sequence(nodes, env, owner)
        value = nil
        nodes.each do |node|
          if node.is_a?(String) && flat_instruction_atom?(node)
            @unsupported_control << {'owner' => owner, 'offset' => nil,
              'construct' => 'nested flat stack instruction',
              'instruction' => node,
              'reason' => 'flat instruction stack effects inside folded control are not modeled; selector locals widened to unknown'}
            preserve_flat_call_obligations(node, owner)
            env = env.transform_values { nil }
            value = nil
            next
          end
          next unless node.is_a?(Node)
          value, env = process_expression(node, env, owner)
          break if node.is_a?(Node) && %w[return return_call unreachable].include?(node.children[0])
        end
        [value, env]
      end

      def record_native_edge(node, owner, callee, args)
        rows = @edge_rows_by_offset[node.start]
        return unless rows
        rows.each do |row|
          next unless row['owner'] == owner && row['callee'] == callee
          selector = args[1]
          selector = nil if selector && !selector.all? { |value| value >= 0 }
          @reachable_edges[row.fetch('offset')] << {
            'owner' => owner,
            'selector_ids' => selector.nil? ? nil : selector.to_a.sort,
            'classification' => row['classification']
          }
        end
      end

      def preserve_flat_call_obligations(instruction, owner)
        if instruction.match?(/\A(?:if|block|loop|br|br_if|br_table|unreachable|return)\z/)
          preserve_unknown_owner_edges(owner, 'flat control-flow syntax prevents proving which native selector edges execute')
          return
        end
        return unless instruction.match?(/\A(?:call|return_call|call_indirect|return_call_indirect|call_ref|return_call_ref)\z/)
        if instruction.match?(/indirect|_ref/)
          @reachable_indirect_call_obligations << {'owner' => owner, 'offset' => nil,
            'operation' => instruction,
            'reason' => 'flat indirect call target is unresolved; retain all indirect execution obligations'}
        else
          @external_call_obligations << {'owner' => owner, 'callee' => nil, 'offset' => nil,
            'reason' => 'flat direct call syntax is not parsed; retain its unresolved execution obligation'}
        end
        preserve_unknown_owner_edges(owner, 'flat call syntax may reach native selector edges with unknown arguments')
      end

      def preserve_unknown_owner_edges(owner, reason)
        @edge_rows.each do |row|
          next unless row['owner'] == owner
          @reachable_edges[row.fetch('offset')] << {
            'owner' => owner,
            'selector_ids' => nil,
            'classification' => row['classification'],
            'reason' => reason
          }
        end
      end

      def activation_row(row, contexts)
        selectors = contexts.filter_map { |context| context['selector_ids'] }
        unknown = contexts.any? { |context| context['selector_ids'].nil? }
        ids = contexts.empty? || unknown ? nil : selectors.flatten.uniq.sort
        role = row['selector_role']
        {
          'site_id' => row['site_id'],
          'offset' => row['offset'],
          'owner' => row['owner'],
          'callee' => row['callee'],
          'classification' => row['classification'],
          'selector_role' => role,
          'activated' => !contexts.empty?,
          'activation_context_count' => contexts.length,
          'selector_ids' => ids,
          'selector_names' => ids&.map { |id| @id_names[id] || "@unresolved-symbol-id:#{id}" }&.uniq&.sort,
          'activation_unknown' => !contexts.empty? && ids.nil?,
          'candidate_rule' => candidate_rule(row, contexts, ids)
        }
      end

      def candidate_rule(row, contexts, ids)
        return 'no supplied root context reached this site; this is not a proof of unreachability' if contexts.empty?
        if row['selector_role'] == 'metadata_observation'
          return ids ? 'preserve method lookup metadata for the finite observed selector set' : 'preserve all lookup-visible metadata; metadata lookup does not itself execute a Ruby body'
        end
        if row['selector_role'] == 'ruby_dispatch'
          return ids ? 'candidate body mappings for finite active selector context; root and effect closure remain unproved' : 'retain all method mappings because a reachable dispatch selector is unknown'
        end
        if IREP_REENTRY_CLASSES.include?(row['classification']) || row['classification'] == 'direct_irep_reentry'
          return 'preserve the direct IREP re-entry obligation and all unresolved targets'
        end
        'preserve this native runtime edge; this analyzer does not discharge its effect or callback obligations'
      end

      def condition_truth(values)
        return :unknown unless values && !values.empty?
        booleans = values.map { |value| value.zero? ? false : true }.uniq
        return :true if booleans == [true]
        return :false if booleans == [false]
        :unknown
      end

      def refine(env, condition, truth)
        result = env.dup
        op = condition.children[0]
        case op
        when 'i32.eq', 'i32.ne'
          left, right = condition.children[1], condition.children[2]
          pair = local_and_const(left, right) || local_and_const(right, left)
          if pair
            local, constant = pair
            equal_truth = op == 'i32.eq' ? truth : !truth
            old = result.fetch(local, nil)
            if old
              narrowed = equal_truth ? old & Set[constant] : old - Set[constant]
              return nil if narrowed.empty?
              result[local] = narrowed
            elsif equal_truth
              result[local] = Set[constant]
            end
          end
        when 'i32.eqz'
          child = condition.children[1]
          return result unless child.is_a?(Node) && child.children[0] == 'local.get'
          local = child.children[1]
          old = result.fetch(local, nil)
          if old
            narrowed = truth ? (old & Set[0]) : (old - Set[0])
            return nil if narrowed.empty?
            result[local] = narrowed
          elsif truth
            result[local] = Set[0]
          end
        when 'i32.and'
          if truth
            left = refine(result, condition.children[1], true)
            return nil unless left
            return refine(left, condition.children[2], true) || left
          end
        when 'i32.or'
          if !truth
            left = refine(result, condition.children[1], false)
            return nil unless left
            return refine(left, condition.children[2], false) || left
          end
        end
        result
      end

      def local_and_const(left, right)
        return unless left.is_a?(Node) && right.is_a?(Node)
        return unless left.children[0] == 'local.get' && right.children[0] == 'i32.const'
        value = integer_atom(right.children[1])
        return unless value
        [left.children[1], canonical_i32(value)]
      end

      def flat_instruction_atom?(atom)
        atom.match?(/\A(?:call|return_call|call_indirect|return_call_indirect|call_ref|return_call_ref|local\.(?:get|set|tee)|global\.(?:set|get)|if|block|loop|br|br_if|br_table|select|unreachable|i32\.[A-Za-z0-9_]+|i64\.[A-Za-z0-9_]+|f32\.[A-Za-z0-9_]+|f64\.[A-Za-z0-9_]+|drop|memory\.[A-Za-z0-9_]+|table\.[A-Za-z0-9_]+)\z/)
      end

      def evaluate_i32_operation(op, operands)
        return nil unless operands.length == 2 && operands.all? { |values| values.is_a?(Set) }
        combinations = operands[0].length * operands[1].length
        return nil if combinations > DEFAULT_MAX_FINITE_VALUES
        values = operands[0].to_a.product(operands[1].to_a).map do |left, right|
          case op
          when 'i32.eq' then left == right ? 1 : 0
          when 'i32.ne' then left != right ? 1 : 0
          when 'i32.lt_s' then left < right ? 1 : 0
          when 'i32.lt_u' then u32(left) < u32(right) ? 1 : 0
          when 'i32.gt_s' then left > right ? 1 : 0
          when 'i32.gt_u' then u32(left) > u32(right) ? 1 : 0
          when 'i32.le_s' then left <= right ? 1 : 0
          when 'i32.le_u' then u32(left) <= u32(right) ? 1 : 0
          when 'i32.ge_s' then left >= right ? 1 : 0
          when 'i32.ge_u' then u32(left) >= u32(right) ? 1 : 0
          when 'i32.and' then canonical_i32(left & right)
          when 'i32.or' then canonical_i32(left | right)
          when 'i32.xor' then canonical_i32(left ^ right)
          when 'i32.add' then canonical_i32(left + right)
          when 'i32.sub' then canonical_i32(left - right)
          when 'i32.mul' then canonical_i32(left * right)
          when 'i32.shl' then canonical_i32(left << (right & 31))
          when 'i32.shr_s' then canonical_i32(left >> (right & 31))
          when 'i32.shr_u' then canonical_i32((left & 0xffff_ffff) >> (right & 31))
          when 'i32.div_s'
            quotient = signed_division(left, right)
            quotient.nil? ? nil : canonical_i32(quotient)
          when 'i32.div_u' then right.zero? ? nil : canonical_i32(u32(left) / u32(right))
          when 'i32.rem_s'
            quotient = signed_division(left, right)
            quotient.nil? ? nil : canonical_i32(left - quotient * right)
          when 'i32.rem_u' then right.zero? ? nil : canonical_i32(u32(left) % u32(right))
          end
        end
        return nil if values.any?(&:nil?)
        Set.new(values)
      rescue ArgumentError, ZeroDivisionError, TypeError
        nil
      end

      def side_effecting_expression?(node)
        return false unless node.is_a?(Node)
        return true if %w[call return_call call_indirect return_call_indirect call_ref return_call_ref local.set local.tee global.set].include?(node.children[0])
        node.children.any? { |child| child.is_a?(Node) && side_effecting_expression?(child) }
      end

      def union(values)
        return nil if values.any?(&:nil?)
        result = values.reduce(Set.new) { |memo, value| memo | value }
        result.empty? ? nil : result
      end

      def bounded(values, owner, source)
        return nil unless values
        return values unless values.length > DEFAULT_MAX_FINITE_VALUES
        @widen_events << {'category' => 'finite_value_budget', 'function' => owner,
          'reason' => "#{source} exceeds finite value budget; selector context becomes unknown"}
        nil
      end

      def merge_envs(envs)
        return {} if envs.empty?
        names = envs.flat_map(&:keys).uniq
        names.to_h do |name|
          values = envs.map { |env| env.fetch(name, nil) }
          [name, union(values)]
        end
      end

      def body_nodes(span)
        span_ast(span).children.drop(2).reject do |node|
          node.is_a?(Node) && %w[param result local type export import].include?(node.children.first)
        end
      end

      def parameter_names(span)
        span_ast(span).children.filter_map do |node|
          next unless node.is_a?(Node) && node.children.first == 'param'
          node.children.drop(1).find { |item| item.is_a?(String) && item.start_with?('$') }
        end
      end

      def local_names(span)
        span_ast(span).children.filter_map do |node|
          next unless node.is_a?(Node) && node.children.first == 'local'
          node.children.drop(1).select { |item| item.is_a?(String) && item.start_with?('$') }
        end.flatten
      end

      def expression_children(items)
        items.select { |item| item.is_a?(Node) }
      end

      def span_ast(span)
        span[:ast] ||= expression_at(span.fetch(:start), span.fetch(:finish))
      end

      def parse_functions
        spans = []
        depth = 0
        cursor = 0
        while cursor < @code.bytesize
          byte = @code.getbyte(cursor)
          if byte == 40
            if depth == 1 && @code.byteslice(cursor, 5) == '(func' && whitespace?(@code.getbyte(cursor + 5))
              finish = matching_parenthesis_finish(cursor)
              name = function_name_at(cursor)
              exports = function_exports(cursor, finish)
              spans << {name: name, start: cursor, finish: finish, ast: nil, exports: exports.freeze}
              cursor = finish
              next
            end
            depth += 1
          elsif byte == 41
            depth -= 1
            raise ActivationRejected, 'unbalanced closing WAT parenthesis' if depth.negative?
          end
          cursor += 1
        end
        raise ActivationRejected, 'unbalanced WAT parentheses' unless depth.zero?
        spans
      end

      def matching_parenthesis_finish(start)
        depth = 0
        cursor = start
        while cursor < @code.bytesize
          byte = @code.getbyte(cursor)
          depth += 1 if byte == 40
          if byte == 41
            depth -= 1
            return cursor + 1 if depth.zero?
          end
          cursor += 1
        end
        raise ActivationRejected, 'unterminated WAT function span'
      end

      def function_name_at(start)
        cursor = start + 5
        cursor += 1 while whitespace?(@code.getbyte(cursor))
        return "@anonymous:#{start}" unless @code.getbyte(cursor) == 36
        token_start = cursor
        cursor += 1 while cursor < @code.bytesize && !whitespace?(@code.getbyte(cursor)) && ![40, 41].include?(@code.getbyte(cursor))
        name = @code.byteslice(token_start, cursor - token_start).force_encoding(Encoding::UTF_8)
        raise ActivationRejected, 'invalid UTF-8 function identifier' unless name.valid_encoding?
        name
      end

      def function_exports(start, finish)
        exports = []
        cursor = start
        depth = 0
        while cursor < finish
          byte = @code.getbyte(cursor)
          if byte == 40
            if depth == 1 && export_form_at?(cursor)
              node = expression_at(cursor)
              name = extract_export_name(node)
              exports << name if name
              cursor = node.finish
              next
            end
            depth += 1
          elsif byte == 41
            depth -= 1
          end
          cursor += 1
        end
        exports
      end

      def export_form_at?(cursor)
        @code.byteslice(cursor, 7) == '(export' && whitespace?(@code.getbyte(cursor + 7))
      end

      def extract_export_name(node)
        bytes = @raw.byteslice(node.start, node.finish - node.start).b
        cursor = skip_wat_space_and_comments(bytes, 0)
        return unless cursor && bytes.getbyte(cursor) == 40
        cursor = skip_wat_space_and_comments(bytes, cursor + 1)
        return unless cursor && bytes.byteslice(cursor, 6) == 'export'
        cursor = skip_wat_space_and_comments(bytes, cursor + 6)
        return unless cursor && bytes.getbyte(cursor) == 34
        cursor += 1
        value = +''
        while cursor < bytes.bytesize
          byte = bytes.getbyte(cursor)
          return if byte == 92
          if byte == 34
            value.force_encoding(Encoding::UTF_8)
            return value if value.valid_encoding?
            return
          end
          value << byte
          cursor += 1
        end
        nil
      rescue EncodingError
        nil
      end

      def skip_wat_space_and_comments(bytes, cursor)
        loop do
          cursor += 1 while whitespace?(bytes.getbyte(cursor))
          if bytes.getbyte(cursor) == 59 && bytes.getbyte(cursor + 1) == 59
            cursor += 2
            cursor += 1 while cursor < bytes.bytesize && ![10, 13].include?(bytes.getbyte(cursor))
          elsif bytes.getbyte(cursor) == 40 && bytes.getbyte(cursor + 1) == 59
            depth = 1
            cursor += 2
            while cursor < bytes.bytesize && depth.positive?
              if bytes.getbyte(cursor) == 40 && bytes.getbyte(cursor + 1) == 59
                depth += 1
                cursor += 2
              elsif bytes.getbyte(cursor) == 59 && bytes.getbyte(cursor + 1) == 41
                depth -= 1
                cursor += 2
              else
                cursor += 1
              end
            end
            return if depth.positive?
          else
            return cursor
          end
        end
      end

      def expression_at(start, expected_finish = nil)
        raise ActivationRejected, 'WAT expression must begin at an opening parenthesis' unless @code.getbyte(start) == 40
        cursor = start + 1
        children = []
        loop do
          cursor += 1 while whitespace?(@code.getbyte(cursor))
          byte = @code.getbyte(cursor)
          if byte == 41
            finish = cursor + 1
            raise ActivationRejected, 'WAT expression boundary mismatch' if expected_finish && finish != expected_finish
            return Node.new(start: start, finish: finish, children: children)
          elsif byte == 40
            child = expression_at(cursor)
            children << child
            cursor = child.finish
          elsif byte.nil?
            raise ActivationRejected, 'unterminated WAT expression'
          else
            atom_start = cursor
            cursor += 1 while cursor < @code.bytesize && !whitespace?(@code.getbyte(cursor)) && ![40, 41].include?(@code.getbyte(cursor))
            raise ActivationRejected, 'empty WAT atom' if cursor == atom_start
            children << @code.byteslice(atom_start, cursor - atom_start).force_encoding(Encoding::UTF_8)
          end
        end
      end

      def mask_noncode(bytes)
        output = bytes.dup
        index = 0
        depth = 0
        in_string = false
        escaped = false
        while index < bytes.bytesize
          byte = bytes.getbyte(index)
          if depth.positive?
            if byte == 40 && bytes.getbyte(index + 1) == 59
              depth += 1
              output.setbyte(index, 32); output.setbyte(index + 1, 32); index += 2
            elsif byte == 59 && bytes.getbyte(index + 1) == 41
              depth -= 1
              output.setbyte(index, 32); output.setbyte(index + 1, 32); index += 2
            else
              output.setbyte(index, 32) unless [10, 13].include?(byte)
              index += 1
            end
          elsif in_string
            output.setbyte(index, 32) unless [10, 13].include?(byte)
            if escaped
              escaped = false
            elsif byte == 92
              escaped = true
            elsif byte == 34
              in_string = false
            end
            index += 1
          elsif byte == 34
            in_string = true
            output.setbyte(index, 32)
            index += 1
          elsif byte == 40 && bytes.getbyte(index + 1) == 59
            depth = 1
            output.setbyte(index, 32); output.setbyte(index + 1, 32); index += 2
          elsif byte == 59 && bytes.getbyte(index + 1) == 59
            output.setbyte(index, 32); output.setbyte(index + 1, 32); index += 2
            while index < bytes.bytesize && ![10, 13].include?(bytes.getbyte(index))
              output.setbyte(index, 32)
              index += 1
            end
          else
            index += 1
          end
        end
        raise ActivationRejected, 'unterminated WAT string or nested comment' if in_string || depth.positive?
        output
      end

      def integer_atom(atom)
        return unless atom.is_a?(String) && atom.match?(/\A(?:0x[0-9a-fA-F]+|-?\d+)\z/)
        Integer(atom, 0)
      rescue ArgumentError
        nil
      end

      def canonical_i32(value)
        bits = value & 0xffff_ffff
        bits >= 0x8000_0000 ? bits - 0x1_0000_0000 : bits
      end

      def u32(value)
        value & 0xffff_ffff
      end

      def signed_division(left, right)
        return nil if right.zero?
        return nil if left == -0x8000_0000 && right == -1
        quotient = left.abs / right.abs
        ((left.negative? ^ right.negative?) ? -quotient : quotient)
      end

      def whitespace?(byte)
        [9, 10, 13, 32].include?(byte)
      end
    end
  end
end
