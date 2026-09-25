# frozen_string_literal: true
require 'fileutils'
require_relative '../../lib/chiburu/package'
root = File.expand_path('../..', __dir__)
work = File.join(root, '.build/memory-focus')
Chiburu::Package.new(root).files.each do |file|
  target = File.join(work, file.delete_prefix(root + '/'))
  FileUtils.mkdir_p(File.dirname(target))
  FileUtils.cp(file, target, preserve: true)
end
FileUtils.cp_r(File.join(root, 'runtime/core/.'), File.join(work, 'runtime/core'), preserve: true)
FileUtils.mkdir_p(File.join(work, '.build'))
FileUtils.cp(File.join(root, '.build/libm.rlib'), File.join(work, '.build/libm.rlib'))
File.write(File.join(work, 'app.rb'), <<~'RUBY')
  class App
    def initialize
      @prefix = "猫" * 24_000
      @items = Array.new(300, 7)
    end
    def call(env)
      [200, {"content-type" => "text/plain; charset=utf-8"}, [@prefix + env["PATH_INFO"] + @items[299].to_s]]
    end
  end
  app = App.new
  Chiburu.focus
  Chiburu.run(app)
RUBY
abort 'focus build failed' unless system({'CHIBURU_FOCUS'=>'required'}, 'bundle', 'exec', 'rake', 'build', chdir: work)
abort 'focus response failed' unless system('node', '--input-type=module', '-e', <<~'JS', chdir: work)
  import assert from 'node:assert/strict';
  import fs from 'node:fs';
  import {createWorkerHandler} from './worker-runtime.mjs';
  const focused=JSON.parse(fs.readFileSync('results/build.json')).focus_build;
  assert.equal(focused.status,'specialized');
  for(const base of ['app/app','.build/app-original']){
    const fetch=createWorkerHandler(new WebAssembly.Module(fs.readFileSync(base+'.wasm')),fs.readFileSync(base+'.mrb'));
    for(const path of ['/large','/again']){
      const response=await fetch(new Request('https://example.test'+path));
      assert.equal(response.status,200);
      assert.equal(await response.text(),'猫'.repeat(24_000)+path+'7');
    }
  }
  console.log(JSON.stringify({requests:4,focus:focused.status,wasm:fs.statSync('app/app.wasm').size,rite:fs.statSync('app/app.mrb').size}));
JS
