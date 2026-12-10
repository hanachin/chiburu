# frozen_string_literal: true
require_relative '../chiburu/lib/native_runtime_edge_audit'
require_relative 'snapshot_fingerprint_ir'

module ChiburuPrototype
  # Snapshot/WAT/symbol checks belong to validate_for_snapshot. Do not compute
  # those digests again in its caller. No validation result is cached.
  module CompilerContextValidationIR
    def initialize(**options)
      snapshot = options.fetch(:snapshot)
      if SnapshotFingerprintIR.plain_data?(snapshot)
        @snapshot_fingerprint_encoder = Marshal.method(:dump)
        @snapshot_fingerprint_sha256 = SnapshotFingerprintIR.digest(snapshot,
          encoder: @snapshot_fingerprint_encoder).freeze
      end
      # Original issuance still verifies the canonical snapshot digest and
      # every source/Host/symbol condition before freezing this Result.
      super
    end

    def validate_for_snapshot(snapshot:, emitted_wat:)
      return super unless @snapshot_fingerprint_sha256
      return false unless snapshot.equal?(@snapshot)
      return false unless snapshot.fetch('classes').equal?(@classes_map)
      return false unless snapshot.fetch('methods').equal?(@app_method_map)
      return false unless snapshot.key?('core_methods') ? snapshot.fetch('core_methods').equal?(@core_method_map) : @core_method_map.nil?
      return false unless emitted_wat.is_a?(String)
      return false unless Digest::SHA256.hexdigest(emitted_wat.b) == @wat_sha256
      return false unless Marshal.method(:dump) == @snapshot_fingerprint_encoder
      return false unless SnapshotFingerprintIR.digest(snapshot,
        encoder: @snapshot_fingerprint_encoder) == @snapshot_fingerprint_sha256
      return false unless NativeRuntimeEdgeAudit.stable_digest(@symbol_ids) == @symbol_ids_sha256
      return false unless NativeRuntimeEdgeAudit.stable_digest(@emitted_symbol_ids) == @symbol_ids_sha256
      self_revalidate
    rescue KeyError, TypeError, ArgumentError, NativeRuntimeEdgeAudit::AuditRejected
      false
    end

    def validate_for_compiler_context(generator:, snapshot:, emitted_wat:)
      return false unless generator.equal?(@generator)
      return false unless generator.class.equal?(@generator_class)
      return false unless NativeRuntimeEdgeAudit.generator_method_chain_matches?(generator, @generator_methods)
      return false unless generator.method(:generate) == @generator_method
      return false unless generator.method(:generate).source_location == @generator_method.source_location
      return false unless snapshot.equal?(@snapshot)
      return false unless generator.instance_variable_get(:@snapshot).equal?(@snapshot)
      return false unless generator.instance_variable_get(:@symbol_ids).equal?(@symbol_ids)
      return false unless NativeRuntimeEdgeAudit.generator_context_digest(generator) == @generator_context_sha256
      return false unless NativeRuntimeEdgeAudit.compiler_source_digest(@source_root) == @compiler_sources_sha256
      return false unless NativeRuntimeEdgeAudit.environment_digest == @environment_sha256
      validate_for_snapshot(snapshot: snapshot, emitted_wat: emitted_wat)
    rescue KeyError, TypeError, ArgumentError, NativeRuntimeEdgeAudit::AuditRejected, SystemCallError
      false
    end
  end
  NativeRuntimeEdgeAudit::Result.prepend(CompilerContextValidationIR)
end
