# frozen_string_literal: true
require 'json'
require 'fileutils'
root=File.expand_path('../..',__dir__)
Dir.chdir(root)
names=%w[string-extensions string-freeze string-copy string-access string-substitution string-conversion string-iteration string-search array-extensions array-access array-freeze-compare array-mutation array-completion array-initialize array-splat hash-extensions hash-completion hash-freeze hash-defaults hash-dynamic-split hash-key-iteration collection-subclass pack-values encoding time-format]
run_only=ARGV.delete('--run-only')
names.select!{|name|ARGV.include?(name)} unless ARGV.empty?
ENV['CHIBURU_VM_PROFILE']='mruby-numeric-test'
outputs=names.map{|n|File.join(root,'.build/vm',n+'.wasm')}
abort 'build failed' unless run_only || system('bundle','exec','rake','chiburu:configure',*outputs)
rows=names.map do |name|
 path=File.join(root,'.build/memory-tests',name+'.json')
 File.write(path,JSON.generate([{file:name,bytecode:File.join(root,'.build/vm',name+'.mrb')}]))
 abort 'runner failed' unless system('node',File.join(root,'lib/chiburu/probe-runner.mjs'),File.join(root,'.build/vm',name+'.wasm'),path)
 JSON.parse(File.read(path)).first.reject{|k,_|k=='bytecode'}
end
File.write(File.join(root,'.build/memory-tests/regression.json'),JSON.pretty_generate(rows))
puts JSON.pretty_generate(rows)
abort 'regressions failed' unless rows.all?{|r|r['status']=='passed'}
