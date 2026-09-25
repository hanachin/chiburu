# frozen_string_literal: true
require_relative 'tasks'
module Chiburu
  class IrepCapacity
    def initialize(root) = @root = root
    def run
      previous = ENV['CHIBURU_MAX_IREPS']
      dir = File.join(@root, '.build/irep-capacity')
      FileUtils.mkdir_p(dir)
      source = File.join(@root, 'tests/vm/class-variables.rb')
      bytecode = File.join(dir, 'application.mrb')
      raise 'fixture compilation failed' unless system(ENV.fetch('MRBC'), '-o', bytecode, source)
      features = Features.new(File.binread(bytecode))
      flags = features.configuration(File.join(@root, 'runtime'), error_details: true)
      raise 'expected Enumerable core in fixture' unless flags.include?('op_enumerable')
      required = features.rite.records.size + flags.count { |flag| flag.start_with?('chiburu_core_') }
      [required - 1, required].each do |limit|
        ENV['CHIBURU_MAX_IREPS'] = limit.to_s
        wasm = File.join(dir, "#{limit}.wasm")
        command = [ENV.fetch('RUSTC'), *Tasks.rust_flags, '--extern', "libm=#{File.join(@root, '.build/libm.rlib')}", *Tasks.irep_id_rust_flags(bytecode, flags), *flags.flat_map { |flag| ['--cfg', flag] }, File.join(@root, 'runtime/src/lib.rs'), '-o', wasm]
        raise 'VM compilation failed' unless system(*command)
        manifest = File.join(dir, "#{limit}.json")
        File.write(manifest, JSON.generate([{file: 'class-variables', bytecode: bytecode}]))
        raise 'VM execution failed' unless system(ENV.fetch('NODE', 'node'), File.join(@root, 'lib/chiburu/probe-runner.mjs'), wasm, manifest)
        row = JSON.parse(File.read(manifest)).first
        valid = limit == required ? row['status'] == 'passed' : row['status'] == 'vm_error' && row['detail'].start_with?('VM 262:')
        raise "IREP boundary failure: #{row}" unless valid
      end
      puts "IREP capacity: insufficient at #{required - 1}, passed at #{required} (same RITE)"
    ensure
      ENV['CHIBURU_MAX_IREPS'] = previous
    end
  end
end
