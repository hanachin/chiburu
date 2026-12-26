# frozen_string_literal: true
require_relative '../chiburu/lib/execution_compiler'
require_relative 'audit_analysis_cache'
require_relative 'wasm_lowering'
require_relative 'low_level_ir'
require_relative '../capture/preparation'
require_relative '../chiburu/lib/host_codec_entry_contract'

module ChiburuPrototype
  # Native IR entry point. Audit and selection bind the actual emitting generator.
  class IRCompletionCompiler
    attr_reader :lowering, :manifest, :generator, :body_release_pipeline, :ruby_ir
    FLAGS = %i[full_direct_body_sharing full_direct_readonly_table_sharing
               full_direct_continuation_boundary_compression full_direct_pure_pc_update_elision
               full_direct_i32_constant_fold full_direct_dispatch_table full_direct_event_outlining].freeze
    def initialize(snapshot, app_rite: nil, entry_contract: 'raw', body_release: false, **flags)
      raise ArgumentError, 'unknown IR compiler option' unless (flags.keys - FLAGS).empty?
      raise ArgumentError, 'invalid entry contract' unless %w[raw host_call_json_env].include?(entry_contract)
      @flags = flags
      @entry_contract = entry_contract
      raise ArgumentError, 'body release requires HostCodec entry' if body_release && entry_contract != 'host_call_json_env'
      @body_release = body_release
      @ruby_ir = RubyIR::Preparation.apply(snapshot, app_rite: app_rite)
      @snapshot = @ruby_ir.snapshot
      @core_semantic_upgraded = ENV['CHIBURU_CORE_SEMANTIC_UPGRADE'] == '1'
    end

    def generate
      if @body_release
        require_relative 'ir_body_release'
        fingerprint = generation_fingerprint
        if @body_release_pipeline && @generation_fingerprint == fingerprint
          return @body_release_pipeline.cached_output
        end
        @body_release_pipeline = IRBodyRelease.new(program: @ruby_ir,
          flags: @flags, core_semantic_upgraded: @core_semantic_upgraded)
        wat = @body_release_pipeline.generate
        @generator = @body_release_pipeline.generator
        @manifest = @generator.manifest.merge('backend'=>'native_ir_completion',
          'entry_contract'=>@body_release_pipeline.audit.entry_manifest, 'ruby_ir'=>@ruby_ir.summary,
          'method_deletion_authorized'=>true, 'ir_body_release'=>@body_release_pipeline.report)
        raise IRBodyRelease::Rejected, 'IR source/input changed during generation' unless fingerprint == generation_fingerprint
        @generation_fingerprint = fingerprint
        return wat
      end
      analysis_session = RubyIR::AnalysisSession.new(@ruby_ir)
      analysis_session.within do
        @lowering = WasmLowering.lower(@ruby_ir,
          specialize: true, trim: false, reachability: false, retention_mode: 'all_saved',
          full_direct: true, full_retention: 'all_saved',
          core_semantic_upgraded: @core_semantic_upgraded, **@flags)
        @generator = @lowering.generator
        wat = @generator.generate
        wat, entry = HostCodecIR.apply(wat, opt_in: @entry_contract == 'host_call_json_env')
        @manifest = @generator.manifest.merge('backend' => 'native_ir_completion',
          'entry_contract' => entry, 'ruby_ir' => @ruby_ir.summary, 'method_deletion_authorized' => false,
          'analysis_ir'=>analysis_session.summary, 'lowering'=>@lowering.summary)
        wat
      end
    end

    private

    def generation_fingerprint
      paths = %w[ir_completion_compiler.rb ir_body_release.rb audit_analysis_cache.rb wasm_lowering.rb wasm_initialization.rb].map { |name| File.join(__dir__,name) }
      paths.concat(LowLevelIR::SOURCES.map { |name| File.join(__dir__, name) })
      %w[pack_preparation.rb generator_preparation.rb analysis_index.rb analysis_session.rb analysis_adapters.rb fixed_analysis_projection.rb program.rb preparation.rb core_update.rb core_fingerprint_facts.rb core_build_artifact.rb regexp_graft.rb function_append.rb append_plan.rb runtime_functions.rb native_core.rb core_installation.rb core_relocation.rb native_rite.rb native_rite_runtime.rb native_source.rb native_release.rb program_draft.rb initialization_image.rb initialization_projection.rb snapshot_identity.rb core_capture.rb project_capture.rb].each { |name| paths << File.expand_path('../capture/'+name, __dir__) }
      sources = paths.sort.map { |path| [path, Digest::SHA256.file(path).hexdigest] }
      NativeRuntimeEdgeAudit.stable_digest([@snapshot, @flags, @entry_contract, @core_semantic_upgraded,
        sources, NativeRuntimeEdgeAudit.compiler_source_digest(File.expand_path('../chiburu', __dir__)),
        NativeRuntimeEdgeAudit.environment_digest])
    end
  end
end
