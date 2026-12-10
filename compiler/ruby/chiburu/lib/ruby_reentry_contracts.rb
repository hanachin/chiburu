# frozen_string_literal: true

require 'json'
require 'set'
require_relative 'core_operations'
require_relative 'core_semantic_upgrade'

module ChiburuPrototype
  # Ruby callback boundaries for compiler-owned core operations. The callback
  # selector lists remain owned by CoreOperations::CATALOG; this module adds a
  # conservative receiver/value-role projection and source-bound call-site
  # validation without changing the normal RBS type contract.
  module RubyReentryContracts
    VERSION = 'ruby-reentry-contracts-v1'.freeze
    DSL_PATH = File.join(__dir__, 'ruby_reentry_contracts.json').freeze

    Result = Struct.new(:state, :operation, :owner, :method, :arity, :targets,
                        :scope, :callback_body_effects, :public_api_binding,
                        :conformance, :provenance, :reason,
                        keyword_init: true) do
      def known?
        state != 'unknown'
      end

      def callback_selectors
        return nil unless known?
        return nil unless targets.all? { |target| target['selector'].is_a?(String) }
        targets.map { |target| target.fetch('selector') }
      end

      def to_h
        {
          'state' => state,
          'operation' => operation,
          'owner' => owner,
          'method' => method,
          'arity' => arity,
          'targets' => targets,
          'scope' => scope,
          'callback_body_effects' => callback_body_effects,
          'public_api_binding' => public_api_binding,
          'conformance' => conformance,
          'provenance' => provenance,
          'reason' => reason
        }.reject { |_, value| value.nil? }
      end
    end

    # A per-snapshot proof that selected IREPs are byte-for-byte equivalent to
    # current compiler-owned core bodies. Its constructor is private; callers
    # obtain it through authenticate_current_core_snapshot.
    class Authority
      def initialize(snapshot, record_proofs, compiler_sha256, irep_ids)
        @snapshot = snapshot
        @record_proofs = record_proofs.freeze
        @compiler_sha256 = compiler_sha256
        @irep_ids = irep_ids.freeze
        freeze
      end
      private_class_method :new

      def permits?(snapshot, record_id)
        return false unless snapshot.equal?(@snapshot) && @record_proofs.key?(record_id)
        ireps = snapshot.fetch('ireps')
        return false unless valid_irep_id_layout?(ireps)
        body_digest, metadata_digest = @record_proofs.fetch(record_id)
        CoreSemanticUpgrade.fingerprint(snapshot, record_id) == body_digest &&
          CoreSemanticUpgrade.metadata_fingerprint(snapshot, record_id) == metadata_digest
      rescue StandardError
        false
      end

      def provenance
        {
          'kind' => 'current_core_semantic_capture',
          'compiler_sha256' => @compiler_sha256,
          'core_operations_version' => CoreOperations::VERSION
        }
      end

      def valid_irep_id_layout?(ireps)
        return false unless ireps.is_a?(Array) && ireps.length == @irep_ids.length
        ireps.each_with_index.all? do |record, index|
          record.is_a?(Hash) && record['id'] == index && record['id'] == @irep_ids[index]
        end
      rescue StandardError
        false
      end

      def self.issue(snapshot, record_ids, compiler_sha256, irep_ids)
        new(snapshot, record_ids, compiler_sha256, irep_ids)
      end
      private_class_method :issue
    end

    module_function

    def dsl
      @dsl ||= begin
        policy = JSON.parse(File.read(DSL_PATH))
        unless policy['schema'] == 'ruby-reentry-contract-dsl-v1' &&
            policy['version'] == VERSION &&
            policy.dig('catalog_binding', 'module') == 'ChiburuPrototype::CoreOperations::CATALOG' &&
            policy.dig('catalog_binding', 'coverage') == 'explicit operation declarations; missing/new/mismatched row is unknown' &&
            policy['declarations'].is_a?(Hash) && policy['semantics'].is_a?(Hash)
          raise Unsupported, 'unsupported Ruby reentry contract DSL'
        end
        deep_freeze(policy)
      end
    rescue JSON::ParserError => error
      raise Unsupported, "invalid Ruby reentry contract DSL: #{error.message}"
    end

    # Generate the machine-readable view from explicit DSL declarations, while
    # checking them against the unchanged CoreOperations catalog. Missing or
    # stale rows stay unknown instead of inheriting an empty callback list.
    def catalog_view
      operations = CoreOperations::CATALOG.keys.sort.to_h do |name|
        [name, for_operation(name).to_h]
      end
      {
        'schema' => dsl.fetch('schema'),
        'version' => VERSION,
        'operation_count' => operations.length,
        'declaration_count' => dsl.fetch('declarations').length,
        'state_counts' => operations.values.each_with_object(Hash.new(0)) { |row, counts| counts[row.fetch('state')] += 1 },
        'operations' => operations
      }
    end

    def for_operation(operation)
      return unknown(operation, 'CoreOperations catalog version differs from DSL binding') unless
        dsl.dig('catalog_binding', 'version') == CoreOperations::VERSION
      row = operation.is_a?(String) ? CoreOperations::CATALOG[operation] : nil
      return unknown(operation, 'operation is absent from CoreOperations::CATALOG') unless valid_catalog_row?(row)
      declaration = dsl.fetch('declarations')[operation]
      return unknown(operation, 'operation has no explicit Ruby reentry declaration') unless declaration.is_a?(Hash)

      owner, selector, arity, _kind, callback_names = row
      api = declaration['core_operation']
      reentry = declaration['reentry']
      return unknown(operation, 'declaration compiler-operation binding does not match catalog') unless
        api.is_a?(Hash) && api['owner'] == owner && api['dispatch'] == 'instance' &&
          api['method'] == selector && api['arity'] == arity
      public_api_binding = declaration['public_api_binding']
      return unknown(operation, 'declaration public API binding is malformed') unless
        valid_public_api_binding?(public_api_binding)
      return unknown(operation, 'declaration selector list does not match catalog') unless
        reentry.is_a?(Hash) && reentry['catalog_direct_selectors'] == callback_names
      state = reentry['state']
      targets = reentry['targets']
      return unknown(operation, 'declaration callback state is malformed') unless
        %w[none possible unknown].include?(state) && targets.is_a?(Array) &&
          targets.all? { |target| valid_target?(target) } &&
          (state != 'none' || targets.empty?) &&
          (state != 'possible' || !targets.empty?)
      return unknown(operation, 'declaration operation scope or callback-body policy is malformed') unless
        reentry['scope'] == 'operation_intrinsic' &&
          reentry['callback_body_effects'] == 'ordinary_selector_analysis'
      return unknown(operation, 'declaration state is explicitly unknown') if state == 'unknown'
      direct_targets = targets.select { |target| target['source'] == 'CoreOperations::CATALOG.callbacks' }
      return unknown(operation, 'declared direct targets do not match catalog') unless
        direct_targets.map { |target| target['selector'] } == callback_names
      return unknown(operation, 'selector fallback declarations do not match legacy callback inventory') unless
        legacy_fallback_targets(operation, selector, callback_names, targets) == :valid
      return unknown(operation, 'nested default-proc callback declaration does not match legacy callback inventory') unless
        nested_default_targets(operation, targets) == :valid

      conformance = declaration['conformance']
      Result.new(state: state, operation: operation, owner: owner, method: selector,
        arity: arity, targets: targets,
        scope: reentry['scope'], callback_body_effects: reentry['callback_body_effects'],
        public_api_binding: public_api_binding,
        conformance: conformance.is_a?(Hash) ? conformance.dup.freeze : nil,
        provenance: {
          'source' => DSL_PATH,
          'catalog' => 'ChiburuPrototype::CoreOperations::CATALOG',
          'catalog_version' => CoreOperations::VERSION,
          'operation' => operation
        }.freeze).freeze
    rescue StandardError => error
      unknown(operation, "catalog contract unavailable: #{error.class}")
    end

    # The supplied instruction is authorized only when its enclosing IREP is
    # part of a current, authenticated core mapping subtree and its marker,
    # opcode, selector symbol, and arity exactly agree with CoreOperations.
    def for_instruction(snapshot:, record_id:, instruction_index:, authority:)
      return unknown(nil, 'no current-core source authority') unless authority.instance_of?(Authority) && authority.permits?(snapshot, record_id)
      record = snapshot.fetch('ireps')[record_id]
      return unknown(nil, 'source-authenticated IREP is missing') unless record.is_a?(Hash)
      return unknown(nil, 'IREP id/index binding changed') unless record['id'] == record_id
      instructions = record['instructions']
      instruction = instructions.is_a?(Array) && instruction_index.is_a?(Integer) &&
        instruction_index >= 0 ? instructions[instruction_index] : nil
      return unknown(nil, 'instruction location is invalid') unless instruction.is_a?(Hash)

      operation = instruction['core_operation']
      result = for_operation(operation)
      return result unless result.known?
      args = instruction['args']
      symbols = record['symbols']
      opcode = instruction['op']
      return unknown(operation, 'instruction does not have a supported SEND shape') unless
        %w[SEND SEND0 SSEND SSEND0].include?(opcode) && args.is_a?(Array) && symbols.is_a?(Array)
      return unknown(operation, 'instruction selector does not match catalog') unless
        args[1].is_a?(Integer) && args[1] >= 0 && args[1] < symbols.length && symbols[args[1]] == result.method
      actual_arity = opcode.end_with?('0') ? 0 : args[2]
      return unknown(operation, 'instruction arity does not match catalog') unless actual_arity == result.arity

      attrs = result.to_h
      attrs['provenance'] = authority.provenance.merge(
          'catalog' => 'ChiburuPrototype::CoreOperations::CATALOG',
          'catalog_version' => CoreOperations::VERSION,
          'record_id' => record_id,
          'instruction_index' => instruction_index
        )
      Result.new(**attrs.transform_keys(&:to_sym)).freeze
    rescue StandardError => error
      unknown(nil, "instruction contract unavailable: #{error.class}")
    end

    # This verifier deliberately recognizes only mappings that match today's
    # independently recompiled core source. A missing MRBC, old body, override,
    # malformed root, or metadata mismatch yields no authority.
    def authenticate_current_core_snapshot(snapshot, mrbc: ENV['MRBC'])
      return nil unless snapshot.is_a?(Hash) && snapshot['builtin_semantics'] == 'sealed-core-v1' &&
        snapshot['core_methods'].is_a?(Hash) && snapshot['core_records_roots'].is_a?(Array) &&
        mrbc && File.executable?(mrbc) && native_only_dispatch_sources_authenticated?

      current = CoreSemanticUpgrade.current_core_snapshot(mrbc)
      saved_core_ids = CoreSemanticUpgrade.core_record_closure(snapshot)
      current_core_ids = CoreSemanticUpgrade.core_record_closure(current)
      ireps = snapshot.fetch('ireps')
      irep_ids = ireps.each_with_index.map do |record, index|
        return nil unless record.is_a?(Hash) && record['id'] == index
        record['id']
      end
      return nil unless irep_ids.uniq.length == irep_ids.length
      record_ids = {}
      # A complete canonical core unit also owns private fixed definitions and
      # their child closures. Named-method evidence alone omits these bodies
      # because their public aliases deliberately have different spellings.
      # Require both the entire code tree and the owner/nesting metadata; a
      # changed body invalidates the whole-unit witness. The original per-method
      # checks below still provide a conservative fallback for older captures.
      current_roots=Array(current['core_records_roots'])
      Array(snapshot['core_records_roots']).each do |saved_root|
        next unless saved_root.is_a?(Integer) && saved_core_ids[saved_root]
        matching=current_roots.find do |candidate|
          CoreSemanticUpgrade.fingerprint(snapshot,saved_root)==CoreSemanticUpgrade.fingerprint(current,candidate) &&
            CoreSemanticUpgrade.metadata_fingerprint(snapshot,saved_root)==CoreSemanticUpgrade.metadata_fingerprint(current,candidate)
        end
        record_ids.merge!(CoreSemanticUpgrade.record_subtree_ids(snapshot,saved_root)) if matching
      end
      snapshot.fetch('core_methods').each do |key, saved_id|
        next unless key.is_a?(String) && saved_id.is_a?(Integer) && saved_core_ids[saved_id]
        next unless CoreSemanticUpgrade.effective_core_mapping?(snapshot, key, saved_id)
        owner, selector = key.split('#', 2)
        next unless owner && selector && !selector.empty?
        current_id = current.fetch('core_methods', {})[key]
        next unless current_id.is_a?(Integer) && current_core_ids[current_id]
        next unless CoreSemanticUpgrade.snapshot_definition_name(snapshot, key) == selector &&
          CoreSemanticUpgrade.snapshot_definition_name(current, key) == selector
        next unless snapshot.fetch('irep_owners', {}).fetch(saved_id.to_s, nil) == owner &&
          current.fetch('irep_owners', {}).fetch(current_id.to_s, nil) == owner
        next unless CoreSemanticUpgrade.fingerprint(snapshot, saved_id) == CoreSemanticUpgrade.fingerprint(current, current_id)
        next unless CoreSemanticUpgrade.metadata_fingerprint(snapshot, saved_id) == CoreSemanticUpgrade.metadata_fingerprint(current, current_id)

        record_ids.merge!(CoreSemanticUpgrade.record_subtree_ids(snapshot, saved_id))
      end
      return nil if record_ids.empty?

      compiler_sha256 = Digest::SHA256.file(File.realpath(mrbc)).hexdigest
      record_proofs = record_ids.keys.to_h do |record_id|
        [record_id, [CoreSemanticUpgrade.fingerprint(snapshot, record_id),
          CoreSemanticUpgrade.metadata_fingerprint(snapshot, record_id)].freeze]
      end
      Authority.send(:issue, snapshot, record_proofs, compiler_sha256, irep_ids)
    rescue StandardError
      nil
    end

    def unknown(operation, reason)
      Result.new(state: 'unknown', operation: operation.is_a?(String) ? operation : nil,
        targets: nil, reason: reason).freeze
    end
    private_class_method :unknown

    def valid_target?(target)
      target.is_a?(Hash) && valid_selector?(target['selector'], target['selector_source']) &&
        target['source'].is_a?(String) && valid_role?(target['receiver_role'], %w[unknown self argument element block]) &&
        valid_role?(target['value_source'], %w[unknown self argument element block dynamic]) &&
        valid_condition?(target['condition']) &&
        %w[catalog_declared legacy_selector_fallback conditional_nested_boundary].include?(target['completeness'])
    end
    private_class_method :valid_target?

    def valid_selector?(selector, source)
      if selector.is_a?(String)
        !selector.empty? && source == 'literal'
      elsif selector.is_a?(Hash)
        selector['kind'] == 'dynamic' && selector['source'].is_a?(String) && !selector['source'].empty? &&
          (source == 'dynamic' || source == selector['source'])
      else
        false
      end
    end
    private_class_method :valid_selector?

    def valid_role?(value, allowed)
      return allowed.include?(value) if value.is_a?(String)
      return false unless value.is_a?(Hash) && allowed.include?(value['kind'])
      return false unless value.keys.all? { |key| %w[kind index source element_of].include?(key) }
      return false if value.key?('index') && (!value['index'].is_a?(Integer) || value['index'].negative?)
      return false if value.key?('source') && !value['source'].is_a?(String)
      return false if value.key?('element_of') && !valid_role?(value['element_of'], allowed - %w[unknown element block dynamic])
      true
    end
    private_class_method :valid_role?

    def valid_condition?(value)
      return true if value == 'unknown'
      return false if value.is_a?(String)
      value.is_a?(Hash) && value.keys.all? { |key| %w[kind source expression].include?(key) } &&
        %w[description expression].include?(value['kind']) &&
        (value['kind'] == 'description' ? value['source'].is_a?(String) : value['expression'].is_a?(String))
    end
    private_class_method :valid_condition?

    def valid_public_api_binding?(binding)
      return false unless binding.is_a?(Hash)
      case binding['state']
      when 'unknown'
        binding['reason'].is_a?(String)
      when 'declared'
        binding['owner'].is_a?(String) && %w[instance singleton].include?(binding['dispatch']) &&
          binding['method'].is_a?(String) && binding['arity'].is_a?(Integer) && binding['arity'] >= 0
      else
        false
      end
    end
    private_class_method :valid_public_api_binding?

    def deep_freeze(value)
      case value
      when Hash
        value.each { |key, item| deep_freeze(key); deep_freeze(item) }
      when Array
        value.each { |item| deep_freeze(item) }
      end
      value.freeze
    end
    private_class_method :deep_freeze

    def legacy_fallback_targets(operation, selector, direct, targets)
      # The generic selector table intentionally widens ordinary SEND sites.
      # Once a source-authenticated CORECALL is emitted through the native-only
      # route, that table is not itself evidence that the operation invokes
      # those additional callbacks. For callback-bearing rows it remains a
      # conservative supplemental inventory and must not silently disappear.
      return :valid if direct.empty?
      fallback_targets = targets.select do |target|
        target['source'] == 'GenericReachability::NATIVE_CALLBACKS selector fallback'
      end
      expected = legacy_selector_callbacks(selector).reject { |name| direct.include?(name) }
      return :valid if fallback_targets.map { |target| target['selector'] } == expected
      :invalid
    end
    private_class_method :legacy_fallback_targets

    def nested_default_targets(operation, targets)
      nested_targets = targets.select { |target| target['source'] == 'Hash#default default_proc path' }
      expected = operation == '__core_hash_get' ? legacy_selector_callbacks('default') : []
      return :invalid unless nested_targets.map { |target| target['selector'] } == expected
      return :invalid unless nested_targets.all? { |target| target['completeness'] == 'conditional_nested_boundary' }
      :valid
    end
    private_class_method :nested_default_targets

    def legacy_selector_callbacks(selector)
      unless defined?(GenericReachability::NATIVE_CALLBACKS)
        require_relative 'generic_reachability'
      end
      Array(GenericReachability::NATIVE_CALLBACKS[selector])
    rescue StandardError
      []
    end
    private_class_method :legacy_selector_callbacks

    def native_only_dispatch_sources_authenticated?
      expected = dsl.fetch('native_only_dispatch').fetch('sources')
      expected.is_a?(Hash) && !expected.empty? && expected.all? do |filename, digest|
        path = File.join(__dir__, filename)
        File.file?(path) && Digest::SHA256.file(path).hexdigest == digest
      end
    rescue StandardError
      false
    end
    private_class_method :native_only_dispatch_sources_authenticated?

    def valid_catalog_row?(row)
      row.is_a?(Array) && row.length == 5 && row[0].is_a?(String) && row[1].is_a?(String) &&
        row[2].is_a?(Integer) && row[2] >= 0 && row[3].is_a?(String) && row[4].is_a?(Array) &&
        row[4].all? { |selector| selector.is_a?(String) && !selector.empty? } && row[4].uniq == row[4]
    end
    private_class_method :valid_catalog_row?
  end
end
