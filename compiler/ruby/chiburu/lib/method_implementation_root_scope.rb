# frozen_string_literal: true

require 'digest'
require 'set'
require_relative 'method_implementation_closure_roles'
require_relative 'native_runtime_edge_audit'
require_relative 'native_clone_receiver_flow'
require_relative 'callable_scope_semantic_pins'
require_relative 'generic_generator'
require_relative 'vm_object_parity'
require_relative 'host_codec_entry_contract'

module ChiburuPrototype
  # Conditional candidate scope for omitting only the two independent roots
  # contributed by a table-only saved method-definition Closure. This is not
  # selector or retention authority, and the ordinary Host ABI assumption
  # remains a contractual precondition rather than a proof about arbitrary
  # exported memory writes.
  class MethodImplementationRootScope
    VERSION = 'method-implementation-root-scope-v145'.freeze
    ROOT = File.expand_path('..', __dir__).freeze
    MAX_U32 = 0xffff_ffff
    MAX_U64 = 0xffff_ffff_ffff_ffff
    MAX_TABLE_BYTES = 1 << 30
    LOCAL_SOURCE_PINS = {
      'lib/core_operations_runtime.rb' => '9658e098bb9ffb8996516711f408e2292d0411b47e9f2420df52e863ed3c48b6',
      'lib/core_fixed_bindings.rb' => '57ae5d6259560bce7d9fedbc4d646abd11b08c472a0e459e9da89705ccee8a2b',
      'lib/core_operations.rb' => '854cd1fc6ccdbdcb3b068603fbfdf37e11d7b06a93561f884e3cdcdcc973e992',
      # v141 review: v140 adds only the invocation operand decoder and its
      # manifest projection; saved-callable roots and native inventory are unchanged.
      'lib/native_reentry_activation_contracts.rb' => '94895eabde73665501c2f8136f1e1c7d8d7807320b0304b4a87e3155761184a3',
      'lib/native_runtime_edge_audit.rb' => '37b515f6c5d74802bf21ae70f1b0b5bd025fda33b0f72237046210903ebce0f3'
    }.freeze
    OBJECT_METHOD_LAYOUT_METHODS = {
      'object_method_lookup_layout'=>217,
      'object_saved_method_runtime'=>185,
      'object_saved_method_metadata_search'=>270,
      'object_saved_method_closures'=>312,
      'object_copy_saved_methods'=>328
    }.freeze
    GENERATOR_BLOB_LINE = 744
    HOST_ABI_PRECONDITION = HostCodecEntryContract::PROFILE_SPEC.fetch(
      'normal_guest_abi_assumption').freeze
    CONCURRENT_MUTATION_PRECONDITION =
      'No concurrent mutation of the snapshot, generator context, or lookup-table cache during root selection.'.freeze

    ISSUANCE_TOKEN = Object.new.freeze
    private_constant :ISSUANCE_TOKEN

    class Result
      def initialize(token:, snapshot:, candidate_ids:, objects_by_id:, report:)
        raise ArgumentError, 'private root-scope issuance required' unless
          token.equal?(MethodImplementationRootScope.const_get(:ISSUANCE_TOKEN, false))

        @snapshot = snapshot
        @candidate_ids = candidate_ids.to_set.freeze
        @objects_by_id = objects_by_id.freeze
        @root_scope_authorized = report['root_scope_authorized'] == true
        @report = MethodImplementationRootScope.__send__(:deep_freeze, report)
        freeze
      end

      # The caller must pass the same Closure Hash object from the assessed
      # snapshot. An equal copy, serialized report, or matching numeric ID is
      # insufficient to suppress a root contribution.
      def suppress?(object)
        return false unless @root_scope_authorized && object.is_a?(Hash)
        id = object['id']
        id.is_a?(Integer) && @candidate_ids.include?(id) && @objects_by_id[id].equal?(object)
      rescue StandardError
        false
      end

      def to_h = @report

      private_class_method :new
    end

    private_class_method :new

    def self.assess(snapshot:, closure_context:)
      Assessment.new(snapshot, closure_context).run
    rescue StandardError, SystemStackError => error
      denied_result(snapshot, closure_context,
        "root-scope assessment failed closed: #{error.class}")
    end

    def self.decode_data_segments(segments, emitted_wat, addresses:)
      return nil unless segments.is_a?(Array) && emitted_wat.is_a?(String) &&
        addresses.is_a?(Array) && addresses.length == 2 && addresses.uniq.length == 2 &&
        addresses.all? { |address| address.is_a?(Integer) && address.between?(0, MAX_U32) }
      wanted = addresses.to_set
      parsed = {}
      spans = []
      segments.each_with_index do |segment, index|
        return nil unless segment.is_a?(String)
        normalized = segment.strip
        match = normalized.match(/\A\(data \(i32\.const ([0-9]+)\) "((?:\\[0-9a-fA-F]{2})*)"\)\z/)
        return nil unless match
        address = Integer(match[1], 10)
        encoded = match[2]
        return nil unless encoded.bytesize % 3 == 0
        length = encoded.bytesize / 3
        return nil unless address.between?(0, MAX_U32) && length <= MAX_TABLE_BYTES &&
          address + length <= MAX_U32 + 1
        spans << [index, address, address + length]
        next unless wanted.include?(address)
        return nil unless emitted_wat.include?(normalized) && !parsed.key?(address)
        bytes = [encoded.scan(/\\([0-9a-fA-F]{2})/).flatten.join].pack('H*')
        return nil unless bytes.bytesize == length
        parsed[address] = {'bytes'=>bytes.freeze,'index'=>index,
          'start'=>address,'finish'=>address + length}.freeze
      end
      return nil unless parsed.keys.to_set == wanted
      # Wasm applies active data segments in module order. A later segment
      # that overlaps either cached table range could replace the selected
      # row after the cache was created, so reject it even if the earlier
      # segment itself is present in the audited WAT.
      parsed.each_value do |entry|
        return nil if spans.any? do |index, start, finish|
          index > entry['index'] && start < entry['finish'] && finish > entry['start']
        end
      end
      parsed.transform_values { |entry| entry['bytes'] }.freeze
    rescue ArgumentError, TypeError
      nil
    end
    private_class_method :decode_data_segments

    def self.decode_method_lookup_layout(layout:, data_segments:, class_count_limit:)
      return nil unless layout.is_a?(Hash) &&
        layout.keys.sort_by(&:to_s) == %i[class_count directory rows].sort_by(&:to_s) &&
        data_segments.is_a?(Hash)
      rows_address = layout[:rows]
      directory_address = layout[:directory]
      class_count = layout[:class_count]
      return nil unless rows_address.is_a?(Integer) && rows_address.between?(0, MAX_U32) &&
        directory_address.is_a?(Integer) && directory_address.between?(0, MAX_U32) &&
        class_count.is_a?(Integer) && class_count.positive? &&
        class_count <= class_count_limit && class_count <= MAX_TABLE_BYTES / 8

      row_bytes = data_segments[rows_address]
      directory_bytes = data_segments[directory_address]
      return nil unless row_bytes.is_a?(String) && directory_bytes.is_a?(String) &&
        row_bytes.bytesize <= MAX_TABLE_BYTES && directory_bytes.bytesize == class_count * 8 &&
        (row_bytes.bytesize % 24).zero?
      row_count = row_bytes.bytesize / 24
      return nil if row_count > MAX_TABLE_BYTES / 24
      directory = directory_bytes.unpack('V*').each_slice(2).map do |start, count|
        return nil unless start.is_a?(Integer) && count.is_a?(Integer) && start + count <= row_count
        [start, count].freeze
      end
      expected_start = 0
      directory.each do |start, count|
        next if count.zero?
        return nil unless start == expected_start
        expected_start += count
      end
      return nil unless expected_start == row_count
      rows = row_bytes.bytes.each_slice(24).map do |chunk|
        values = chunk.pack('C*').unpack('Vl<Q<V2')
        return nil unless values.length == 5 && values[0].between?(0, MAX_U32) &&
          values[1].between?(-1, MAX_U32) && values[2].between?(0, MAX_U64) &&
          values[3].between?(0, MAX_U32) && values[4].between?(0, MAX_U32)
        values.freeze
      end
      # Each directory slice must contain rows sorted by symbol ID because
      # vm_object_saved_method_lookup performs binary search on that field.
      directory.each_with_index do |(start, count), owner_id|
        names = rows.slice(start, count).to_a.map(&:first)
        return nil unless names == names.sort && names.uniq == names
        next unless count.positive?
        return nil unless rows.slice(start, count).all? { |row| row.is_a?(Array) }
      end
      {'rows'=>rows.freeze, 'directory'=>directory.freeze,
        'class_count'=>class_count, 'row_count'=>row_count}.freeze
    rescue ArgumentError, TypeError
      nil
    end
    private_class_method :decode_method_lookup_layout

    def self.validate_native_array_targets(raw_targets, record_ids, candidate_irep_ids)
      raw_targets = {} if raw_targets.nil?
      return nil unless raw_targets.is_a?(Hash) && record_ids.is_a?(Set) &&
        candidate_irep_ids.is_a?(Set) &&
        raw_targets.keys.all? { |name| name.is_a?(String) && !name.empty? } &&
        raw_targets.values.all? { |id| id.is_a?(Integer) && record_ids.include?(id) }
      ids = raw_targets.values.to_set
      return nil if ids.intersect?(candidate_irep_ids)
      ids.freeze
    rescue StandardError
      nil
    end
    private_class_method :validate_native_array_targets

    def self.deep_freeze(value)
      case value
      when Hash
        value.each { |key, child| deep_freeze(key); deep_freeze(child) }
      when Array
        value.each { |child| deep_freeze(child) }
      when Set
        value.each { |child| deep_freeze(child) }
      end
      value.freeze
    end
    private_class_method :deep_freeze

    def self.denied_result(snapshot, closure_context, reason)
      objects_by_id = snapshot.is_a?(Hash) && snapshot['objects'].is_a?(Array) ?
        snapshot['objects'].each_with_object({}) do |object, map|
          map[object['id']] = object if object.is_a?(Hash) && object['id'].is_a?(Integer)
        end : {}
      report = {
        'version'=>VERSION,
        'status'=>'METHOD_IMPLEMENTATION_ROOT_SCOPE_DENIED',
        'root_scope_authorized'=>false,
        'candidate_object_ids'=>[],
        'conditions'=>{},
        'unresolved'=>[reason],
        'conditional_scope'=>conditional_scope,
        'authority'=>{'selection_authorized'=>false,'retention_authorized'=>false,
          'body_release'=>false}
      }
      Result.__send__(:new, token: ISSUANCE_TOKEN, snapshot: snapshot,
        candidate_ids: Set.new, objects_by_id: objects_by_id, report: report)
    end
    private_class_method :denied_result

    def self.conditional_scope
      {
        'entry_contract'=>'host_call_json_env',
        'normal_guest_abi_assumption'=>HOST_ABI_PRECONDITION,
        'no_concurrent_mutation'=>CONCURRENT_MUTATION_PRECONDITION,
        'arbitrary_export_memory_safety_proven'=>false,
        'scope'=>'only independent saved method-definition Closure roots represented by the verified native method lookup table; child, callback, direct-Irep, native-value, world, and dynamic routes remain governed by their own roots'
      }
    end
    private_class_method :conditional_scope

    class Assessment
      def initialize(snapshot, closure_context)
        @snapshot = snapshot
        @closure_context = closure_context
        @conditions = {}
        @unresolved = []
        @candidate_rows = []
        @objects_by_id = {}
        @generator = nil
        @audit = nil
      end

      def run
        role_inventory
        selector_context
        generator_context
        emitter_sources
        raw_native_targets
        lookup_table

        authorized = @conditions.values.all? && !@candidate_rows.empty?
        @unresolved << 'no complete table-only method-definition Closure candidates were found' if
          @candidate_rows.empty?
        candidate_ids = authorized ? @candidate_rows.map { |row| row.fetch('object_id') }.to_set : Set.new
        report = {
          'version'=>VERSION,
          'status'=>authorized ? 'SOURCE_BOUND_METHOD_IMPLEMENTATION_ROOT_SCOPE_CANDIDATE' :
            'METHOD_IMPLEMENTATION_ROOT_SCOPE_DENIED',
          'root_scope_authorized'=>authorized,
          'candidate_object_ids'=>candidate_ids.to_a.sort,
          'candidate_mappings'=>authorized ? @candidate_rows.map do |row|
            {'object_id'=>row['object_id'],'irep'=>row['irep'],
              'method_closure_mappings'=>row['method_closure_mappings']}
          end : [],
          'conditions'=>@conditions,
          'unresolved'=>@unresolved.uniq.sort,
          'graph_role_inventory'=>@role_report,
          'native_target_irep_ids'=>@native_target_ids&.to_a&.sort,
          'lookup_table'=>@lookup_report,
          'emitter_source_profile'=>@emitter_profile,
          'local_source_pins'=>@local_pin_report,
          'conditional_scope'=>MethodImplementationRootScope.__send__(:conditional_scope),
          'authority'=>{'selection_authorized'=>false,'retention_authorized'=>false,
            'body_release'=>false}
        }
        MethodImplementationRootScope::Result.__send__(:new,
          token: MethodImplementationRootScope.const_get(:ISSUANCE_TOKEN, false),
          snapshot: @snapshot,
          candidate_ids: candidate_ids,
          objects_by_id: @objects_by_id,
          report: report)
      end

      private

      def condition(name, value, reason)
        @conditions[name] = value == true
        @unresolved << reason unless value == true
        @conditions[name]
      end

      def role_inventory
        @role_report = MethodImplementationClosureRoles.analyze(@snapshot)
        role_rows = @role_report['eligible_closures']
        candidate_ids = @role_report['eligible_object_ids']
        objects = @snapshot.is_a?(Hash) && @snapshot['objects'].is_a?(Array) ? @snapshot['objects'] : []
        objects.each do |object|
          @objects_by_id[object['id']] = object if object.is_a?(Hash) && object['id'].is_a?(Integer)
        end
        valid = @role_report['status'] == 'PASS_CANDIDATE_ROLES' &&
          @role_report['complete_snapshot_inventory'] == true &&
          @role_report.dig('role_proof', 'incoming_tagged_references_complete') == true &&
          @role_report.dig('source_profile', 'status') == 'AUTHENTICATED_PINNED_SOURCES' &&
          role_rows.is_a?(Array) && candidate_ids.is_a?(Array) &&
          role_rows.map { |row| row.is_a?(Hash) ? row['object_id'] : nil }.compact.sort == candidate_ids.sort &&
          candidate_ids.uniq == candidate_ids && candidate_ids.all? do |id|
            object = @objects_by_id[id]
            object.is_a?(Hash) && object['kind'] == 'Closure' && object['method_definition'] == true
          end
        condition('complete_graph_role_inventory', valid,
          'complete fresh MethodImplementationClosureRoles inventory and pinned schema are required')
        @candidate_rows = valid ? role_rows : []
      rescue StandardError
        @role_report = {'status'=>'FALLBACK_ALL_CLOSURES','complete_snapshot_inventory'=>false,
          'eligible_closures'=>[],'eligible_object_ids'=>[],'fallback_reasons'=>['role inventory failed closed']}
        @candidate_rows = []
        condition('complete_graph_role_inventory', false,
          'complete fresh MethodImplementationClosureRoles inventory and pinned schema are required')
      end

      def selector_context
        selector_class = ChiburuPrototype.const_defined?(:SelectorExecutionClosure, false) ?
          ChiburuPrototype.const_get(:SelectorExecutionClosure, false) : nil
        valid_class = selector_class && @closure_context.instance_of?(selector_class)
        context_snapshot = valid_class && @closure_context.instance_variable_get(:@snapshot)
        generator = valid_class && @closure_context.instance_variable_get(:@compiler_context)
        audit = valid_class && @closure_context.instance_variable_get(:@runtime_edge_audit)
        validation = valid_class && @closure_context.instance_variable_get(:@runtime_edge_audit_validation)
        at_root_scan = valid_class &&
          @closure_context.instance_variable_get(:@queue) == [] &&
          @closure_context.instance_variable_get(:@processed_work_contexts) == [] &&
          @closure_context.instance_variable_get(:@step_count) == 0 &&
          @closure_context.instance_variable_get(:@world_epoch) == 0 &&
          @closure_context.instance_variable_get(:@analysis_failed) == false
        callable_pins = valid_class && @closure_context.instance_variable_get(:@callable_semantic_source_pins)
        valid = valid_class && context_snapshot.equal?(@snapshot) &&
          validation.is_a?(Hash) && validation['attempted'] == true &&
          validation['validated_for_compiler_context'] == true &&
          @closure_context.instance_variable_get(:@callable_instruction_scope_enabled) == true &&
          @closure_context.instance_variable_get(:@native_producer_contracts_bound) == true &&
          @closure_context.__send__(:native_producer_contracts_bound?) == true &&
          callable_pins.is_a?(Hash) && callable_pins['supported'] == true &&
          at_root_scan
        condition('fresh_selector_analysis_context', valid,
          'scope must be assessed inside a fresh SelectorExecutionClosure analyze root scan with current Host audit validation and callable pins')
        @generator = generator
        @audit = audit
        @audit_validation = validation
      rescue StandardError
        condition('fresh_selector_analysis_context', false,
          'scope must be assessed inside a fresh SelectorExecutionClosure analyze root scan with current Host audit validation and callable pins')
      end

      def generator_context
        generator_class = ChiburuPrototype.const_defined?(:GenericGenerator, false) ?
          ChiburuPrototype.const_get(:GenericGenerator, false) : nil
        active_methods = @snapshot.is_a?(Hash) && @snapshot['methods'].is_a?(Hash) ? @snapshot['methods'] : nil
        valid = generator_class && @generator.instance_of?(generator_class) &&
          @generator.instance_variable_get(:@snapshot).equal?(@snapshot) &&
          @generator.instance_variable_get(:@full_direct) == true &&
          @generator.instance_variable_get(:@trim) == false &&
          @generator.instance_variable_get(:@retention_mode) == 'all_saved' &&
          @generator.instance_variable_get(:@full_retention) == 'all_saved' &&
          @generator.instance_variable_get(:@active_methods).is_a?(Hash) &&
          @generator.instance_variable_get(:@active_methods) == active_methods
        condition('actual_full_direct_all_saved_generator', valid,
          'actual GenericGenerator must be current full_direct, untrimmed, all_saved, and retain every snapshot method mapping')

        audit_class = NativeRuntimeEdgeAudit.const_get(:Result, false)
        audit_valid = @audit.instance_of?(audit_class) && @audit.frozen? &&
          @audit.entry_contract == 'host_call_json_env' &&
          @audit.coverage_complete? == true && @audit.full_mapping_retention_required? == true &&
          @audit.instance_variable_get(:@generator).equal?(@generator) &&
          @audit.instance_variable_get(:@snapshot).equal?(@snapshot) &&
          @audit.instance_variable_get(:@classes_map).equal?(@snapshot['classes']) &&
          @audit.instance_variable_get(:@app_method_map).equal?(@snapshot['methods']) &&
          @audit.instance_variable_get(:@core_method_map).equal?(@snapshot['core_methods']) &&
          @audit.instance_variable_get(:@symbol_ids).equal?(@generator.instance_variable_get(:@symbol_ids)) &&
          @audit_validation.is_a?(Hash) &&
          @audit_validation['validated_for_compiler_context'] == true &&
          @audit.snapshot_sha256 == NativeRuntimeEdgeAudit.stable_digest(@snapshot) &&
          @audit.symbol_ids_sha256 == NativeRuntimeEdgeAudit.stable_digest(
            @generator.instance_variable_get(:@symbol_ids)) &&
          @audit.generator_context_sha256 == NativeRuntimeEdgeAudit.generator_context_digest(@generator) &&
          @audit.compiler_sources_sha256 == NativeRuntimeEdgeAudit.compiler_source_digest(ROOT) &&
          @audit.environment_sha256 == NativeRuntimeEdgeAudit.environment_digest &&
          @audit.emitted_wat.frozen? &&
          @audit.wat_sha256 == Digest::SHA256.hexdigest(@audit.emitted_wat.b)
        condition('current_complete_host_audit', audit_valid,
          'actual current immutable HostCodec NativeRuntimeEdgeAudit::Result with complete coverage and full mapping retention is required')
      rescue StandardError
        condition('actual_full_direct_all_saved_generator', false,
          'actual GenericGenerator must be current full_direct, untrimmed, all_saved, and retain every snapshot method mapping')
        condition('current_complete_host_audit', false,
          'actual current immutable HostCodec NativeRuntimeEdgeAudit::Result with complete coverage and full mapping retention is required')
      end

      def emitter_sources
        actual_pins = LOCAL_SOURCE_PINS.to_h do |relative, expected|
          path = File.join(ROOT, relative)
          actual = File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil
          [relative, {'expected_sha256'=>expected,'actual_sha256'=>actual,'matches'=>actual == expected}]
        end
        @local_pin_report = actual_pins
        local_ok = actual_pins.values.all? { |row| row['matches'] == true }
        condition('core_dispatch_and_audit_sources_pinned', local_ok,
          'CoreOperationsRuntime, CoreFixedBindings, CoreOperations, NativeReentryActivationContracts, and NativeRuntimeEdgeAudit pins must match')

        chains = NativeCloneReceiverFlow::ACTIVE_GENERATOR_CHAIN_PATHS
        source_hashes = chains.to_h do |relative|
          path = File.join(ROOT, relative)
          [relative, File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil]
        end
        @emitter_profile = NativeCloneReceiverFlow.active_generator_emission_chain_profile(
          compiler_context: @generator, root: ROOT, source_sha256: source_hashes)
        expected_chains = NativeCloneReceiverFlow::ACTIVE_GENERATOR_METHOD_CHAIN_ROWS.keys.sort
        chain_ok = expected_chains.length == 14 && @emitter_profile.is_a?(Hash) &&
          @emitter_profile['checked'] == true && @emitter_profile['supported'] == true &&
          @emitter_profile['chains'].is_a?(Hash) && @emitter_profile['chains'].keys.sort == expected_chains
        condition('reviewed_active_emitter_chains_pinned', chain_ok,
          'the fourteen reviewed active generator emission chains must match current pinned owners and source locations')

        object_methods_ok = OBJECT_METHOD_LAYOUT_METHODS.all? do |name, line|
          method = @generator.method(name)
          method.owner.equal?(VmObjectParity) && method.super_method.nil? &&
            method.source_location == [File.join(ROOT, 'lib/vm_object_parity.rb'), line]
        end
        blob = @generator.method(:blob)
        object_methods_ok &&= blob.owner.equal?(GenericGenerator) && blob.super_method.nil? &&
          blob.source_location == [File.join(ROOT, 'lib/generic_generator.rb'), GENERATOR_BLOB_LINE]
        condition('saved_method_emitter_owners_and_locations', object_methods_ok,
          'saved-method table emitters must be the pinned sole VmObjectParity implementations and blob must be GenericGenerator#blob')
      rescue StandardError
        @emitter_profile ||= {'checked'=>false,'supported'=>false,'reason'=>'active emitter profile failed closed'}
        @local_pin_report ||= {}
        condition('core_dispatch_and_audit_sources_pinned', false,
          'local core-dispatch/audit source pins must match')
        condition('reviewed_active_emitter_chains_pinned', false,
          'the fourteen reviewed active generator emission chains must match current pinned owners and source locations')
        condition('saved_method_emitter_owners_and_locations', false,
          'saved-method emitter owners and locations must match their fixed source pins')
      end

      def raw_native_targets
        raw = @generator.instance_variable_get(:@array_enum_step_targets)
        record_ids = if @snapshot.is_a?(Hash) && @snapshot['ireps'].is_a?(Array)
          @snapshot['ireps'].filter_map { |row| row['id'] if row.is_a?(Hash) }.to_set
        else
          Set.new
        end
        candidate_irep_ids = @candidate_rows.map { |row| row['irep'] }.to_set
        @native_target_ids = MethodImplementationRootScope.__send__(:validate_native_array_targets,
          raw, record_ids, candidate_irep_ids)
        valid = @native_target_ids.is_a?(Set)
        condition('native_array_enumerator_target_inventory_complete', valid,
          valid ? 'candidate IREPs that are native Array/Range/Hash/String enum-step targets remain independent roots' :
            'native enum-step target inventory is malformed or targets an absent IREP')
      rescue StandardError
        @native_target_ids = nil
        condition('native_array_enumerator_target_inventory_complete', false,
          'native enum-step target inventory is malformed or targets an absent IREP')
      end

      def lookup_table
        enabled = ENV['CHIBURU_METHOD_LOOKUP_TABLES'] == '1'
        layout = @generator.instance_variable_get(:@object_method_lookup_layout)
        data = @generator.instance_variable_get(:@data)
        addresses = layout.is_a?(Hash) ? [layout[:rows], layout[:directory]] : nil
        decoded_segments = MethodImplementationRootScope.__send__(:decode_data_segments,
          data, @audit&.emitted_wat, addresses: addresses)
        max_class_id = @snapshot.fetch('classes', {}).values.filter_map do |klass|
          klass['id'] if klass.is_a?(Hash) && klass['id'].is_a?(Integer)
        end.max || 0
        parsed = MethodImplementationRootScope.__send__(:decode_method_lookup_layout,
          layout: layout, data_segments: decoded_segments,
          class_count_limit: [max_class_id + 1, 1].max)
        candidates_match = parsed && @candidate_rows.all? do |candidate|
          candidate_descriptor_matches?(candidate, parsed)
        end
        @lookup_report = {
          'feature_enabled_by_standard_configuration'=>enabled,
          'layout_already_emitted_and_cached'=>layout.is_a?(Hash),
          'data_segments_bound_to_audited_wat'=>decoded_segments.is_a?(Hash),
          'layout_decoded'=>!parsed.nil?,
          'candidate_row_body_pairs_match'=>candidates_match == true,
          'class_count'=>parsed && parsed['class_count'],
          'row_count'=>parsed && parsed['row_count']
        }
        valid = enabled && layout.is_a?(Hash) && layout[:class_count] == max_class_id + 1 &&
          layout[:rows] != layout[:directory] && decoded_segments.is_a?(Hash) &&
          parsed && candidates_match == true
        condition('actual_emitted_lookup_table_matches_every_candidate', valid,
          'CHIBURU_METHOD_LOOKUP_TABLES=1 and the already-emitted audited method lookup table must match every candidate IREP/body pair')
      rescue StandardError
        @lookup_report = {'feature_enabled_by_standard_configuration'=>ENV['CHIBURU_METHOD_LOOKUP_TABLES'] == '1',
          'layout_already_emitted_and_cached'=>false,'data_segments_bound_to_audited_wat'=>false,
          'layout_decoded'=>false,'candidate_row_body_pairs_match'=>false}
        condition('actual_emitted_lookup_table_matches_every_candidate', false,
          'CHIBURU_METHOD_LOOKUP_TABLES=1 and the already-emitted audited method lookup table must match every candidate IREP/body pair')
      end

      def candidate_descriptor_matches?(candidate, parsed)
        object_id = candidate['object_id']
        irep_id = candidate['irep']
        object = @objects_by_id[object_id]
        return false unless object.is_a?(Hash) && object['kind'] == 'Closure' &&
          object['method_definition'] == true && object['irep'] == irep_id
        mappings = candidate['method_closure_mappings']
        return false unless mappings.is_a?(Array) && !mappings.empty?
        symbol_ids = @generator.instance_variable_get(:@symbol_ids)
        classes = @snapshot.fetch('classes')
        methods = @snapshot.fetch('methods')
        active_methods = @generator.instance_variable_get(:@active_methods)
        method_closures = @snapshot.fetch('method_closures')

        mappings.all? do |mapping|
          next false unless mapping.is_a?(String) && mapping.count('#') == 1
          owner, name = mapping.split('#', 2)
          owner_row = classes[owner]
          owner_id = owner_row.is_a?(Hash) ? owner_row['id'] : nil
          name_id = symbol_ids.is_a?(Hash) ? symbol_ids[name] : nil
          descriptor = method_closures[mapping]
          next false unless owner_id.is_a?(Integer) && owner_id >= 0 && owner_id < parsed['class_count'] &&
            name_id.is_a?(Integer) && name_id.between?(0, MAX_U32) &&
            methods[mapping] == irep_id && active_methods[mapping] == irep_id &&
            descriptor.is_a?(Hash) && descriptor.keys == ['ref'] && descriptor['ref'] == object_id
          directory_entry = parsed['directory'][owner_id]
          next false unless directory_entry
          start, count = directory_entry
          matches = parsed['rows'].slice(start, count).to_a.select { |row| row[0] == name_id }
          next false unless matches.length == 1
          row = matches.first
          begin
            expected_body = @generator.instance_variable_get(:@restored).value_number({'ref'=>object_id})
          rescue StandardError
            next false
          end
          row[1] == irep_id && row[2] == expected_body && (row[4] & 4) == 4
        end
      end
    end
    private_constant :Assessment
  end
end
