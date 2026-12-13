# frozen_string_literal: true
require_relative 'core_update'
require_relative 'program_draft'
require_relative 'regexp_graft'
require_relative 'analysis_adapters'
require_relative 'fixed_analysis_projection'
require_relative '../chiburu/lib/execution_compiler'
module ChiburuPrototype
  module RubyIR
    module Preparation
      # Preserve validation order: queries refer to the captured application,
      # before inert autoload roots and request settings are added.
      def self.prepare_capture(input, app_rite:)
        return apply(input, app_rite: app_rite) unless input.instance_of?(ProgramDraft)
        snapshot = input.snapshot
        key = RegexpGraft::METHOD_KEY
        if ENV['CHIBURU_CORE_SEMANTIC_UPGRADE'] == '1' ||
           (app_rite && !snapshot.fetch('methods', {}).key?(key) && !snapshot.fetch('core_methods', {}).key?(key))
          return apply(input.publish, app_rite: app_rite)
        end
        validate_sites(snapshot) { FixedAnalysisProjection.view(snapshot) }
        input.dup
      end

      def self.validate_sites(snapshot)
        return unless Array(snapshot.dig('source_loader','query_sites')).any? ||
                      Array(snapshot.dig('source_loader','environment_sites')).any?
        GenericReachability.new(yield, supported_opcodes: GenericGenerator::OPCODES).solve
        DefinedQueryReachabilityGuard.validate_sites!(snapshot)
        GuestEnvironmentReachabilityGuard.validate_sites!(snapshot)
      end
      private_class_method :validate_sites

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
        AnalysisSession.new(program).within do
          validate_sites(snapshot) { FixedAnalysisProjection.apply(program) }
        end
        program
      end
    end
  end
end
