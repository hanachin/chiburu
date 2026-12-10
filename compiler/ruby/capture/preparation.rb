# frozen_string_literal: true
require_relative 'core_update'
require_relative 'regexp_graft'
require_relative 'analysis_adapters'
require_relative 'fixed_analysis_projection'
require_relative '../chiburu/lib/execution_compiler'
module ChiburuPrototype
  module RubyIR
    module Preparation
      # The explicit full/direct_ireps/all_saved preparation path. Keep query
      # and environment validation even when both core updates are no-ops.
      def self.apply(input, app_rite: nil)
        program = input.instance_of?(Program) ? input : Program.new(JSON.parse(JSON.generate(input)))
        program = CoreUpdate.apply(program) if ENV['CHIBURU_CORE_SEMANTIC_UPGRADE'] == '1'
        snapshot = program.snapshot
        if app_rite
          program = RegexpGraft.apply(program, app_rite)
          snapshot = program.snapshot
        end
        if Array(snapshot.dig('source_loader','query_sites')).any? || Array(snapshot.dig('source_loader','environment_sites')).any?
          AnalysisSession.new(program).within do
            proof = GenericReachability.new(FixedAnalysisProjection.apply(program), supported_opcodes: GenericGenerator::OPCODES)
            proof.solve
            DefinedQueryReachabilityGuard.validate_sites!(snapshot)
            GuestEnvironmentReachabilityGuard.validate_sites!(snapshot)
          end
        end
        program
      end
    end
  end
end
