# frozen_string_literal: true
require 'json'
require 'open3'
require 'digest'
require_relative 'focus_entry'
require_relative 'files'
require_relative 'rack_entry'

module Chiburu
  # The ordinary pair is always built first. Unsupported snapshots never replace it.
  class FocusBuild
    class Unsupported < StandardError; end
    def self.settings
      mode = ENV.fetch('CHIBURU_FOCUS', 'auto')
      raise ArgumentError, 'CHIBURU_FOCUS must be auto, off, or required' unless %w[auto off required].include?(mode)
      {mode: mode, node: ENV.fetch('NODE', 'node'), capture_timeout_ms: 5000}
    end

    def initialize(root)
      @root = File.expand_path(root)
    end

    def run(source:, bytecode:, wasm:)
      settings = self.class.settings
      ordinary = {status: 'ordinary', mode: settings[:mode], rite_path: bytecode, wasm_path: wasm}
      return ordinary.merge(reason: 'disabled') if settings[:mode] == 'off'
      entry = FocusEntry.analyze(source)
      if entry[:kind] == 'none'
        raise Unsupported, 'Chiburu.focus is absent' if settings[:mode] == 'required'
        return ordinary.merge(reason: 'no focus boundary')
      end
      work = File.join(@root, '.build/focus-build')
      FileUtils.rm_rf(work)
      FileUtils.mkdir_p(work)
      capture(@root, work, bytecode)
      result = specialize(@root, work, bytecode)
      result.merge(status: 'specialized', mode: settings[:mode])
    rescue Unsupported => error
      raise if settings[:mode] == 'required'
      warn "Chiburu.focus: using ordinary build: #{error.message}"
      ordinary.merge(status: 'fallback', reason: error.message)
    end

    def run_capture(wasm, bytecode, output)
      stdout, stderr, status = Open3.capture3(self.class.settings[:node], File.join(__dir__, 'focus/capture.mjs'), wasm, bytecode, output, self.class.settings[:capture_timeout_ms].to_s, @root)
      raise "focus capture runner failed: #{stderr}" unless status.success?
      outcome = JSON.parse(stdout)
      raise Unsupported, outcome.fetch('reason') unless outcome.fetch('captured')
    end
  end
end
require_relative 'focus/capture'
require_relative 'focus/build'
