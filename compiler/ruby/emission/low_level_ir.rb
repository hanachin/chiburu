# frozen_string_literal: true
require_relative 'scalar_instruction_validation_ir'
require_relative 'allocation_lean_direct_audit_ir'
require_relative 'native_runtime_edge_audit_ir'
require_relative 'host_codec_ir'
require_relative 'native_runtime_edge_consumers_ir'
require_relative 'root_scope_data_ir'
require_relative 'runtime_source_loader_boundary_ir'
require_relative 'array_constructor_copy_ir'
require_relative 'compiler_context_validation_ir'
require_relative 'deferred_assembly_output_ir'
require_relative 'collection_rewrite_ir'
require_relative 'sparse_data_scan_ir'

module ChiburuPrototype
  # The E-stage consumers share the same authenticated immutable Assembly.
  # Their separate source bindings are checked on every audit revalidation.
  module LowLevelIR
    SOURCES = %w[low_level_ir.rb scalar_instruction_validation_ir.rb allocation_lean_direct_audit_ir.rb audit_analysis_cache.rb native_runtime_edge_audit_ir.rb host_codec_ir.rb
      native_runtime_edge_consumers_ir.rb root_scope_data_ir.rb typed_audit_projection_ir.rb deferred_assembly_output_ir.rb typed_function_output_ir.rb
      runtime_source_loader_boundary_ir.rb array_constructor_copy_ir.rb compiler_context_validation_ir.rb snapshot_fingerprint_ir.rb function_equality_ir.rb definition_origin_ir.rb frame_definition_origin_ir.rb collection_rewrite_ir.rb irep_lowering_ir.rb flow_lowering_ir.rb sparse_data_scan_ir.rb].freeze
  end
  [HostCodecIR, HostCodecIR::Emission, HostCodecIR::Index].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter, path: File.join(__dir__, 'host_codec_ir.rb'))
  end
  NativeRuntimeEdgeAuditIR.bind_adapter(AuditAnalysisCache, path: File.join(__dir__, 'audit_analysis_cache.rb')) if defined?(AuditAnalysisCache)
  NativeRuntimeEdgeAuditIR.bind_adapter(LowLevelIR, path: __FILE__)
  NativeRuntimeEdgeAuditIR.bind_adapter(CollectionRewriteIR,path:File.join(__dir__,'collection_rewrite_ir.rb'))
  NativeRuntimeEdgeAuditIR.bind_adapter(SparseDataScanIR,path:File.join(__dir__,'sparse_data_scan_ir.rb'))
  NativeRuntimeEdgeAuditIR.bind_target(ModuleIR::SparseDataIR,singleton:true)
  [ScalarInstructionValidationIR,ScalarInstructionValidationIR::Validation].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter,path:File.join(__dir__,'scalar_instruction_validation_ir.rb'))
  end
  [ModuleIR::AllocationLeanFullDirectAudit,AllocationLeanDirectAuditIR,AllocationLeanDirectAuditIR::Factory].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter,path:File.join(__dir__,'allocation_lean_direct_audit_ir.rb'))
  end
  NativeRuntimeEdgeAuditIR.bind_target(ModuleIR::Instruction)
  NativeRuntimeEdgeAuditIR.bind_target(ModuleIR::FullDirectAssemblyAudit,singleton:true)
  [DeferredAssemblyOutputIR::Ticket, DeferredAssemblyOutputIR::Session,
    DeferredAssemblyOutputIR::Writer, DeferredAssemblyOutputIR::EmissionFactory,
    DeferredAssemblyOutputIR::RenderSessionFactory].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter,path:File.join(__dir__,'deferred_assembly_output_ir.rb'))
  end
  NativeRuntimeEdgeAuditIR.bind_target(ModuleIR::AssemblyWatWriter)
  NativeRuntimeEdgeAuditIR.bind_target(ModuleIR::AssemblyEmission,singleton:true)
  NativeRuntimeEdgeAuditIR.bind_target(ModuleIR::AssemblyRenderSession,singleton:true)
  [ArrayConstructorCopyIR,ArrayConstructorCopyIR::Producer].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter,path:File.join(__dir__,'array_constructor_copy_ir.rb'))
  end
  NativeRuntimeEdgeAuditIR.bind_target(ModuleIR::NativeCollectionRuntimeIR,singleton:true)
  NativeRuntimeEdgeAuditIR.bind_adapter(CompilerContextValidationIR,
    path: File.join(__dir__, 'compiler_context_validation_ir.rb'))
  NativeRuntimeEdgeAuditIR.bind_adapter(SnapshotFingerprintIR,
    path: File.join(__dir__, 'snapshot_fingerprint_ir.rb'))
  [NativeRuntimeEdgeAudit::Analyzer, NativeRuntimeEdgeAudit::Result,
    MethodImplementationRootScope.const_get(:Assessment, false)].each do |target|
    NativeRuntimeEdgeAuditIR.bind_target(target)
  end
  [NativeRuntimeEdgeAudit, NativeCallbackReceivers, NativeCopyActivationContracts,
    RuntimeSourceLoaderBoundary].each do |target|
    NativeRuntimeEdgeAuditIR.bind_target(target, singleton: true)
  end
  NativeRuntimeEdgeAuditIR.seal!
end
