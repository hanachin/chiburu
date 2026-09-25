# frozen_string_literal: true
require_relative 'tasks'
module Chiburu
  class RegisterCapacity
    def initialize(root) = @root = root
    def run
      variables = %w[CHIBURU_MAX_REGS CHIBURU_MAX_ARRAYS CHIBURU_ARRAY_ELEMS]
      previous = ENV.values_at(*variables)
      ENV['CHIBURU_MAX_ARRAYS'] = '256'
      ENV['CHIBURU_ARRAY_ELEMS'] = '2048'
      dir = File.join(@root, '.build/register-capacity')
      FileUtils.mkdir_p(dir)
      bytecode = File.join(dir, 'application.mrb')
      raise 'fixture compilation failed' unless system(ENV.fetch('MRBC'), '-o', bytecode, File.join(@root, 'tests/capacity/registers.rb'))
      reference, status = Open3.capture2e(ENV.fetch('MRUBY'), '-b', bytecode)
      raise "reference failure: #{reference}" unless status.success? && reference.lines.any? { |line| line.strip == 'CHIBURU_PROBE_PASS' }
      features = Features.new(File.binread(bytecode))
      flags = features.configuration(File.join(@root, 'runtime'), error_details: true)
      required = features.rite.records.map { |record| record.fetch(:nregs) }.max
      if flags.include?('op_enumerable')
        required = [required, Rite.new(File.binread(File.join(@root, 'runtime/core/iteration-enumerable.mrb'))).records.map { |record| record.fetch(:nregs) }.max].max
      end
      raise 'fixture must exercise more than 32 registers' unless (33..255).cover?(required)
      results = [32, required - 1, required, 255].uniq.map do |limit|
        ENV['CHIBURU_MAX_REGS'] = limit.to_s
        wasm = File.join(dir, "#{limit}.wasm")
        command = [ENV.fetch('RUSTC'), *Tasks.rust_flags, '--extern', "libm=#{File.join(@root, '.build/libm.rlib')}", *flags.flat_map { |flag| ['--cfg', flag] }, File.join(@root, 'runtime/src/lib.rs'), '-o', wasm]
        raise 'VM compilation failed' unless system(*command)
        manifest = File.join(dir, "#{limit}.json")
        File.write(manifest, JSON.generate([{file: 'registers', bytecode: bytecode}]))
        raise 'VM execution failed' unless system(ENV.fetch('NODE', 'node'), File.join(@root, 'lib/chiburu/probe-runner.mjs'), wasm, manifest)
        row = JSON.parse(File.read(manifest)).first
        valid = limit >= required ? row['status'] == 'passed' : row['status'] == 'vm_error' && row['detail'].start_with?('VM 107:')
        raise "register boundary failure: #{row}" unless valid
        puts "Registers #{limit}: #{row['status']} (required #{required})"
        $stdout.flush
        {max_regs: limit, required: required, wasm_bytes: File.size(wasm), result: row.reject { |key, _| key == 'bytecode' }}
      end
      Chiburu.write(File.join(@root, 'results/register-capacity.json'), JSON.pretty_generate(results) + "\n")
    ensure
      variables.zip(previous).each { |variable, value| ENV[variable] = value }
    end
  end
end
