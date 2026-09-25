require 'fileutils'
require_relative '../../lib/chiburu/package'
root = File.expand_path('../..', __dir__)
mode = ARGV.fetch(0, 'off')
abort 'mode must be off or required' unless %w[off required].include?(mode)
work = File.join(root, mode == 'off' ? '.build/routes-build-app' : '.build/routes-focus-app')
Chiburu::Package.new(root).files.each do |file|
  destination = File.join(work, file.delete_prefix(root + '/'))
  FileUtils.mkdir_p(File.dirname(destination))
  FileUtils.cp(file, destination, preserve: true)
end
FileUtils.cp_r(File.join(root, 'runtime/core/.'), File.join(work, 'runtime/core'), preserve: true)
FileUtils.mkdir_p(File.join(work, '.build'))
FileUtils.cp(File.join(root, '.build/libm.rlib'), File.join(work, '.build/libm.rlib'))
FileUtils.cp(File.join(root, 'tests/routes-app.rb'), File.join(work, 'app.rb'))
abort unless system({'CHIBURU_FOCUS'=>mode}, 'bundle', 'exec', 'rake', 'build', chdir: work)
abort unless system({'ROUTES_TEST_FOCUS'=>mode}, 'node', '--input-type=module', '-e', <<~'JS', chdir: work)
  import assert from 'node:assert/strict';
  import fs from 'node:fs';
  import {spawnSync} from 'node:child_process';
  import {loadApp} from './bridge.mjs';
  import {createWorkerHandler} from './worker-runtime.mjs';
  import routeMatch from './app/routes.mjs';
  const node=await loadApp();
  const worker=createWorkerHandler(new WebAssembly.Module(fs.readFileSync('app/app.wasm')),fs.readFileSync('app/app.mrb'),{routeMatch});
  const original=createWorkerHandler(new WebAssembly.Module(fs.readFileSync('.build/app-original.wasm')),fs.readFileSync('.build/app-original.mrb'),{routeMatch});
  const focus=JSON.parse(fs.readFileSync('results/build.json')).focus_build;
  if(process.env.ROUTES_TEST_FOCUS==='required'){
    assert.equal(focus.status,'specialized');
  }
  for(const fetch of [node,worker,original]){
    const form=new FormData();form.append('name','猫');
    const multipart=await fetch(new Request('https://example.test/users/45',{method:'POST',body:form}));
    assert.equal(multipart.status,201);assert.equal(await multipart.text(),'45:猫');
    for(const [path,options,status,body] of [
      ['/users/new',{},200,'new'],
      ['/users/%E7%8C%AB?id=query',{},200,'user:猫'],
      ['/users/42?name=query',{method:'POST',headers:{'content-type':'application/json'},body:'{"name":"body"}'},201,'42:query'],
      ['/users/43',{method:'POST',headers:{'content-type':'application/x-www-form-urlencoded'},body:'name=form'},201,'43:form'],
      ['/users/44',{method:'POST',headers:{'content-type':'application/json'},body:'{"name":42}'},400,'name must be a String'],
      ['/users/42',{method:'DELETE'},204,''],
      ['/missing',{},404,'Not Found'],
      ['/users/42',{method:'PUT'},404,'Not Found'],
      ['/users/42',{method:'POST',headers:{'content-type':'application/json'},body:'{'},400,'invalid JSON\n']
    ]){
      const response=await fetch(new Request('https://example.test'+path,options));
      const text=await response.text();
      assert.equal(response.status,status,path+': '+text);assert.equal(text,body);
    }
  }
  fs.unlinkSync('app/routes.json');fs.unlinkSync('app/routes.mjs');
  const rebuilt=spawnSync('bundle',['exec','rake','build'],{encoding:'utf8',env:{...process.env,CHIBURU_FOCUS:process.env.ROUTES_TEST_FOCUS}});
  assert.equal(rebuilt.status,0,rebuilt.stderr);
  assert.equal((await (await loadApp())(new Request('https://example.test/users/new'))).status,200);
  console.log(JSON.stringify({requests:30,manifest_rebuild:true,focus:focus.status,wasm:fs.statSync('app/app.wasm').size,rite:fs.statSync('app/app.mrb').size,ordinary_wasm:fs.statSync('.build/app-original.wasm').size,ordinary_rite:fs.statSync('.build/app-original.mrb').size}));
JS
