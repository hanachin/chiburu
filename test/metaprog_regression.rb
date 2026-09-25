# frozen_string_literal: true
# Run with the existing mruby-numeric-test profile; do not change its limits.
require 'json'
require 'open3'
require 'rbconfig'
require 'tempfile'
require 'fileutils'
root = File.expand_path('..', __dir__)
names = %w[metaprog-values reflection-values metaprog-hooks metaprog-lexical metaprog-lists metaprog-native-methods metaprog-singleton]
outputs = names.map { |name| File.join(root, '.build/vm', "#{name}.wasm") }
abort 'fixture build failed' unless system(RbConfig.ruby, '-S', 'rake', '-f', File.join(root, 'Rakefile'), 'chiburu:configure', *outputs)
rows = names.map do |name|
  stdout, stderr, status = Open3.capture3(ENV.fetch('MRUBY', 'mruby'), File.join(root, 'tests/vm', "#{name}.rb"))
  abort "reference failed: #{name}\n#{stdout}#{stderr}" unless status.success? && stdout.lines.any? { |line| line.strip == 'CHIBURU_PROBE_PASS' }
  row = {file: name, bytecode: File.join(root, '.build/vm', "#{name}.mrb"), reference: 'passed'}
  Tempfile.create(['metaprog-probe', '.json']) do |manifest|
    manifest.write(JSON.generate([row])); manifest.flush
    abort 'runner failed' unless system(ENV.fetch('NODE', 'node'), File.join(root, 'lib/chiburu/probe-runner.mjs'), File.join(root, '.build/vm', "#{name}.wasm"), manifest.path)
    JSON.parse(File.read(manifest.path)).first.reject { |key, _| key == 'bytecode' }
  end
end
FileUtils.mkdir_p(File.join(root, 'results'))
File.write(File.join(root, 'results/metaprog-regression.json'), JSON.pretty_generate(rows) + "\n")
puts JSON.generate(rows)
abort 'metaprog regression failed' unless rows.all? { |row| row['status'] == 'passed' }
