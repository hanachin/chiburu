# frozen_string_literal: true
# Run with CHIBURU_VM_PROFILE=mruby-numeric-test and eight context slots.
require 'json'
require 'rbconfig'
require 'tempfile'
require_relative '../lib/chiburu/vm_config'
root=File.expand_path('..',__dir__)
abort 'this boundary fixture requires eight contexts' unless Chiburu::VMConfig.settings[:max_enum_contexts]==8
wasm=File.join(root,'.build/vm/enumerator-capacity.wasm')
abort 'build failed' unless system(RbConfig.ruby,'-S','rake','-f',File.join(root,'Rakefile'),'chiburu:configure',wasm)
Tempfile.create(['enumerator-capacity','.json']) do |manifest|
  manifest.write(JSON.generate([{file:'enumerator-capacity',bytecode:wasm.sub(/wasm$/, 'mrb')}]));manifest.flush
  abort 'runner failed' unless system(ENV.fetch('NODE','node'),File.join(root,'lib/chiburu/probe-runner.mjs'),wasm,manifest.path)
  rows=JSON.parse(File.read(manifest.path));rows.each { |row| row.delete('bytecode') }
  File.write(File.join(root,'results/enumerator-capacity.json'),JSON.pretty_generate(rows)+"\n")
  puts JSON.generate(rows)
  abort 'capacity regression failed' unless rows.all? { |row| row['status']=='passed' }
end
