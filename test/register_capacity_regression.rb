# frozen_string_literal: true
# Same unchanged upstream assertion and bytecode, four compile-time limits.
require 'json'
require 'fileutils'
require 'rbconfig'
require 'digest'
require_relative '../lib/chiburu/rite'
root = File.expand_path('..', __dir__)
out = File.join(root, 'results/register-capacity')
FileUtils.mkdir_p(out)
rows = [65, 98, 99, 128].map do |limit|
  env = {'CHIBURU_VM_PROFILE' => 'mruby-numeric-test', 'CHIBURU_MAX_REGS' => limit.to_s}
  command = 'Chiburu::MrubyProbe.new(ARGV.fetch(0), cases: "codegen.rb:17").run'
  log = File.join(out, "regs-#{limit}.log")
  File.open(log, 'w') do |io|
    abort "probe failed at #{limit}" unless system(env, RbConfig.ruby, "-I#{File.join(root, 'lib')}", '-rchiburu/tasks', '-rchiburu/mruby_probe', '-e', command, root, out: io, err: io)
  end
  report = JSON.parse(File.read(File.join(root, 'results/mruby-focused.json')))
  File.write(File.join(out, "regs-#{limit}.json"), JSON.pretty_generate(report) + "\n")
  entry = report.fetch('cases').fetch(0)
  manifest = JSON.parse(File.read(File.join(root, '.build/mruby-focused/manifest.json')))
  bytes = File.binread(manifest.fetch(0).fetch('bytecode'))
  required = Chiburu::Rite.new(bytes).records.map { |r| r.fetch(:nregs) }.max
  expected = limit < 128 ? 'vm_error' : 'passed'
  abort "unexpected result at #{limit}: #{entry.inspect}" unless entry.fetch('status') == expected
  abort "unsafe rejection at #{limit}" if expected == 'vm_error' && !entry.fetch('detail').start_with?(limit < required ? 'VM 107:' : 'VM 28:')
  {max_regs: limit, required_nregs: required, expanded_call_registers: 128, bytecode_sha256: Digest::SHA256.hexdigest(bytes), status: entry.fetch('status'), detail: entry.fetch('detail'), verified: true}
end
abort 'different bytecode across limits' unless rows.map { |r| r[:bytecode_sha256] }.uniq.size == 1
report = {scope: 'Unchanged mruby 4.0.0 codegen.rb:17, 127 arguments', profile: 'mruby-numeric-test with per-process max_regs override', default_profile_changed: false, results: rows}
File.write(File.join(out, 'summary.json'), JSON.pretty_generate(report) + "\n")
puts JSON.generate(report)
