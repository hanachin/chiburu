# frozen_string_literal: true
# Run with the existing mruby-numeric-test profile; do not change its limits.
require 'json'
require 'open3'
require 'rbconfig'
require 'tempfile'
require 'fileutils'
root = File.expand_path('..', __dir__)
names = %w[core-block-binding core-definition-hooks core-enumerable-find core-interpolation core-pattern-kernel core-hashadd core-native-alias catch-unwind method-snapshots proc-composition metaprog-lexical native-class-reopen toplevel-include range-ext symbol-ext compar-ext set-ext data-ext enumerator-ext encoding time time-format]
names &= ARGV unless ARGV.empty?
abort 'no matching fixture' if names.empty?
outputs = names.map { |name| File.join(root, '.build/vm', "#{name}.wasm") }
abort 'fixture build failed' unless system(RbConfig.ruby, '-S', 'rake', '-f', File.join(root, 'Rakefile'), 'chiburu:configure', *outputs)
rows = names.map do |name|
  reference = name == 'core-pattern-kernel' ? ENV.fetch('MRUBY_CORE_LANGUAGE') : ENV.fetch('MRUBY', 'mruby')
  stdout, stderr, status = Open3.capture3(reference, File.join(root, 'tests/vm', "#{name}.rb"))
  abort "reference failed: #{name}\n#{stdout}#{stderr}" unless status.success? && stdout.lines.any? { |line| line.strip == 'CHIBURU_PROBE_PASS' }
  row = {file: name, bytecode: File.join(root, '.build/vm', "#{name}.mrb"), reference: 'passed'}
  Tempfile.create(['core-runtime-probe', '.json']) do |manifest|
    manifest.write(JSON.generate([row])); manifest.flush
    abort 'runner failed' unless system(ENV.fetch('NODE', 'node'), File.join(root, 'lib/chiburu/probe-runner.mjs'), File.join(root, '.build/vm', "#{name}.wasm"), manifest.path)
    JSON.parse(File.read(manifest.path)).first.reject { |key, _| key == 'bytecode' }
  end
end
FileUtils.mkdir_p(File.join(root, 'results'))
File.write(File.join(root, 'results/core-runtime-regression.json'), JSON.pretty_generate(rows) + "\n")
puts JSON.generate(rows)
abort 'core-runtime regression failed' unless rows.all? { |row| row['status'] == 'passed' }
