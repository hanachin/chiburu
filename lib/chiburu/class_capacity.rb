# frozen_string_literal: true
require_relative 'tasks'
module Chiburu
  class ClassCapacity
    def initialize(root) = @root = root
    def run
      previous = ENV['CHIBURU_MAX_CLASSES']
      dir = File.join(@root, '.build/class-capacity')
      FileUtils.mkdir_p(dir)
      rows = [false, true].flat_map do |dynamic|
        [16, 17, 32, 33, 63, 64].map do |count|
          source = File.join(dir, "#{dynamic ? 'dynamic' : 'named'}-#{count}.rb")
          bytecode = source.sub(/rb$/, 'mrb')
          body = dynamic ? "i=0; while i<#{count}; Class.new; i+=1; end" : (0...count).map { |i| "class Capacity#{i}; end" }.join("\n")
          File.write(source, body + "\nputs 'CHIBURU_PROBE_PASS'\n")
          raise 'class fixture compilation failed' unless system(ENV.fetch('MRBC'), '-o', bytecode, source)
          {file: File.basename(source, ".rb"), bytecode: bytecode}
        end
      end
      flags = rows.flat_map { |row| Features.new(File.binread(row[:bytecode])).configuration(File.join(@root, 'runtime'), error_details: true) }.uniq
      [16, 32, 63].each do |limit|
        ENV['CHIBURU_MAX_CLASSES'] = limit.to_s
        wasm = File.join(dir, "#{limit}.wasm")
        command = [ENV.fetch('RUSTC'), *Tasks.rust_flags, *flags.flat_map { |f| ['--cfg', f] }, File.join(@root, 'runtime/src/lib.rs'), '-o', wasm]
        raise 'class VM compilation failed' unless system(*command)
        manifest = File.join(dir, "#{limit}.json")
        File.write(manifest, JSON.generate(rows))
        raise 'class execution failed' unless system(ENV.fetch('NODE', 'node'), File.join(@root, 'lib/chiburu/probe-runner.mjs'), wasm, manifest)
        JSON.parse(File.read(manifest)).each do |row|
          expected = row['file'].split('-').last.to_i <= limit
          valid = expected ? row['status'] == 'passed' : row['status'] == 'vm_error' && row['detail'].start_with?('VM 55:')
          raise "class boundary failure: #{row}" unless valid
        end
      end
      puts 'class capacity: 36 boundary checks passed (16, 32 and 63)'
    ensure
      ENV['CHIBURU_MAX_CLASSES'] = previous
    end
  end
end
