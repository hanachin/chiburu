# Exercise the normal build and Node loader in an isolated application tree.
require 'fileutils'
require 'open3'
require_relative '../../lib/chiburu/package'
root = File.expand_path('../..', __dir__)
work = File.join(root, '.build/regexp-build-app')
FileUtils.mkdir_p(work)
Chiburu::Package.new(root).files.each do |file|
  destination = File.join(work, file.delete_prefix(root + '/'))
  FileUtils.mkdir_p(File.dirname(destination))
  FileUtils.cp(file, destination, preserve: true)
end
# Reuse generated core and libm inputs; Rake still checks source/compiler mtimes.
FileUtils.cp_r(File.join(root, 'runtime/core/.'), File.join(work, 'runtime/core'), preserve: true)
FileUtils.mkdir_p(File.join(work, '.build'))
FileUtils.cp(File.join(root, '.build/libm.rlib'), File.join(work, '.build/libm.rlib'))
FileUtils.mkdir_p(File.join(work, 'sig'))
FileUtils.cp(File.join(root, 'sig/chiburu.rbs'), File.join(work, 'sig/chiburu.rbs'))
FileUtils.cp(File.join(root, 'tests/regexp/rack-app.rb'), File.join(work, 'app.rb'))
abort unless system('bundle', 'exec', 'rake', 'build', chdir: work)
abort unless system('node', '--input-type=module', '-e', <<~JS, chdir: work)
  import assert from 'node:assert/strict';
  import fs from 'node:fs';
  import {spawnSync} from 'node:child_process';
  import regexpMatch from './app/regexp.mjs';
  import {createWorkerHandler} from './worker-runtime.mjs';
  import {loadApp} from './bridge.mjs';
  const focus=JSON.parse(fs.readFileSync('results/build.json')).focus_build;
  assert.equal(focus.status,'specialized');
  const graph=focus.reachability;
  assert.equal(graph.status,'pruned');
  assert.ok(graph.methods_after < graph.methods_before, JSON.stringify(graph.blockers));
  assert.equal(graph.rows.find(row=>row.name==='run').retained,true);
  const fetch=await loadApp();
  for(let i=0;i<2;i++){
    const response=fetch(new Request('https://example.test/'));
    assert.equal(response.status,200);
    assert.equal(await response.text(),'😀:3,10');
  }
  const worker=createWorkerHandler(new WebAssembly.Module(fs.readFileSync('app/app.wasm')),fs.readFileSync('app/app.mrb'),{regexpMatch});
  assert.equal(await worker(new Request('https://example.test/')).text(),'😀:3,10');
  const paths=['app/app.mrb','app/app.wasm'],before=paths.map(p=>fs.readFileSync(p));
  fs.unlinkSync('app/regexp.json');fs.unlinkSync('app/regexp.mjs');
  const rebuilt=spawnSync('bundle',['exec','rake','build'],{encoding:'utf8'});
  assert.equal(rebuilt.status,0,rebuilt.stderr);
  paths.forEach((p,i)=>assert.deepEqual(fs.readFileSync(p),before[i]));
  assert.equal(await (await loadApp())(new Request('https://example.test/')).text(),'😀:3,10');
  console.log('normal build: Node requests, Worker matcher and deleted registry recovery passed');
JS
