import {test} from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';

const read=name=>fs.readFileSync(new URL(`../${name}`,import.meta.url),'utf8');

test('Cloudflare Worker entry imports generated Wasm and RITE',()=>{
 const entry=read('worker.mjs');
 assert.match(entry,/import appWasm from ['"]\.\/app\/app\.wasm['"]/);
 assert.match(entry,/import appBytecode from ['"]\.\/app\/app\.mrb['"]/);
 assert.match(entry,/import backends from ['"]\.\/host\/registry\.mjs['"]/);
 assert.match(entry,/createWorkerHandler\([^;]+\{regexpMatch,routeMatch,backends\}\)/);
 const config=read('wrangler.toml');
 assert.match(config,/^main = ["']dist\/worker\.mjs["']$/m);
 assert.match(config,/\[\[rules\]\][\s\S]*?type = ["']Data["'][\s\S]*?globs = \[["']\*\*\/\*\.mrb["']\][\s\S]*?fallthrough = true/);
});

test('D1 example treats RITE bytecode as data',()=>{
 const config=read('examples/d1-articles/wrangler.toml');
 assert.match(config,/\[\[rules\]\][\s\S]*?type = ["']Data["'][\s\S]*?globs = \[["']\*\*\/\*\.mrb["']\][\s\S]*?fallthrough = true/);
});

test('production Worker host has no Node thread transport',()=>{
 for(const name of ['worker.mjs','worker-runtime.mjs','rack.mjs','services.mjs','time-host.mjs']){
  const source=read(name);
  assert.doesNotMatch(source,/from ['"]node:/,name);
  assert.doesNotMatch(source,/\bworker_threads\b|\bSharedArrayBuffer\b|\bAtomics\b/,name);
 }
});
