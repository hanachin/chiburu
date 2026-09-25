# frozen_string_literal: true
require 'json'
require 'fileutils'
require 'open3'
require_relative '../../lib/chiburu/tasks'

root = File.expand_path('../..', __dir__)
work = File.join(root, '.build/memory-tests')
FileUtils.mkdir_p(work)
def checked(*command)
  out, err, status = Open3.capture3(*command)
  raise "#{command.first} failed:\n#{out}\n#{err}" unless status.success?
  out
end
cases = {
  'growth' => File.read(File.join(root, 'tests/vm/memory-growth.rb')),
  'small' => '42',
  'comparison' => 'a=[1]; b=[1]; 100.times { raise unless a==b }; 42',
  'host' => <<~'RUBY',
    input = Host.read("test://input")
    raise "input" unless input.is_a?(Hash)
    raise "string" unless input["text"].bytesize == 90_000
    raise "array" unless input["items"].length == 70_000
    raise "tail" unless input["items"][69_999] == 69_999
    again = Host.read("test://again")
    raise "again" unless again.bytesize == 2_000_000
    raise "preserved" unless input["text"].bytesize == 90_000
    Host.write("test://output", input["text"] + "!")
  RUBY
  'oom' => '"x" * 8_000_000',
  'pool_oom' => 'Array.new(200_000, 7)',
  'grow_failure' => '"x" * 8_000_000',
  'fixed' => '"x" * 9_000',
  'unbounded' => '42',
  'reuse' => '"x" * 100_000'
}
cases.select! { |name, _| ARGV.include?(name) } unless ARGV.empty?
rows = cases.map do |name, source|
  rb, mrb, wasm = %w[rb mrb wasm].map { |ext| File.join(work, "#{name}.#{ext}") }
  File.write(rb, source)
  checked(ENV.fetch('MRBC', 'mrbc'), '-o', mrb, rb)
  checked(ENV.fetch('MRUBY', 'mruby'), rb) if name == 'growth'
  flags = Chiburu::Features.new(File.binread(mrb), real_host: name == 'host').configuration(File.join(root, 'runtime'), host_bridge: name == 'host', real_host: name == 'host', error_details: true)
  previous = ENV['CHIBURU_MEMORY_MAX_BYTES']
  previous_grow = ENV['CHIBURU_MEMORY_GROW']
  ENV['CHIBURU_MEMORY_MAX_BYTES'] = if name == 'unbounded' then '0' elsif %w[oom pool_oom comparison].include?(name) then '1048576' else '33554432' end
  ENV['CHIBURU_MEMORY_GROW'] = name == 'fixed' ? '0' : '1'
  begin
    command = [ENV.fetch('RUSTC', 'rustc'), *Chiburu::Tasks.rust_flags, '--extern', "libm=#{root}/.build/libm.rlib"]
    Chiburu::Tasks.with_irep_capacity(mrb, flags) do |irep_flags|
      checked(*command, *irep_flags, *flags.flat_map { |flag| ['--cfg', flag] }, File.join(root, 'runtime/src/lib.rs'), '-o', wasm)
    end
    output = checked(ENV.fetch('NODE', 'node'), File.join(root, 'test/memory-growth.mjs'), name, wasm, mrb)
    JSON.parse(output).merge('case' => name, 'wasm_bytes' => File.size(wasm), 'rite_bytes' => File.size(mrb))
  ensure
    ENV['CHIBURU_MEMORY_MAX_BYTES'] = previous
    ENV['CHIBURU_MEMORY_GROW'] = previous_grow
  end
end
File.write(File.join(work, 'results.json'), JSON.pretty_generate(rows) + "\n")
puts JSON.pretty_generate(rows)
