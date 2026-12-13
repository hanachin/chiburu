# frozen_string_literal: true
require 'json'
require 'open3'
require 'tmpdir'
require_relative 'source_loader_plan'
require_relative 'defined_constant_lowering'
require_relative 'keyword_default_local_lowering'
require_relative 'implicit_super_block_lowering'
require_relative 'regexp_literal_lowering'
require_relative 'rite_bundle'
require_relative 'capture_support'
require_relative 'core_library_source'

module ChiburuPrototype
  class ProjectCapture
    def initialize(mrbc: ENV['MRBC'])
      @mrbc = mrbc
      raise ArgumentError, 'MRBC environment variable is required (mruby 4.0)' unless @mrbc && File.executable?(@mrbc)
      version, status = Open3.capture2e(@mrbc, '--version')
      raise ArgumentError, "mrbc 4.0 required, got #{version.strip}" unless status.success? && version.include?('mruby 4.0')
    end

    def capture(entry, **options)
      require_relative '../../capture/project_capture'
      captured = RubyIR::ProjectCapture.new(mrbc: @mrbc).capture(entry, **options)
      {'rite'=>captured.fetch('rite'), 'snapshot'=>captured.fetch('program').snapshot,
       'plan'=>captured.fetch('plan')}
    end

    private

    def validate_environment(environment)
      raise ArgumentError, 'environment must be a Hash of String keys and String/nil values' unless environment.is_a?(Hash)
      environment.each_with_object({}) do |(key, value), result|
        unless key.is_a?(String) && !key.empty? && !key.include?("\0") && !key.include?('=')
          raise ArgumentError, 'invalid guest environment key'
        end
        unless value.nil? || value.is_a?(String)
          raise ArgumentError, 'guest environment values must be String or nil'
        end
        next if value.nil?
        raise ArgumentError, 'guest environment value contains NUL' if value.include?("\0")
        result[key.dup] = value.dup
      end
    end
  end
end
