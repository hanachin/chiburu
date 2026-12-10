# frozen_string_literal: true

require 'digest'
require 'json'
require 'set'
require_relative 'native_reentry_activation_contracts'

module ChiburuPrototype
  # Audits the native Ruby-dispatch boundary in the exact final WAT bound to
  # one GenericGenerator instance. The optional HostCodec path transforms that
  # one emission before analysis. This remains a may-call/retention audit,
  # never a type, effect, callback-body, or compiler-selection proof.
  class NativeRuntimeEdgeAudit
    VERSION = 'native-runtime-edge-audit-v1'
    RUNTIME_EDGE_CALLEES = %w[
      $vm_send $vm_lookup $vm_object_hook $vm_object_exec_method
      $vm_object_exec_body $vm_resume $vm_exec $vm_object_call_closure
    ].freeze
    DIRECT_IREP_CALLEES = %w[
      $vm_object_exec_method $vm_object_exec_body $vm_resume $vm_exec $vm_object_call_closure
    ].freeze
    INDIRECT_RX = /\(\s*(?:return_call_indirect|call_indirect|return_call_ref|call_ref)(?=[\s(])/n
    TARGET_CALL_RX = /\(\s*(?:call|return_call)\s+(\$[^\s()]+)(?=[\s(])/n
    CALL_OPCODE_RX = /(?<![A-Za-z0-9_.$-])(call_indirect|return_call_indirect|call_ref|return_call_ref|return_call|call)(?=[\s(])/n
    SYMBOL_ID_RX = /\A(?:0x[0-9a-fA-F]+|-?\d+)\z/n

    class AuditRejected < StandardError; end

    Span = Struct.new(:start, :finish, :name, keyword_init: true)
    CallRef = Struct.new(:start, :finish, :owner, :callee, :expression, :unclassified_reason, keyword_init: true)

    # The public diagnostic entry point intentionally returns no evidence
    # object. It is useful for inspecting a supplied WAT, but caller-supplied
    # bytes and JSON can never mint a Result.
    def self.diagnose(wat:, symbol_ids:)
      Analyzer.new(wat, symbol_ids).analyze
    end

    # Result creation is possible only by invoking the actual loaded compiler
    # object, never by deserializing the diagnostic output.
    def self.audit_generator(generator, entry_contract: 'raw')
      new.audit_generator(generator, entry_contract: entry_contract)
    end

    class Result
      attr_reader :version, :wat_sha256, :snapshot_sha256, :symbol_ids_sha256,
                  :compiler_sources_sha256, :environment_sha256,
                  :generator_context_sha256, :report, :entry_contract,
                  :input_wat_sha256, :entry_manifest, :emitted_symbol_ids

      def initialize(token:, generator:, generator_class:, generator_method:, generator_methods:,
                     snapshot:, classes_map:, app_method_map:, core_method_map:,
                     symbol_ids:, emitted_wat:, source_root:, source_sha256:,
                     environment_sha256:, generator_context_sha256:,
                     snapshot_sha256:, symbol_ids_sha256:,
                     report:, entry_contract:, input_wat_sha256:,
                     entry_manifest:, host_contract_module:, host_transform_methods:)
        captured_entry_manifest = entry_manifest && immutable_copy(entry_manifest)
        issuance_token = NativeRuntimeEdgeAudit.const_get(:ISSUANCE_TOKEN, false)
        raise AuditRejected, 'invalid in-process issuance token' unless token.equal?(issuance_token)
        expected_class = ChiburuPrototype.const_get(:GenericGenerator, false) if ChiburuPrototype.const_defined?(:GenericGenerator, false)
        raise AuditRejected, 'result must bind the actual GenericGenerator class object' unless expected_class && generator_class.equal?(expected_class)
        raise AuditRejected, 'result generator instance/class identity does not match' unless generator.class.equal?(generator_class)
        raise AuditRejected, 'result generator method chain identity does not match' unless
          NativeRuntimeEdgeAudit.generator_method_chain_matches?(generator, generator_methods) &&
            generator.method(:generate) == generator_method
        raise AuditRejected, 'result snapshot or symbol table identity does not match generator context' unless
          generator.instance_variable_get(:@snapshot).equal?(snapshot) &&
            generator.instance_variable_get(:@symbol_ids).equal?(symbol_ids)
        raise AuditRejected, 'result snapshot object maps do not match their captured identities' unless
          snapshot.fetch('classes').equal?(classes_map) &&
            snapshot.fetch('methods').equal?(app_method_map) &&
            (snapshot.key?('core_methods') ? snapshot.fetch('core_methods').equal?(core_method_map) : core_method_map.nil?)
        raise AuditRejected, 'result context hashes do not match their inputs' unless
          NativeRuntimeEdgeAudit.stable_digest(snapshot) == snapshot_sha256 &&
            NativeRuntimeEdgeAudit.stable_digest(symbol_ids) == symbol_ids_sha256 &&
            NativeRuntimeEdgeAudit.generator_context_digest(generator) == generator_context_sha256 &&
            Digest::SHA256.hexdigest(emitted_wat.b) == report.dig('coverage', 'wat_sha256')
        raise AuditRejected, 'invalid entry contract binding' unless %w[raw host_call_json_env].include?(entry_contract)
        raise AuditRejected, 'input WAT digest is malformed' unless input_wat_sha256.match?(/\A[0-9a-f]{64}\z/)
        if entry_contract == 'raw'
          raise AuditRejected, 'raw entry contract cannot carry a HostCodec manifest' unless captured_entry_manifest.nil? &&
            input_wat_sha256 == Digest::SHA256.hexdigest(emitted_wat.b)
          raise AuditRejected, 'raw entry contract cannot carry HostCodec methods' unless host_contract_module.nil? && host_transform_methods.nil?
        else
          raise AuditRejected, 'HostCodec entry contract binding is incomplete' unless
            captured_entry_manifest.is_a?(Hash) && host_contract_module && host_transform_methods
          raise AuditRejected, 'HostCodec manifest does not bind the audited WAT' unless
            captured_entry_manifest['input_wat_sha256'] == input_wat_sha256 &&
              captured_entry_manifest['output_wat_sha256'] == Digest::SHA256.hexdigest(emitted_wat.b) &&
              captured_entry_manifest['raw_body_private'] == true &&
              captured_entry_manifest['deletion_authority'] == false &&
              captured_entry_manifest['profile'] == host_contract_module::PROFILE_SPEC
          raise AuditRejected, 'HostCodec loaded transformation methods changed during issuance' unless
            NativeRuntimeEdgeAudit.host_transform_methods_match?(host_contract_module, host_transform_methods, source_root)
        end

        @version = VERSION
        @generator = generator
        @generator_class = generator_class
        @generator_method = generator_method
        @generator_methods = generator_methods.freeze
        @snapshot = snapshot
        @classes_map = classes_map
        @app_method_map = app_method_map
        @core_method_map = core_method_map
        @symbol_ids = symbol_ids
        @emitted_wat = emitted_wat.dup.freeze
        @emitted_symbol_ids = immutable_copy(symbol_ids)
        @source_root = source_root.freeze
        @compiler_sources_sha256 = source_sha256.freeze
        @environment_sha256 = environment_sha256.freeze
        @generator_context_sha256 = generator_context_sha256.freeze
        @snapshot_sha256 = snapshot_sha256.freeze
        @symbol_ids_sha256 = symbol_ids_sha256.freeze
        @wat_sha256 = Digest::SHA256.hexdigest(@emitted_wat).freeze
        @entry_contract = entry_contract.freeze
        @input_wat_sha256 = input_wat_sha256.freeze
        @entry_manifest = captured_entry_manifest
        @entry_manifest_sha256 = @entry_manifest && Digest::SHA256.hexdigest(JSON.generate(@entry_manifest)).freeze
        @host_contract_module = host_contract_module
        @host_transform_methods = host_transform_methods&.freeze
        @report = deep_freeze(report)
        @report_sha256 = Digest::SHA256.hexdigest(JSON.generate(@report)).freeze
        freeze
      end

      # Returns the exact immutable emission that was audited. It remains an
      # in-process compiler value; the JSON form below cannot be read back as a
      # Result.
      def emitted_wat = @emitted_wat

      def selection_authorized? = false
      def retention_authorized? = false
      def type_or_effect_proof? = false

      def coverage_complete?
        coverage = @report.fetch('coverage')
        coverage.fetch('native_runtime_edge_coverage_complete') == true &&
          coverage.fetch('unclassified_native_callsite_count').zero? &&
          coverage.fetch('unclassified_indirect_callsite_count').zero? &&
          coverage.fetch('unsupported_call_syntax_count').zero?
      end

      def full_mapping_retention_required?
        @report.fetch('retention_rules').fetch('all_method_mappings') == 'retain'
      end

      # Permits an internal selector-domain closure to replace the census's
      # unconditional producer fallback. This grants no deletion authority and
      # accepts no activation/verified flags. Raw entries, source changes and
      # incomplete native inventories always keep the old retention rule.
      def producer_retention_contracts_bound?(generator:, snapshot:, emitted_wat: @emitted_wat)
        return false unless @entry_contract == 'host_call_json_env'
        return false unless validate_for_compiler_context(generator: generator,
          snapshot: snapshot, emitted_wat: emitted_wat)
        require_relative 'callable_scope_semantic_pins'
        return false unless CallableScopeSemanticPins.verify(root: @source_root,
          generator: generator)['supported'] == true
        NativeReentryActivationContracts.retention_inventory_complete?(@report)
      rescue StandardError, SystemStackError
        false
      end

      # Bind the result to the exact snapshot object and exact emitted bytes.
      # A decoded copy with equal class-name strings does not pass identity.
      def validate_for_snapshot(snapshot:, emitted_wat:)
        return false unless snapshot.equal?(@snapshot)
        return false unless snapshot.fetch('classes').equal?(@classes_map)
        return false unless snapshot.fetch('methods').equal?(@app_method_map)
        return false unless snapshot.key?('core_methods') ? snapshot.fetch('core_methods').equal?(@core_method_map) : @core_method_map.nil?
        return false unless emitted_wat.is_a?(String)
        return false unless Digest::SHA256.hexdigest(emitted_wat.b) == @wat_sha256
        return false unless NativeRuntimeEdgeAudit.stable_digest(snapshot) == @snapshot_sha256
        return false unless NativeRuntimeEdgeAudit.stable_digest(@symbol_ids) == @symbol_ids_sha256
        return false unless NativeRuntimeEdgeAudit.stable_digest(@emitted_symbol_ids) == @symbol_ids_sha256

        self_revalidate
      rescue KeyError, TypeError, ArgumentError, AuditRejected
        false
      end

      # Stronger in-process binding: the same GenericGenerator object/class,
      # current source bundle, environment, symbol table, snapshot, and exact
      # emitted WAT must all still match.
      def validate_for_compiler_context(generator:, snapshot:, emitted_wat:)
        expected_class = @generator_class
        return false unless generator.equal?(@generator)
        return false unless generator.class.equal?(expected_class)
        return false unless NativeRuntimeEdgeAudit.generator_method_chain_matches?(generator, @generator_methods)
        return false unless generator.method(:generate) == @generator_method
        return false unless generator.method(:generate).source_location == @generator_method.source_location
        return false unless snapshot.equal?(@snapshot)
        return false unless generator.instance_variable_get(:@snapshot).equal?(@snapshot)
        return false unless generator.instance_variable_get(:@symbol_ids).equal?(@symbol_ids)
        return false unless emitted_wat.is_a?(String)
        return false unless Digest::SHA256.hexdigest(emitted_wat.b) == @wat_sha256
        return false unless NativeRuntimeEdgeAudit.stable_digest(snapshot) == @snapshot_sha256
        return false unless NativeRuntimeEdgeAudit.stable_digest(@symbol_ids) == @symbol_ids_sha256
        return false unless NativeRuntimeEdgeAudit.stable_digest(@emitted_symbol_ids) == @symbol_ids_sha256
        return false unless NativeRuntimeEdgeAudit.generator_context_digest(generator) == @generator_context_sha256
        return false unless NativeRuntimeEdgeAudit.compiler_source_digest(@source_root) == @compiler_sources_sha256
        return false unless NativeRuntimeEdgeAudit.environment_digest == @environment_sha256
        validate_for_snapshot(snapshot: snapshot, emitted_wat: emitted_wat)
      rescue KeyError, TypeError, ArgumentError, AuditRejected, SystemCallError
        false
      end

      # Re-scan the immutable emission rather than trusting report flags or a
      # serialized inventory. An unknown-but-understood producer may widen to
      # all mappings while coverage remains complete; a newly unrecognized
      # edge is a separate fail-closed condition.
      def self_revalidate
        return false unless Digest::SHA256.hexdigest(@emitted_wat) == @wat_sha256
        return false unless Digest::SHA256.hexdigest(JSON.generate(@report)) == @report_sha256
        fresh = Analyzer.new(@emitted_wat, @symbol_ids).analyze
        return false unless Digest::SHA256.hexdigest(JSON.generate(fresh)) == @report_sha256
        return false unless NativeRuntimeEdgeAudit.stable_digest(@emitted_symbol_ids) == @symbol_ids_sha256
        return false unless @entry_contract == 'raw' ||
          NativeRuntimeEdgeAudit.host_transform_methods_match?(@host_contract_module, @host_transform_methods, @source_root)
        if @entry_contract == 'host_call_json_env'
          return false unless @entry_manifest.is_a?(Hash)
          return false unless Digest::SHA256.hexdigest(JSON.generate(@entry_manifest)) == @entry_manifest_sha256
          return false unless @entry_manifest['input_wat_sha256'] == @input_wat_sha256
          return false unless @entry_manifest['output_wat_sha256'] == @wat_sha256
          return false unless @entry_manifest['raw_body_private'] == true && @entry_manifest['deletion_authority'] == false
          return false unless @entry_manifest['profile'] == @host_contract_module::PROFILE_SPEC
        end
        true
      rescue AuditRejected, ArgumentError, TypeError
        false
      end

      def to_h
        deep_freeze({
          'version' => @version,
          'status' => 'AUDITED_MAY_CALL_BOUNDARY_NOT_AUTHORIZED',
          'selection_authorized' => false,
          'retention_authorized' => false,
          'proof_scope' => 'native may-call/selector retention only; no NORMAL/RAISE types, effects, world, heap, callback-body, or compiler selection proof',
          'wat_sha256' => @wat_sha256,
          'input_wat_sha256' => @input_wat_sha256,
          'entry_contract' => @entry_contract,
          'host_codec_entry_contract' => @entry_manifest,
          'snapshot_sha256' => @snapshot_sha256,
          'symbol_ids_sha256' => @symbol_ids_sha256,
          'compiler_sources_sha256' => @compiler_sources_sha256,
          'environment_sha256' => @environment_sha256,
          'generator_context_sha256' => @generator_context_sha256,
          'coverage' => @report.fetch('coverage'),
          'selector_supersets' => @report.fetch('selector_supersets'),
          'retention_rules' => @report.fetch('retention_rules'),
          'native_reentry_activation_contracts' => @report.fetch('native_reentry_activation_contracts'),
          'direct_irep_reentry_obligations' => @report.fetch('direct_irep_reentry_obligations'),
          'native_edges' => @report.fetch('native_edges'),
          'native_indirect_edges' => @report.fetch('native_indirect_edges'),
          'unsupported_call_syntax_sites' => @report.fetch('unsupported_call_syntax_sites'),
          'native_function_sha256' => @report.fetch('native_function_sha256')
        })
      end

      private

      def deep_freeze(value)
        case value
        when Hash
          value.each { |key, item| deep_freeze(key); deep_freeze(item) }
        when Array
          value.each { |item| deep_freeze(item) }
        end
        value.freeze
      end

      def immutable_copy(value)
        case value
        when Hash
          value.each_with_object({}) do |(key, item), copy|
            copy[immutable_copy(key)] = immutable_copy(item)
          end.freeze
        when Array
          value.map { |item| immutable_copy(item) }.freeze
        when String
          value.dup.freeze
        else
          value
        end
      end

      private_class_method :new
    end

    class Analyzer
      def initialize(wat, symbol_ids)
        raise AuditRejected, 'WAT input must be a String' unless wat.is_a?(String)
        raise AuditRejected, 'symbol table must be an in-process Hash' unless symbol_ids.is_a?(Hash)

        # Analyzer state is a private snapshot. In particular, the digest
        # memo below must never outlive mutable caller-owned bytes.
        @raw = wat.b.freeze
        @wat_sha256 = Digest::SHA256.hexdigest(@raw).freeze
        @symbol_ids = validate_symbol_ids(symbol_ids)
        @id_names = @symbol_ids.to_h { |name, id| [id, name] }
        @code = mask_noncode(@raw)
        @spans = function_spans(@code)
        # Keep the first match to preserve Array#find semantics if malformed
        # input happens to contain duplicate function names.
        @spans_by_name = {}
        @spans.each { |span| @spans_by_name[span.name] ||= span }
        @function_sha256_cache = {}
        @starts = @spans.map(&:start)
        @calls = []
        @calls_by_callee = Hash.new { |hash, key| hash[key] = [] }
        @function_ast_cache = {}
        @native_rows = []
        @aot_rows_digest = Digest::SHA256.new
        @aot_edge_counts = Hash.new(0)
        @aot_callsite_count = 0
        @all_target_counts = Hash.new(0)
        @indirect_rows = []
        @unsupported_call_syntax_rows = []
        @covered_call_offsets = Set.new
      end

      def analyze
        discover_calls
        rows = @native_rows.map { |call| classify_native_call(call) }
        indirect = classify_indirect_calls
        unknown = rows.count { |row| row['classification'] == 'unclassified_all_mapping_retention' }
        indirect_unknown = indirect.count { |row| row['classification'] == 'unclassified_all_irep_retention' }
        selector_rows = rows.select { |row| %w[ruby_dispatch metadata_observation].include?(row['selector_role']) }
        finite_rows = selector_rows.select { |row| row['selector_superset_ids'].is_a?(Array) }
        full_mapping = rows.any? do |row|
          row['retention_rule'] == 'retain_all_method_mappings' ||
            row['classification'] == 'unclassified_all_mapping_retention'
        end || indirect_unknown.positive? || @unsupported_call_syntax_rows.any?
        selector_unclassified = selector_rows.count { |row| row['classification'] == 'unclassified_all_mapping_retention' }
        native_by_callee = rows.group_by { |row| row['callee'] }.transform_values(&:length).sort.to_h
        all_finite_ids = finite_rows.flat_map { |row| row['selector_superset_ids'] }.uniq.sort
        all_finite_names = all_finite_ids.map { |id| @id_names.fetch(id, "@unresolved-symbol-id:#{id}") }.uniq.sort
        unresolved_finite_ids = all_finite_ids.reject { |id| @id_names.key?(id) }
        helper_function_names = NativeReentryActivationContracts.dsl.fetch('contracts').flat_map do |contract|
          contract.fetch('helper_functions', [])
        end.uniq.sort
        helper_function_hashes = helper_function_names.to_h do |name|
          [name, function_sha256(name)]
        end
        activation_contracts = NativeReentryActivationContracts.project_audit_rows(
          rows, function_hashes: helper_function_hashes)
        rows.sort_by! { |row| [row['offset'], row['callee']] }
        indirect.sort_by! { |row| row['offset'] }
        {
          'coverage' => {
            'wat_bytes' => @raw.bytesize,
            'wat_sha256' => @wat_sha256,
            'function_count' => @spans.length,
            'native_runtime_edge_coverage_complete' => unknown.zero? && indirect_unknown.zero? && @unsupported_call_syntax_rows.empty?,
            'native_runtime_callsite_count' => rows.length,
            'native_runtime_callsite_count_by_callee' => native_by_callee,
            'classified_native_callsite_count' => rows.length - unknown,
            'unclassified_native_callsite_count' => unknown,
            'unsupported_call_syntax_count' => @unsupported_call_syntax_rows.length,
            'selector_operand_callsite_count' => selector_rows.length,
            'finite_selector_superset_callsite_count' => finite_rows.length,
            'unclassified_selector_callsite_count' => selector_unclassified,
            'unresolved_finite_symbol_id_count' => unresolved_finite_ids.length,
            'aot_execution_callsite_count' => @aot_callsite_count,
            'aot_execution_callsite_counts_by_callee' => @aot_edge_counts.sort.to_h,
            'aot_execution_callsite_digest' => @aot_rows_digest.hexdigest,
            'all_selected_target_callsite_counts_by_callee' => @all_target_counts.sort.to_h,
            'native_indirect_callsite_count' => indirect.length,
            'classified_native_indirect_callsite_count' => indirect.length - indirect_unknown,
            'unclassified_indirect_callsite_count' => indirect_unknown
          },
          'selector_supersets' => {
            'finite_symbol_ids' => all_finite_ids,
            'finite_names' => all_finite_names,
            'unresolved_symbol_ids' => unresolved_finite_ids,
            'per_callsite' => selector_rows.map do |row|
              row.slice('site_id', 'owner', 'callee', 'offset', 'classification',
                'selector_role', 'selector_expression', 'selector_superset_ids',
                'selector_superset_names', 'source_reason', 'retention_rule')
            end
          },
          'retention_rules' => {
            'all_method_mappings' => full_mapping ? 'retain' : 'not_required_by_this_audit',
            'finite_selector_supersets' => 'retain the selector across both app and core maps; do not use this result to remove metadata',
            'unknown_or_producer_dependent_selector' => 'retain every mapping in both app and core maps',
            'unclassified_native_callsite' => 'retain every mapping and reject selection authorization',
            'metadata' => 'preserve full class/method metadata, aliases, visibility, Method parameters/arity/source_location, and lookup observations',
            'irep_bodies' => 'retain all unresolved execution roots; direct reentry obligations below are not discharged by edge counts'
          },
          'native_reentry_activation_contracts' => activation_contracts,
          'direct_irep_reentry_obligations' => reentry_obligations(rows, indirect),
          'native_edges' => rows,
          'native_indirect_edges' => indirect,
          'unsupported_call_syntax_sites' => @unsupported_call_syntax_rows.sort_by { |row| row['offset'] },
          'native_function_sha256' => native_function_sha256(rows, indirect)
        }
      end

      private

      def validate_symbol_ids(value)
        normalized = {}
        seen = {}
        value.each do |name, id|
          raise AuditRejected, 'symbol table entry is malformed' unless name.is_a?(String) && id.is_a?(Integer) && id >= 0
          raise AuditRejected, 'symbol table has duplicate IDs' if seen.key?(id)
          seen[id] = name
          normalized[name.dup.freeze] = id
        end
        normalized.freeze
      end

      # WAT lexical masking: nested block comments, line comments, and escaped
      # strings are blanked without changing offsets or line boundaries.
      def mask_noncode(raw)
        code = raw.dup
        index = 0
        length = raw.bytesize
        while index < length
          if raw.getbyte(index) == 59 && raw.getbyte(index + 1) == 59
            finish = raw.index("\n".b, index) || length
            blank_range(code, index, finish)
            index = finish
          elsif raw.getbyte(index) == 40 && raw.getbyte(index + 1) == 59
            start = index
            index += 2
            depth = 1
            while depth.positive?
              raise AuditRejected, 'unterminated nested WAT block comment' if index >= length
              first = raw.getbyte(index)
              second = raw.getbyte(index + 1)
              if first == 40 && second == 59
                depth += 1
                index += 2
              elsif first == 59 && second == 41
                depth -= 1
                index += 2
              else
                index += 1
              end
            end
            blank_range(code, start, index)
          elsif raw.getbyte(index) == 34
            start = index
            index += 1
            escaped = false
            closed = false
            while index < length
              byte = raw.getbyte(index)
              index += 1
              if escaped
                escaped = false
              elsif byte == 92
                escaped = true
              elsif byte == 34
                closed = true
                break
              end
            end
            raise AuditRejected, 'unterminated WAT string' unless closed
            blank_range(code, start, index)
          else
            index += 1
          end
        end
        code
      end

      def blank_range(code, start, finish)
        cursor = start
        while cursor < finish
          code.setbyte(cursor, 32) unless code.getbyte(cursor) == 10
          cursor += 1
        end
      end

      def function_spans(code)
        stack = []
        opened = {}
        spans = []
        cursor = 0
        while cursor < code.bytesize
          byte = code.getbyte(cursor)
          if byte == 40
            if stack.length == 1
              head = code.byteslice(cursor, 256)
              match = /\A\(func(?:\s+(\$[^\s()]+))?(?=[\s(])/n.match(head)
              if match
                opened[cursor] = match[1] || "@anonymous:#{cursor}"
              end
            end
            stack << cursor
          elsif byte == 41
            raise AuditRejected, 'unbalanced closing WAT parenthesis' if stack.empty?
            start = stack.pop
            name = opened.delete(start)
            spans << Span.new(start: start, finish: cursor + 1, name: name) if name
          end
          cursor += 1
        end
        raise AuditRejected, 'unbalanced WAT parentheses' unless stack.empty?
        spans.sort_by!(&:start)
        spans
      end

      PARAMETER_WITNESS_CALLEES = %w[
        $vm_expanded_keyword_send $vm_send_vcall $vm_backref_special $vm_core_try_conversion
      ].freeze

      def discover_calls
        @code.to_enum(:scan, TARGET_CALL_RX).each do
          match = Regexp.last_match
          callee = match[1]
          is_edge_target = RUNTIME_EDGE_CALLEES.include?(callee)
          is_parameter_witness = PARAMETER_WITNESS_CALLEES.include?(callee)
          next unless is_edge_target || is_parameter_witness
          owner = owner_at(match.begin(0))
          next unless owner
          @all_target_counts[callee] += 1 if is_edge_target
          aot_owner = owner.name.match?(/\A\$vm_aot_\d+\z/n)
          if aot_owner && is_edge_target
            @aot_callsite_count += 1
            @aot_edge_counts[callee] += 1
            @aot_rows_digest.update([match.begin(0), owner.name, callee].join("\0"))
            @aot_rows_digest.update("\n")
          end
          next unless is_parameter_witness || (is_edge_target && !aot_owner)
          expression = expression_at(match.begin(0))
          ref = CallRef.new(start: match.begin(0), finish: expression.finish,
            owner: owner.name, callee: callee, expression: expression)
          @covered_call_offsets << opcode_offset(match.begin(0))
          @calls_by_callee[callee] << ref if is_parameter_witness
          @native_rows << ref if is_edge_target && !aot_owner
        end
        @code.to_enum(:scan, INDIRECT_RX).each do
          match = Regexp.last_match
          owner = owner_at(match.begin(0))
          next unless owner
          opcode = /\A\(\s*(return_call_indirect|call_indirect|return_call_ref|call_ref)/n.match(@code.byteslice(match.begin(0), 64))&.[](1)
          opcode ||= 'call_indirect'
          expression = expression_at(match.begin(0))
          @covered_call_offsets << opcode_offset(match.begin(0))
          @indirect_rows << CallRef.new(start: match.begin(0), finish: expression.finish,
            owner: owner.name, callee: opcode, expression: expression)
        end

        # The emitter currently uses folded symbolic calls. Explicitly detect
        # unsupported flat, numeric-index, and reference-call forms so a future
        # emitter syntax change cannot silently shrink the census.
        @code.to_enum(:scan, CALL_OPCODE_RX).each do
          match = Regexp.last_match
          offset = match.begin(0)
          owner = owner_at(offset)
          next unless owner
          opcode = match[1]
          folded = folded_opcode?(offset)
          target = direct_call_target(offset, opcode) if %w[call return_call].include?(opcode)
          if folded && @covered_call_offsets.include?(offset)
            next
          elsif folded && target&.start_with?('$') && RUNTIME_EDGE_CALLEES.include?(target)
            # A symbolic edge call missed by the normal folded parser is an
            # unsupported structural variant, so count it as unclassified.
            add_unclassified_native_call(owner, target, offset, 'folded call form was not parsed by the audited edge scanner') unless owner.name.match?(/\A\$vm_aot_\d+\z/n)
          elsif folded && target && numeric_call_target?(target)
            add_unclassified_native_call(owner, "@numeric-call-target:#{target}", offset,
              'numeric function-index call is not bound to the symbol table and could target a native Ruby edge')
          elsif !folded && %w[call_indirect return_call_indirect call_ref return_call_ref].include?(opcode)
            add_unclassified_indirect_call(owner, opcode, offset,
              'flat or reference indirect-call form is outside the canonical emitter grammar')
          elsif !folded && %w[call return_call].include?(opcode) && target && RUNTIME_EDGE_CALLEES.include?(target)
            add_unclassified_native_call(owner, target, offset,
              'flat direct-call form is outside the canonical folded symbolic-call grammar')
          elsif !folded && %w[call return_call].include?(opcode) && target && numeric_call_target?(target)
            add_unclassified_native_call(owner, "@numeric-call-target:#{target}", offset,
              'flat numeric function-index call is not bound to the symbol table and could target a native Ruby edge')
          end
        end
      end

      def folded_opcode?(offset)
        cursor = offset - 1
        cursor -= 1 while cursor >= 0 && whitespace?(@code.getbyte(cursor))
        cursor >= 0 && @code.getbyte(cursor) == 40
      end

      def opcode_offset(expression_start)
        cursor = expression_start
        cursor += 1 while cursor < @code.bytesize && (whitespace?(@code.getbyte(cursor)) || @code.getbyte(cursor) == 40)
        cursor
      end

      def direct_call_target(offset, opcode)
        cursor = offset + opcode.bytesize
        cursor += 1 while whitespace?(@code.getbyte(cursor))
        start = cursor
        cursor += 1 while cursor < @code.bytesize && !whitespace?(@code.getbyte(cursor)) && @code.getbyte(cursor) != 40 && @code.getbyte(cursor) != 41
        return nil if cursor == start
        @code.byteslice(start, cursor - start).force_encoding(Encoding::UTF_8)
      end

      def numeric_call_target?(target)
        target.match?(/\A(?:-?\d+|0x[0-9a-fA-F]+)\z/n)
      end

      def add_unclassified_native_call(owner, callee, offset, reason)
        if owner.name.match?(/\A\$vm_aot_\d+\z/n)
          @unsupported_call_syntax_rows << {
            'site_id' => Digest::SHA256.hexdigest([@wat_sha256, offset, owner.name, callee].join("\0")),
            'owner' => owner.name, 'callee' => callee, 'offset' => offset,
            'classification' => 'unclassified_emitted_call_syntax',
            'source_reason' => reason,
            'retention_rule' => 'retain every method mapping and IREP candidate; reject selection authorization'
          }
          return
        end
        expression = Node.new(start: offset, finish: offset, children: ['call', callee])
        @native_rows << CallRef.new(start: offset, finish: offset, owner: owner.name,
          callee: callee, expression: expression, unclassified_reason: reason)
      end

      def add_unclassified_indirect_call(owner, opcode, offset, reason)
        @indirect_rows << CallRef.new(start: offset, finish: offset, owner: owner.name,
          callee: opcode, expression: Node.new(start: offset, finish: offset, children: [opcode]),
          unclassified_reason: reason)
      end

      def owner_at(offset)
        index = @starts.bsearch_index { |start| start > offset }
        index = index ? index - 1 : @spans.length - 1
        return nil if index.negative?
        span = @spans[index]
        span if offset < span.finish
      end

      def expression_at(start)
        depth = 0
        cursor = start
        while cursor < @code.bytesize
          byte = @code.getbyte(cursor)
          depth += 1 if byte == 40
          if byte == 41
            depth -= 1
            return parse_expression(start, cursor + 1) if depth.zero?
            raise AuditRejected, 'malformed WAT expression' if depth.negative?
          end
          cursor += 1
        end
        raise AuditRejected, 'unterminated WAT expression'
      end

      Node = Struct.new(:start, :finish, :children, keyword_init: true)

      def parse_expression(start, expected_finish = nil)
        raise AuditRejected, 'expected a folded WAT expression' unless @code.getbyte(start) == 40
        children = []
        cursor = start + 1
        while cursor < @code.bytesize
          cursor += 1 while whitespace?(@code.getbyte(cursor))
          byte = @code.getbyte(cursor)
          if byte == 41
            finish = cursor + 1
            raise AuditRejected, 'expression boundary mismatch' if expected_finish && finish != expected_finish
            return Node.new(start: start, finish: finish, children: children)
          elsif byte == 40
            child = expression_at(cursor)
            children << child
            cursor = child.finish
          else
            atom_start = cursor
            cursor += 1 while cursor < @code.bytesize && !whitespace?(@code.getbyte(cursor)) && @code.getbyte(cursor) != 40 && @code.getbyte(cursor) != 41
            raise AuditRejected, 'empty WAT atom' if cursor == atom_start
            children << @code.byteslice(atom_start, cursor - atom_start).force_encoding(Encoding::UTF_8)
          end
        end
        raise AuditRejected, 'unterminated folded WAT expression'
      end

      def whitespace?(byte)
        byte == 9 || byte == 10 || byte == 13 || byte == 32
      end

      def classify_native_call(call)
        site_id = site_id_for(call)
        base = {'site_id' => site_id, 'owner' => call.owner, 'callee' => call.callee,
          'offset' => call.start, 'owner_function_sha256' => function_sha256(call.owner)}
        return unclassified_row(base, call.unclassified_reason) if call.unclassified_reason
        case call.callee
        when '$vm_send', '$vm_lookup', '$vm_object_hook'
          classify_selector_call(call, base)
        when '$vm_object_exec_method'
          reentry_row(call, base, 'method_irep_execution', reentry_reason(call.owner, call.callee))
        when '$vm_resume'
          reentry_row(call, base, 'saved_continuation_resume', 'target IREP comes from the saved continuation/frame producer; retain the producer closure and all frame IREPs')
        when '$vm_exec'
          reentry_row(call, base, 'direct_irep_execution', exec_reentry_reason(call.owner))
        when '$vm_object_call_closure'
          reentry_row(call, base, 'saved_closure_execution', 'closure descriptor and child IREP provenance are required; unknown saved Closure producers retain all candidate IREPs')
        else
          unclassified_row(base, 'unrecognized native runtime execution edge target')
        end
      end

      def classify_selector_call(call, base)
        arguments = call.expression.children.drop(2)
        selector_arg_index = 1
        selector = arguments[selector_arg_index]
        unless selector
          return unclassified_row(base, 'selector operand is absent from folded call expression')
        end
        expression_text = @code.byteslice(selector.start, selector.finish - selector.start).strip
        base['selector_expression'] = expression_text.force_encoding(Encoding::UTF_8)

        if call.callee == '$vm_lookup'
          return metadata_lookup_row(call, base, selector, expression_text)
        end

        ids = finite_i32(selector, call.owner, call.start)
        source_reason = nil
        classification = 'finite_selector_superset'
        incoming_forward = false

        if ids.nil? && selector.is_a?(Node) && selector.children.first == 'local.get'
          local_name = selector.children[1]
          ids = finite_local_source(call.owner, local_name, call.start, Set.new)
          source_reason = 'finite local assignments or all emitted direct caller arguments in the same WAT'
        end

        if ids.nil? && call.owner == '$vm_core_try_conversion' && selector.children.first == 'local.get'
          ids = finite_parameter_values(call.owner, '$name', Set.new)
          source_reason = 'union of every actual direct helper caller argument for the incoming name parameter'
        end

        if ids.nil? && call.owner == '$vm_expanded_keyword_send' && selector.children.first == 'local.get' && selector.children[1] == '$name'
          ids = finite_parameter_values(call.owner, '$name', Set.new)
          source_reason = 'forwarded incoming RITE selector; all emitted direct helper callers are scanned'
          classification = 'incoming_selector_forwarding'
          incoming_forward = true
        elsif ids.nil? && call.owner == '$vm_send_vcall' && selector.children.first == 'local.get' && selector.children[1] == '$name'
          ids = finite_parameter_values(call.owner, '$name', Set.new)
          source_reason = 'forwarded incoming selector; no finite direct caller witness, so widen to all mappings'
          classification = 'incoming_selector_forwarding'
          incoming_forward = true
        elsif ids.nil? && call.owner == '$vm_backref_special' && selector.children.first == 'local.get' && selector.children[1] == '$method'
          ids = finite_local_source(call.owner, '$method', call.start, Set.new)
          source_reason = 'finite method-selector producer assignments in the backreference helper'
          classification = ids ? 'finite_selector_superset' : 'producer_dependent_dynamic_edge'
        end

        if ids.nil? && !incoming_forward
          classification, source_reason = producer_dynamic_kind(call, selector, expression_text)
        end

        if ids
          names = ids.sort.map { |id| @id_names[id] || "@unresolved-symbol-id:#{id}" }
          unresolved = ids.reject { |id| @id_names.key?(id) }
          return base.merge('classification' => classification, 'selector_role' => 'ruby_dispatch',
            'selector_superset_ids' => ids.to_a.sort, 'selector_superset_names' => names.sort.uniq,
            'unresolved_symbol_ids' => unresolved.sort, 'source_reason' => source_reason || 'folded i32.const/select expression',
            'retention_rule' => unresolved.empty? ? 'retain_selector_in_both_method_maps' : 'retain_all_method_mappings')
        end

        base.merge('classification' => classification, 'selector_role' => 'ruby_dispatch',
          'selector_superset_ids' => nil, 'selector_superset_names' => nil,
          'source_reason' => source_reason || 'selector source not finite in this WAT context; retain all mappings',
          'retention_rule' => 'retain_all_method_mappings')
      end

      def metadata_lookup_row(call, base, selector, expression_text)
        ids = finite_i32(selector, call.owner, call.start)
        source_reason = 'vm_lookup observes lookup/Method/alias/visibility metadata and does not itself execute the found Ruby body'
        if ids.nil? && selector.is_a?(Node) && selector.children.first == 'local.get'
          local_name = selector.children[1]
          ids = finite_local_source(call.owner, local_name, call.start, Set.new)
          if ids
            source_reason = 'finite local selector set for metadata lookup; execution remains a separate edge'
          else
            source_reason = 'dynamic metadata lookup only; preserve lookup-visible metadata, and use a separate execution edge for bodies'
          end
        end
        if ids
          names = ids.sort.map { |id| @id_names[id] || "@unresolved-symbol-id:#{id}" }
          base.merge('classification' => 'metadata_only_lookup', 'selector_role' => 'metadata_observation',
            'selector_expression' => expression_text.strip.force_encoding(Encoding::UTF_8),
            'selector_superset_ids' => ids.to_a.sort, 'selector_superset_names' => names.sort.uniq,
            'unresolved_symbol_ids' => ids.reject { |id| @id_names.key?(id) }.sort,
            'source_reason' => source_reason, 'retention_rule' => 'preserve_lookup_and_method_metadata')
        else
          base.merge('classification' => 'metadata_only_lookup', 'selector_role' => 'metadata_observation',
            'selector_expression' => expression_text.strip.force_encoding(Encoding::UTF_8),
            'selector_superset_ids' => nil, 'selector_superset_names' => nil,
            'source_reason' => source_reason, 'retention_rule' => 'preserve_all_lookup_and_method_metadata')
        end
      end

      def producer_dynamic_kind(call, selector, expression_text)
        owner = call.owner
        if expression_text.include?('$vm_native_enum_name')
          ['producer_dependent_dynamic_edge', 'Enumerator name producer can encode an arbitrary Symbol ID from custom to_enum/enum_for state; preserve all mappings']
        elsif owner == '$vm_native_send' || (owner == '$vm_send' && expression_text.include?('$vm_name'))
          ['producer_dependent_dynamic_edge', 'native send/Symbol#to_proc selector producer has no finite Ruby receiver context here; preserve all mappings']
        elsif owner == '$vm_object_super'
          ['producer_dependent_dynamic_edge', 'SUPER original selector depends on active caller/alias context; preserve all mappings and alias metadata']
        elsif owner == '$vm_object_method_call'
          ['producer_dependent_dynamic_edge', 'Method#call selector depends on saved Method descriptor provenance; preserve all mappings and descriptors']
        elsif owner == '$vm_collection_equal' && selector.is_a?(Node)
          ['producer_dependent_dynamic_edge', 'equality dispatch selector is value-produced; preserve all mappings']
        elsif owner == '$vm_object_hook'
          ['producer_dependent_dynamic_edge', 'hook name depends on method mutation producer; preserve all hook mappings']
        else
          ['producer_dependent_dynamic_edge', 'unknown dynamic selector producer; safely retain every mapping in app and core maps']
        end
      end

      def finite_i32(node, owner = nil, site_offset = nil)
        return nil unless node.is_a?(Node) && node.children.first.is_a?(String)
        items = node.children
        case items.first
        when 'i32.const'
          token = items[1]
          return nil unless token.is_a?(String) && SYMBOL_ID_RX.match?(token)
          value = Integer(token, 0)
          value >= 0 ? Set[value] : nil
        when 'select'
          left = finite_source(node.children[1], owner, site_offset, Set.new)
          right = finite_source(node.children[2], owner, site_offset, Set.new)
          left && right ? left | right : nil
        when 'if'
          branches = items.select { |item| item.is_a?(Node) && %w[then else].include?(item.children.first) }
          return nil unless branches.map { |branch| branch.children.first }.sort == %w[else then]
          values = branches.map do |branch|
            result_expression = branch.children.last
            finite_source(result_expression, owner, site_offset, Set.new)
          end
          values.any?(&:nil?) ? nil : values.reduce(Set.new, :|)
        else
          nil
        end
      rescue ArgumentError
        nil
      end

      def finite_source(node, owner, site_offset, seen)
        values = finite_i32(node, owner, site_offset)
        return values if values
        return nil unless node.is_a?(Node) && node.children.first == 'local.get' && owner

        local_name = node.children[1]
        finite_local_source(owner, local_name, site_offset || Float::INFINITY, seen)
      end

      def finite_local_source(owner, local_name, site_offset, seen)
        key = [owner, local_name]
        return nil unless seen.add?(key)
        body = function_ast(owner)
        return nil unless body
        assignments = []
        walk_nodes(body) do |node|
          next unless %w[local.set local.tee].include?(node.children.first)
          next unless node.children[1] == local_name
          assignments << node
        end
        params = function_parameters(owner)
        incoming_seen = seen.dup
        incoming_seen.delete(key)
        incoming = params.include?(local_name) ? finite_parameter_values(owner, local_name, incoming_seen) : nil
        return nil if assignments.empty? && incoming.nil?

        direct_assignments = body.children.select do |node|
          node.is_a?(Node) && %w[local.set local.tee].include?(node.children.first) && node.children[1] == local_name
        end
        if assignments.length == 1 && direct_assignments.length == 1 && assignments.first.start < site_offset
          assigned = finite_source(assignments.first.children.last, owner, site_offset, seen.dup)
          return incoming ? (assigned && assigned | incoming) : assigned
        end

        # Multiple conditional assignments are safe only when every arm is a
        # finite selector and a top-level assignment establishes a value before
        # the call. This covers finite producer locals such as backreference
        # method names without treating an arbitrary incoming local as finite.
        initial = direct_assignments.find { |node| node.start < site_offset }
        return nil unless initial || incoming
        current = incoming ? incoming.dup : Set.new
        assignments.each do |assignment|
          values = finite_source(assignment.children.last, owner, site_offset, seen.dup)
          return nil unless values
          current |= values
        end
        current.empty? ? nil : current
      end

      def finite_parameter_values(function_name, param_name, seen)
        key = [function_name, param_name]
        return nil unless seen.add?(key)
        params = function_parameters(function_name)
        index = params.index(param_name)
        return nil unless index
        refs = @calls_by_callee[function_name]
        return nil if refs.empty?
        values = Set.new
        refs.each do |ref|
          args = call_arguments(ref)
          actual = args[index]
          return nil unless actual
          incoming = finite_source(actual, ref.owner, ref.start, seen.dup)
          return nil unless incoming
          values |= incoming
        end
        values.empty? ? nil : values
      end

      def call_arguments(ref)
        ref.expression.children.drop(2)
      end

      def function_parameters(function_name)
        ast = function_ast(function_name)
        return [] unless ast
        params = []
        ast.children.each do |node|
          next unless node.is_a?(Node)
          break if %w[result local].include?(node.children.first)
          next unless node.children.first == 'param'
          params << node.children[1] if node.children[1].is_a?(String) && node.children[1].start_with?('$')
          params << nil unless node.children[1].is_a?(String) && node.children[1].start_with?('$')
        end
        params
      end

      def function_ast(function_name)
        return @function_ast_cache[function_name] if @function_ast_cache.key?(function_name)
        span = @spans_by_name[function_name]
        @function_ast_cache[function_name] = span ? parse_expression(span.start, span.finish) : nil
      end

      def walk_nodes(node, &block)
        return unless node.is_a?(Node)
        block.call(node)
        node.children.each { |child| walk_nodes(child, &block) if child.is_a?(Node) }
      end

      def classify_indirect_calls
        @indirect_rows.map do |call|
          if call.unclassified_reason || call.callee.match?(/_ref\z/n)
            {'site_id' => site_id_for(call), 'owner' => call.owner, 'callee' => call.callee,
              'offset' => call.start, 'classification' => 'unclassified_all_irep_retention',
              'retention_rule' => 'retain every IREP target and reject selection authorization',
              'source_reason' => call.unclassified_reason || 'reference call has unresolved table/operand provenance'}
          elsif call.owner == '$vm_exec_object_body'
            {'site_id' => site_id_for(call), 'owner' => call.owner, 'callee' => 'call_indirect',
              'offset' => call.start, 'classification' => 'direct_irep_reentry',
              'subtype' => 'aot_dispatch_table_indirect',
              'retention_rule' => 'retain every IREP target that can enter the generated AOT table; also require the selected IREP root map',
              'source_reason' => 'dispatch-table target slot provenance must be tied to exact active IREP IDs'}
          elsif call.owner.match?(/\A\$vm_aot_\d+\z/n)
            {'site_id' => site_id_for(call), 'owner' => call.owner, 'callee' => 'call_indirect',
              'offset' => call.start, 'classification' => 'aot_generated_indirect_call',
              'retention_rule' => 'covered by the exact IREP execution-selector closure',
              'source_reason' => 'AOT body site; selector and IREP provenance belong to the normalized RITE closure'}
          else
            {'site_id' => site_id_for(call), 'owner' => call.owner, 'callee' => 'call_indirect',
              'offset' => call.start, 'classification' => 'unclassified_all_irep_retention',
              'retention_rule' => 'retain every IREP and reject selection authorization',
              'source_reason' => 'indirect call target is not one of the audited AOT dispatch forms'}
          end
        end
      end

      def reentry_row(call, base, subtype, reason)
        base.merge('classification' => 'direct_irep_reentry', 'subtype' => subtype,
          'selector_role' => 'irep_execution', 'selector_superset_ids' => nil,
          'selector_superset_names' => nil, 'source_reason' => reason,
          'retention_rule' => 'retain the target execution root, its saved Closure/Method/fixed-helper/child/autoload provenance, and all unresolved IREP targets')
      end

      def reentry_reason(owner, callee)
        case owner
        when '$core_fixed_send'
          'fixed helper wrapper dispatches its bound saved IREP; retain every wrapper target and corresponding app/core method metadata'
        when '$vm_send'
          'normal dispatch, method_missing, or saved Method branch may execute an IREP; retain exact dispatch winner or all mappings when producer is unknown'
        when '$vm_object_super'
          'SUPER execution depends on original active method name and alias winner; retain caller roots and alias metadata'
        when '$vm_object_method_call'
          'Method#call executes the IREP stored in a saved Method descriptor; retain descriptor producers and unknown targets'
        when '$vm_object_hook'
          'hook lookup result is executed directly; retain all hook caller roots and unknown hook mappings'
        when '$vm_object_missing_send'
          'method_missing lookup result is executed directly; retain the complete missing-method path'
        when '$vm_object_constant_get'
          'const_missing lookup result is executed directly; source-constant fallback remains a Ruby execution edge'
        when '$vm_object_respond_dispatch'
          'respond_to_missing? lookup result is executed directly; retain the metadata and callback target'
        when '$vm_object_copy'
          'initialize_clone/initialize_dup/initialize_copy lookup result is executed directly; preserve copy-hook metadata and bodies'
        else
          "#{owner} calls #{callee}; retain all unresolved method and IREP execution roots"
        end
      end

      def exec_reentry_reason(owner)
        case owner
        when '$vm_object_eval'
          'instance_eval/class_eval/module_eval and exec variants reject a non-Closure block; the accepted Closure descriptor supplies child IREP at offset 32, captured env at 48, and flags at 36. String source is not compiled or executed here. Retain every possible block producer and child IREP; its body may still reach method/alias/visibility/include/constant mutation operations.'
        when '$vm_object_class_new'
          'Class/Module.new block execution reads the saved block Closure child IREP at offset 32, captured env at 48, and flags at 36. Retain every possible block producer and child IREP, plus the class-inherited hook path.'
        when '$vm_object_exec_method'
          'method execution target is the selected saved IREP; retain the exact method/alias winner and all app/core map candidates when the receiver or selector producer is unknown'
        when '$vm_object_exec_body'
          'direct generated-body entry consumes an IREP id; retain exact child/direct roots and all unresolved IREP candidates'
        when '$vm_object_call_closure'
          'Closure#call executes the saved Closure descriptor child IREP and captured environment; retain every possible descriptor producer and child IREP'
        when '$vm_resume'
          'continuation resume executes a frame-produced IREP with captured environment; retain all saved continuation/frame IREPs reachable from retained roots'
        else
          "#{owner} invokes vm_exec from a runtime producer; require exact method/closure/fixed/child/autoload roots, not only this edge count"
        end
      end

      def unclassified_row(base, reason)
        base.merge('classification' => 'unclassified_all_mapping_retention',
          'selector_role' => 'unknown_native_edge', 'selector_superset_ids' => nil,
          'selector_superset_names' => nil, 'source_reason' => reason,
          'retention_rule' => 'retain_all_method_mappings')
      end

      def site_id_for(call)
        Digest::SHA256.hexdigest([@wat_sha256, call.start, call.owner, call.callee].join("\0"))
      end

      def function_sha256(owner)
        return @function_sha256_cache[owner] if @function_sha256_cache.key?(owner)
        span = @spans_by_name[owner]
        @function_sha256_cache[owner] = span ? Digest::SHA256.hexdigest(@raw.byteslice(span.start, span.finish - span.start)) : nil
      end

      def native_function_sha256(rows, indirect)
        names = (rows.map { |row| row['owner'] } + indirect.map { |row| row['owner'] }).uniq.sort
        names.to_h { |name| [name, function_sha256(name)] }
      end

      def reentry_obligations(rows, indirect)
        reentries = rows.select { |row| row['classification'] == 'direct_irep_reentry' }
        {
          'direct_irep_reentry_count' => reentries.length + indirect.count { |row| row['classification'] == 'direct_irep_reentry' },
          'edge_rows_are_not_root_proof' => true,
          'required_roots' => [
            'all saved Closure descriptors and their child IREPs',
            'all saved Method descriptors, aliases, visibility, arity/parameters/source_location, and every Method producer',
            'all fixed helper wrappers and their exact bound IREP targets',
            'all runtime-generated direct children and method definition/mixin/constant hook targets',
            'all block Closure producers used by instance_eval/class_eval/module_eval/exec and Class/Module.new, including their captured environments and child IREPs',
            'all source-constant lookup paths including const_missing and respond_to_missing?',
            'all autoload and pending source-loader roots',
            'all saved continuation frame IREPs reachable from retained execution'
          ],
          'all_dynamic_or_unresolved_irep_targets' => 'retain all candidate IREPs',
          'proof_scope' => 'native direct execution-edge census only; root closure must be joined in process by the selector execution analyzer'
        }
      end
    end

    ISSUANCE_TOKEN = Object.new.freeze
    private_constant :ISSUANCE_TOKEN

    def audit_generator(generator, entry_contract: 'raw')
      raise AuditRejected, 'unknown generator entry contract' unless %w[raw host_call_json_env].include?(entry_contract)
      generator_class = generator.class
      expected_class = ChiburuPrototype.const_get(:GenericGenerator, false) if ChiburuPrototype.const_defined?(:GenericGenerator, false)
      raise AuditRejected, 'GenericGenerator must be loaded' unless expected_class
      raise AuditRejected, 'audit requires the exact GenericGenerator class object' unless generator_class.equal?(expected_class)
      method = generator.method(:generate)
      generator_methods = self.class.generator_method_chain(generator)
      root = compiler_source_root(method.source_location.fetch(0))
      host_contract_module = nil
      host_transform_methods = nil
      if entry_contract == 'host_call_json_env'
        require_relative 'host_codec_entry_contract'
        host_contract_module, host_transform_methods = self.class.capture_host_transform_methods(root)
      end
      before_source = self.class.compiler_source_digest(root)
      before_environment = self.class.environment_digest
      snapshot = generator.instance_variable_get(:@snapshot)
      symbol_ids = generator.instance_variable_get(:@symbol_ids)
      raise AuditRejected, 'generator snapshot or symbol IDs are unavailable' unless snapshot.is_a?(Hash) && symbol_ids.is_a?(Hash)
      classes_map = snapshot.fetch('classes')
      app_method_map = snapshot.fetch('methods')
      core_method_map = snapshot['core_methods']
      before_snapshot = self.class.stable_digest(snapshot)
      before_symbol_ids = symbol_ids.dup
      before_context = self.class.generator_context_digest(generator)

      input_wat = generator.generate
      raise AuditRejected, 'GenericGenerator did not emit WAT bytes' unless input_wat.is_a?(String)
      expected_symbol_ids = self.class.expected_emission_symbol_ids(generator, before_symbol_ids)
      validate_current_emission_context!(generator: generator, generator_class: generator_class,
        generator_method: method, generator_methods: generator_methods, snapshot: snapshot,
        classes_map: classes_map, app_method_map: app_method_map, core_method_map: core_method_map,
        symbol_ids: symbol_ids, expected_symbol_ids: expected_symbol_ids,
        snapshot_sha256: before_snapshot, generator_context_sha256: before_context,
        source_root: root, compiler_sources_sha256: before_source,
        environment_sha256: before_environment)

      input_wat_sha256 = Digest::SHA256.hexdigest(input_wat.b)
      emitted_wat = input_wat
      entry_manifest = nil
      if entry_contract == 'host_call_json_env'
        raise AuditRejected, 'HostCodec transformation methods changed before transformation' unless
          self.class.host_transform_methods_match?(host_contract_module, host_transform_methods, root)
        emitted_wat, entry_manifest = host_contract_module.apply(input_wat, opt_in: true)
        raise AuditRejected, 'HostCodec transform did not emit WAT bytes and a manifest' unless
          emitted_wat.is_a?(String) && entry_manifest.is_a?(Hash)
        raise AuditRejected, 'HostCodec transformation methods changed during transformation' unless
          self.class.host_transform_methods_match?(host_contract_module, host_transform_methods, root)
        raise AuditRejected, 'HostCodec transformation output is not bound to its exact input and output bytes' unless
          entry_manifest['input_wat_sha256'] == input_wat_sha256 &&
            entry_manifest['output_wat_sha256'] == Digest::SHA256.hexdigest(emitted_wat.b) &&
            entry_manifest['deletion_authority'] == false && entry_manifest['raw_body_private'] == true &&
            entry_manifest['profile'] == host_contract_module::PROFILE_SPEC
      end

      # Host transformation is part of the same issuance interval. Recheck all
      # mutable compiler inputs after it and bind the audit to its final WAT.
      validate_current_emission_context!(generator: generator, generator_class: generator_class,
        generator_method: method, generator_methods: generator_methods, snapshot: snapshot,
        classes_map: classes_map, app_method_map: app_method_map, core_method_map: core_method_map,
        symbol_ids: symbol_ids, expected_symbol_ids: expected_symbol_ids,
        snapshot_sha256: before_snapshot, generator_context_sha256: before_context,
        source_root: root, compiler_sources_sha256: before_source,
        environment_sha256: before_environment)
      raise AuditRejected, 'HostCodec transformation methods changed before Result issuance' if entry_contract == 'host_call_json_env' &&
        !self.class.host_transform_methods_match?(host_contract_module, host_transform_methods, root)

      report = Analyzer.new(emitted_wat, symbol_ids).analyze
      Result.send(:new, token: ISSUANCE_TOKEN, generator: generator,
        generator_class: generator_class, generator_method: method,
        generator_methods: generator_methods,
        snapshot: snapshot, classes_map: classes_map,
        app_method_map: app_method_map, core_method_map: core_method_map,
        symbol_ids: symbol_ids, emitted_wat: emitted_wat, source_root: root,
        source_sha256: before_source, environment_sha256: before_environment,
        generator_context_sha256: before_context,
        snapshot_sha256: before_snapshot, symbol_ids_sha256: self.class.stable_digest(symbol_ids),
        report: report, entry_contract: entry_contract,
        input_wat_sha256: input_wat_sha256, entry_manifest: entry_manifest,
        host_contract_module: host_contract_module,
        host_transform_methods: host_transform_methods)
    end

    def validate_current_emission_context!(generator:, generator_class:, generator_method:, generator_methods:,
                                          snapshot:, classes_map:, app_method_map:, core_method_map:,
                                          symbol_ids:, expected_symbol_ids:,
                                          snapshot_sha256:, generator_context_sha256:,
                                          source_root:, compiler_sources_sha256:, environment_sha256:)
      raise AuditRejected, 'generator class identity changed during emission' unless generator.class.equal?(generator_class)
      raise AuditRejected, 'generator method identity changed during emission' unless generator.method(:generate) == generator_method
      raise AuditRejected, 'generator method chain changed during emission' unless
        self.class.generator_method_chain_matches?(generator, generator_methods)
      raise AuditRejected, 'compiler source bundle changed during emission' unless
        self.class.compiler_source_digest(source_root) == compiler_sources_sha256
      raise AuditRejected, 'compiler environment changed during emission' unless self.class.environment_digest == environment_sha256
      raise AuditRejected, 'snapshot identity changed during emission' unless generator.instance_variable_get(:@snapshot).equal?(snapshot)
      raise AuditRejected, 'snapshot class map identity changed during emission' unless snapshot.fetch('classes').equal?(classes_map)
      raise AuditRejected, 'snapshot method map identity changed during emission' unless snapshot.fetch('methods').equal?(app_method_map)
      raise AuditRejected, 'snapshot core method map identity changed during emission' unless
        snapshot.key?('core_methods') ? snapshot.fetch('core_methods').equal?(core_method_map) : core_method_map.nil?
      raise AuditRejected, 'symbol table identity changed during emission' unless generator.instance_variable_get(:@symbol_ids).equal?(symbol_ids)
      raise AuditRejected, 'snapshot changed during emission' unless self.class.stable_digest(snapshot) == snapshot_sha256
      raise AuditRejected, 'symbol table changed outside source-owned StringRuntime additions' unless symbol_ids == expected_symbol_ids
      raise AuditRejected, 'generator emission context changed during emission' unless
        self.class.generator_context_digest(generator) == generator_context_sha256
      true
    end

    def self.stable_digest(value)
      Digest::SHA256.hexdigest(JSON.generate(canonical_value(value)))
    rescue JSON::GeneratorError, TypeError
      raise AuditRejected, 'compiler context contains values outside the stable JSON snapshot domain'
    end

    def self.capture_host_transform_methods(source_root)
      raise AuditRejected, 'HostCodec entry contract is not loaded' unless
        ChiburuPrototype.const_defined?(:HostCodecEntryContract, false)
      contract = ChiburuPrototype.const_get(:HostCodecEntryContract, false)
      names = contract.const_get(:TRANSFORMATION_METHOD_NAMES, false)
      raise AuditRejected, 'HostCodec transformation method inventory is malformed' unless names.is_a?(Array) && names.frozen?
      actual_names = contract.singleton_methods(false).sort
      raise AuditRejected, 'HostCodec transformation method inventory differs from loaded methods' unless actual_names == names.sort
      expected_path = File.expand_path(File.join(source_root, 'lib', 'host_codec_entry_contract.rb'))
      methods = names.sort.map do |name|
        method = contract.method(name)
        location = method.source_location
        raise AuditRejected, "HostCodec transform method #{name} has a foreign owner" unless method.owner.equal?(contract.singleton_class)
        raise AuditRejected, "HostCodec transform method #{name} is not source-owned" unless
          location && File.expand_path(location.fetch(0)) == expected_path
        [name, method].freeze
      end.freeze
      [contract, methods]
    rescue NameError, TypeError, SystemCallError => error
      raise AuditRejected, "cannot bind HostCodec transformation methods: #{error.class}"
    end

    def self.host_transform_methods_match?(contract, expected_methods, source_root)
      return false unless contract && expected_methods.is_a?(Array)
      return false unless ChiburuPrototype.const_defined?(:HostCodecEntryContract, false) &&
        ChiburuPrototype.const_get(:HostCodecEntryContract, false).equal?(contract)
      names = contract.const_get(:TRANSFORMATION_METHOD_NAMES, false)
      return false unless names.is_a?(Array) && names.frozen?
      actual_names = contract.singleton_methods(false).sort
      return false unless actual_names == names.sort
      return false unless expected_methods.map(&:first) == names.sort
      expected_path = File.expand_path(File.join(source_root, 'lib', 'host_codec_entry_contract.rb'))
      expected_methods.all? do |name, expected_method|
        current = contract.method(name)
        current == expected_method && current.owner.equal?(contract.singleton_class) &&
          current.source_location && File.expand_path(current.source_location.fetch(0)) == expected_path
      end
    rescue NameError, TypeError, SystemCallError
      false
    end

    def self.host_manifest_matches_final_wat?(manifest, emitted_wat, input_wat_sha256)
      return false unless manifest.is_a?(Hash) && emitted_wat.is_a?(String)
      return false unless ChiburuPrototype.const_defined?(:HostCodecEntryContract, false)
      return false unless manifest['input_wat_sha256'] == input_wat_sha256
      return false unless manifest['output_wat_sha256'] == Digest::SHA256.hexdigest(emitted_wat.b)

      contract = ChiburuPrototype.const_get(:HostCodecEntryContract, false)
      contract.validate_final_output!(output_wat: emitted_wat, manifest: manifest) == true
    rescue ArgumentError, KeyError, TypeError, NoMethodError, SystemCallError
      false
    end

    def self.canonical_value(value)
      case value
      when Hash
        value.keys.sort_by(&:to_s).to_h { |key| [key.to_s, canonical_value(value.fetch(key))] }
      when Array
        value.map { |item| canonical_value(item) }
      when Set
        value.map { |item| canonical_value(item) }.sort_by { |item| JSON.generate(item) }
      when String, Integer, TrueClass, FalseClass, NilClass, Float
        value
      else
        raise TypeError, "unsupported compiler context value #{value.class}"
      end
    end
    private_class_method :canonical_value

    GENERATOR_CONTEXT_IVARS = %i[
      @saved_snapshot_irep_ids @saved_snapshot_method_names @specialize @trim
      @retention_mode @full_direct @full_retention @full_direct_body_sharing
      @full_direct_readonly_table_sharing @full_direct_continuation_boundary_compression
      @full_direct_pure_pc_update_elision @full_direct_i32_constant_fold
      @full_direct_dispatch_table @full_direct_event_outlining @active_ids
      @active_methods @method_aot @dynamic_names @required_opcodes
      @required_builtins @runtime_symbol_ids @runtime_layouts @symbols @ivars
      @class_scoped_owner_names @class_scoped_selection_applied
      @primitive_call_free_owner_names @primitive_call_free_selection_applied
    ].freeze

    # ExecutionCompiler loads these source-owned wrappers around the base
    # GenericGenerator#generate method. Bind the full exact method chain so a
    # prepended or singleton replacement cannot mint evidence, while allowing
    # the compiler's real WAT post-processing wrappers.
    GENERATE_METHOD_OWNERS = %i[
      VmResources VmTimeParity ArrayCompletionRuntime GenericGenerator WatGenerator
    ].freeze

    def self.generator_method_chain(generator)
      expected_class = ChiburuPrototype.const_get(:GenericGenerator, false) if ChiburuPrototype.const_defined?(:GenericGenerator, false)
      raise AuditRejected, 'audit requires the exact GenericGenerator class object' unless expected_class && generator.class.equal?(expected_class)
      chain = []
      method = generator.method(:generate)
      while method
        chain << method
        method = method.super_method
      end
      expected_owners = GENERATE_METHOD_OWNERS.map do |name|
        raise AuditRejected, "expected generator wrapper #{name} is not loaded" unless ChiburuPrototype.const_defined?(name, false)
        ChiburuPrototype.const_get(name, false)
      end
      raise AuditRejected, 'generate method chain differs from the source-owned GenericGenerator wrapper chain' unless
        chain.map(&:owner) == expected_owners
      chain.freeze
    end

    def self.generator_method_chain_matches?(generator, expected_chain)
      current = generator_method_chain(generator)
      current.length == expected_chain.length && current.zip(expected_chain).all? { |left, right| left == right }
    rescue AuditRejected, NameError
      false
    end

    # StringRuntime materializes primitive selectors while assembling its
    # generated builtin table. Permit only those source-declared additions,
    # in their deterministic insertion order; the audited symbol table is the
    # final table that actually corresponds to emitted WAT.
    def self.expected_emission_symbol_ids(generator, initial_ids)
      string_runtime = ChiburuPrototype.const_get(:StringRuntime, false) if ChiburuPrototype.const_defined?(:StringRuntime, false)
      raise AuditRejected, 'source-owned StringRuntime primitive inventory is unavailable' unless string_runtime && string_runtime.const_defined?(:PRIMITIVES, false)
      expected = initial_ids.dup
      trim = generator.instance_variable_get(:@trim)
      dynamic_names = generator.instance_variable_get(:@dynamic_names)
      required_builtins = Array(generator.instance_variable_get(:@required_builtins))
      string_runtime.const_get(:PRIMITIVES, false).each do |name|
        next if trim && !dynamic_names && !required_builtins.include?(name)
        expected[name] ||= (expected.values.max || 0) + 1
      end
      expected
    end

    def self.generator_context_digest(generator)
      material = GENERATOR_CONTEXT_IVARS.each_with_object({}) do |name, context|
        next unless generator.instance_variable_defined?(name)
        value = generator.instance_variable_get(name)
        context[name.to_s] = value
      end
      material['@active_irep_ids'] = Array(generator.instance_variable_get(:@active_ireps)).map { |row| row.fetch('id') }
      compiled = generator.instance_variable_get(:@compiled)
      material['@compiled_irep_ids'] = compiled.is_a?(Hash) ? compiled.keys.sort : nil
      stable_digest(material)
    end

    def self.environment_digest
      stable_digest(ENV.to_h)
    end

    def self.compiler_source_digest(root)
      root = File.expand_path(root)
      paths = [File.join(root, 'chiburu-prototype.rb')]
      lib = File.join(root, 'lib')
      compiler_adapter_sources = %w[
        source-loader/demand_receiver_query.rb
        source-loader/demand_receiver_raise.rb
        source-loader/demand_receiver_exception_routes.rb
        source-loader/standard_core_rbs_normal_returns.rb
      ].map { |relative| File.join(root, relative) }
      paths.concat(Dir.glob(File.join(lib, '**', '*'), File::FNM_DOTMATCH).select do |path|
        File.file?(path) && %w[.rb .wat .json].include?(File.extname(path))
      end)
      paths.concat(compiler_adapter_sources.select { |path| File.file?(path) })
      paths = paths.select { |path| File.file?(path) }.uniq.sort
      digest = Digest::SHA256.new
      paths.each do |path|
        relative = path.delete_prefix(root + File::SEPARATOR)
        bytes = File.binread(path)
        digest.update([relative.bytesize].pack('N'))
        digest.update(relative.b)
        digest.update([bytes.bytesize].pack('Q>'))
        digest.update(bytes)
      end
      digest.hexdigest
    end

    private

    def compiler_source_root(source_path)
      absolute = File.expand_path(source_path)
      lib = File.dirname(absolute)
      root = File.dirname(lib)
      raise AuditRejected, 'GenericGenerator source is outside an expected lib directory' unless File.basename(lib) == 'lib'
      root
    end
  end
end
