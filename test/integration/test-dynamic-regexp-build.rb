require 'fileutils'
require 'json'
require_relative '../../lib/chiburu/package'
root=File.expand_path('../..',__dir__)
names=ARGV.empty? ? %w[before after before-data] : ARGV
names.each do |name|
  raise 'unknown case' unless %w[before after before-data].include?(name)
  work=File.join(root,'.build',"regexp-dynamic-#{name}")
  Chiburu::Package.new(root).files.each do |file|
    destination=File.join(work,file.delete_prefix(root+'/'))
    FileUtils.mkdir_p(File.dirname(destination))
    FileUtils.cp(file,destination,preserve:true)
  end
  FileUtils.cp_r(root+'/runtime/core/.',work+'/runtime/core',preserve:true)
  FileUtils.mkdir_p(work+'/.build')
  FileUtils.cp(root+'/.build/libm.rlib',work+'/.build/libm.rlib')
  FileUtils.cp(root+"/tests/regexp/dynamic-#{name}.rb",work+'/app.rb')
  abort unless system({'CHIBURU_FOCUS'=>'required'},'bundle','exec','rake','build',chdir:work)
  abort unless system('node','--input-type=module','-e',<<~JS,chdir:work)
    import assert from 'node:assert/strict';
    import fs from 'node:fs';
    import matcher from './app/regexp.mjs';
    import {createWorkerHandler} from './worker-runtime.mjs';
    import {loadApp} from './bridge.mjs';
    const focus=JSON.parse(fs.readFileSync('results/build.json')).focus_build;
    assert.equal(focus.status,'specialized');
    assert.equal(focus.reachability.status,'pruned');
    const dynamic=JSON.parse(fs.readFileSync('app/regexp-runtime.json')).dynamic;
    assert.equal(dynamic,#{name=='after'});
    const worker=createWorkerHandler(new WebAssembly.Module(fs.readFileSync('app/app.wasm')),fs.readFileSync('app/app.mrb'),{regexpMatch:matcher});
    for(const fetch of [worker,await loadApp()])for(let i=0;i<3;i++){
      const response=fetch(new Request('https://example.test/'));
      assert.equal(response.status,200);assert.equal(await response.text(),#{(name=='before-data' ? '😀:3,10' : 'yes').dump});
    }
    console.log(JSON.stringify({name:#{name.dump},dynamic,wasm:fs.statSync('app/app.wasm').size,rite:fs.statSync('app/app.mrb').size}));
  JS
end
