# frozen_string_literal: true
require_relative '../chiburu/lib/native_runtime_edge_audit'

module ChiburuPrototype
  # Reuse only the deterministic scanner output. Result issuance and every
  # compiler/snapshot/Host/source validation still run in the existing audit.
  # Scoped to one thread and operation; no persisted proof or global cache.
  class AuditAnalysisCache
    SLOT = :chiburu_ir_audit_analysis_cache
    ROOT = File.expand_path('../chiburu', __dir__)
    attr_reader :hits, :misses

    def initialize(limit: 2)
      raise ArgumentError, 'positive cache limit required' unless limit.is_a?(Integer) && limit.positive?
      @limit = limit
      @entries = {}
      @ir_indexes = {}
      @ir_index_hits = @ir_index_misses = 0
      @hits = @misses = 0
    end

    def within
      previous = Thread.current[SLOT]
      Thread.current[SLOT] = self
      yield
    ensure
      Thread.current[SLOT] = previous
    end

    def fetch(wat, symbols)
      raise ArgumentError, 'invalid scanner inputs' unless wat.is_a?(String) && symbols.is_a?(Hash)
      klass = NativeRuntimeEdgeAudit::Analyzer
      methods = (klass.instance_methods(false) + klass.private_instance_methods(false)).uniq.sort.map do |name|
        chain = []
        method = klass.instance_method(name)
        while method
          chain << method
          method = method.super_method
        end
        chain
      end
      contracts = NativeReentryActivationContracts
      contract_methods = (contracts.singleton_methods(false) +
        contracts.singleton_class.private_instance_methods(false)).uniq.sort.map { |name| contracts.method(name) }
      # Scanner facts depend on their actual implementations and activation
      # policy, not every source file of the emitting compiler. Result still
      # verifies that complete compiler bundle on every authority check.
      paths = (methods.flatten + contract_methods).filter_map { |method| method.source_location&.first }
      paths << contracts::DSL_PATH
      sources = paths.uniq.sort.filter_map do |path|
        [path, Digest::SHA256.file(path).hexdigest] if File.file?(path)
      end
      key = [Digest::SHA256.hexdigest(wat.b), NativeRuntimeEdgeAudit.stable_digest(symbols),
        NativeRuntimeEdgeAudit.environment_digest, methods, contract_methods, sources,
        contracts.dsl]
      if @entries.key?(key)
        @hits += 1
        report = @entries.delete(key)
        @entries[key] = report
      else
        @misses += 1
        report = deep_freeze(yield)
        @entries.shift while @entries.length >= @limit
        @entries[key] = report
      end
      report
    end

    # Strong references for this compilation only. WeakMap alone permits an
    # expensive index to disappear between Result revalidations. A duplicate
    # immutable emission may share the index only after its structural receipt
    # has been checked and all source/adapter dependencies still match.
    def fetch_ir_index(wat, assembly, adapters:)
      key = [wat.class, assembly, Digest::SHA256.hexdigest(wat.b), adapters,
        NativeRuntimeEdgeAudit.environment_digest]
      if @ir_indexes.key?(key)
        @ir_index_hits += 1
        index = @ir_indexes.delete(key)
        @ir_indexes[key] = index
      else
        @ir_index_misses += 1
        @ir_indexes.shift while @ir_indexes.length >= @limit
        @ir_indexes[key] = yield
      end
    end

    def summary = {'hits'=>@hits, 'misses'=>@misses, 'entries'=>@entries.size,
      'ir_index_hits'=>@ir_index_hits,'ir_index_misses'=>@ir_index_misses,'ir_index_entries'=>@ir_indexes.size,
      'scope'=>'in-process scanner output and immutable IR index only; compiler evidence revalidated'}

    private

    def deep_freeze(value)
      case value
      when Hash then value.each { |key, item| deep_freeze(key); deep_freeze(item) }
      when Array then value.each { |item| deep_freeze(item) }
      end
      value.freeze
    end

    # Cache the report, not the Analyzer object. Other consumers need its
    # parsed code, function spans, and private expression reader.
    module Analysis
      def analyze
        cache = Thread.current[AuditAnalysisCache::SLOT]
        return super unless cache && instance_of?(NativeRuntimeEdgeAudit::Analyzer)
        cache.fetch(@raw, @symbol_ids) { super }
      end
    end
  end
  NativeRuntimeEdgeAudit::Analyzer.prepend(AuditAnalysisCache::Analysis)
end
