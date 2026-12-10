# frozen_string_literal: true
require_relative '../capture/analysis_adapters'
require_relative '../capture/generator_preparation'
require_relative '../capture/fixed_analysis_projection'
require_relative 'wasm_initialization'
module ChiburuPrototype
  module WasmLowering
    # A target result owns its emitter and ABI state. Multiple backends can
    # consume the same immutable semantic Program without sharing mutable state.
    class Result
      attr_reader :program, :generator
      def initialize(prepared, options)
        @program=prepared.program
        RubyIR::AnalysisSession.current&.register(@program)
        @generator=GenericGenerator.allocate
        options=options.merge(trim:false,reachability:false) if prepared.saved_native_proc
        @generator.initialize_wasm(prepared,**options)
        raise 'lowering changed Program identity' unless @generator.instance_variable_get(:@snapshot).equal?(@program.snapshot)
        freeze
      end
      def symbol_ids = generator.instance_variable_get(:@symbol_ids)
      def runtime_layouts = generator.instance_variable_get(:@runtime_layouts)
      def heap = generator.instance_variable_get(:@restored)
      def summary
        {'backend'=>'wasm','program_digest'=>program.digest,'mutable_snapshot_copies'=>0,
         'symbol_count'=>symbol_ids.size,'instance_layouts'=>runtime_layouts.size,
         'deletion_authority'=>false}
      end
    end
    def self.lower(program, **options)
      prepared=RubyIR::GeneratorPreparation.apply(program,
        core_semantic_upgraded:options.fetch(:core_semantic_upgraded,false))
      Result.new(prepared,options)
    end
  end
end
