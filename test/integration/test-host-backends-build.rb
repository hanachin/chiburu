# frozen_string_literal: true
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
root = File.expand_path('../..', __dir__)
Dir.chdir(root) do
  app = File.binread('app.rb') if File.file?('app.rb')
  plugin = 'host/example/value.mjs'
  raise 'example backend already exists' if File.exist?(plugin)
  begin
    FileUtils.mkdir_p(File.dirname(plugin))
    File.write(plugin, "import {text} from '../_shared/value.mjs';\nexport function read(context, input){return text(input)+' backend';}\n")
    FileUtils.cp('tests/host-backends-app.rb', 'app.rb')
    raise 'JSON/custom build failed' unless system({'CHIBURU_FOCUS'=>'required'}, 'bundle', 'exec', 'rake', 'build')
    report = JSON.parse(File.read('dist/host-resources.json'))
    expected = %w[example://value json://text json://value rack://env rack://response rack://response/body]
    raise "unexpected resources: #{report}" unless report['mode']=='selected' && report['urls']==expected.sort
    raise 'unused Regexp backend copied' if File.exist?('dist/host/regexp/match.mjs')
    script = <<~JS
      import assert from 'node:assert/strict';
      import fs from 'node:fs';
      import {loadApp} from './bridge.mjs';
      import {createWorkerHandler} from './dist/worker-runtime.mjs';
      const node=await loadApp();
      const worker=createWorkerHandler(new WebAssembly.Module(fs.readFileSync('dist/app/app.wasm')),fs.readFileSync('dist/app/app.mrb'));
      for(const fetch of [node,worker]){
        for(let i=0;i<2;i++){
          const response=await fetch(new Request('https://example.test/'));
          assert.equal(response.status,200,await response.clone().text());
          assert.deepEqual(await response.json(),{name:'沖縄',numbers:[1,1.25],flag:true,none:null,custom:'Ruby backend'});
        }
      }
      console.log('JSON/custom backend: Node and Worker-handler round trips passed');
    JS
    raise 'JSON/custom runtime failed' unless system(ENV.fetch('NODE','node'), '--input-type=module', '-e', script)
  ensure
    FileUtils.rm_f(plugin)
    FileUtils.rmdir(File.dirname(plugin)) if Dir.exist?(File.dirname(plugin)) && Dir.empty?(File.dirname(plugin))
    app ? File.binwrite('app.rb',app) : FileUtils.rm_f('app.rb')
  end
  raise 'restored build failed' unless system('bundle', 'exec', 'rake', 'build')
  raise 'stale custom backend retained' if File.exist?('dist/host/example/value.mjs')
  puts 'Restored application build removed stale custom backend'
end
