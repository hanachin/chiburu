// Link both trial modules to the same memory. The AOT owns the first page.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const directory = process.argv[2];
const file = name => path.join(directory, name);
let vm = fs.readFileSync(file('shared-image.wat'), 'utf8');
let caller = fs.readFileSync(file('caller.wat'), 'utf8');

function only(wat, pattern) {
  const matches = Array.from(wat.matchAll(pattern));
  assert.equal(matches.length, 1, 'Unexpected generated layout ' + pattern);
  return matches[0];
}
const [memory, initial, max] = only(vm, /^\(memory \(export "memory"\) (\d+) (\d+)\)$/gm);
const pages = Number(initial), maximum = Number(max);
const heap = Number(only(vm, /^\(global \$heap\s+\(mut i32\) \(i32.const (\d+)\)\)$/gm)[1]);
const page = 65536;
assert.ok(1 < pages && pages <= maximum && heap >= page && heap <= pages * page, 'Invalid deferred VM heap');
const segments = Array.from(vm.matchAll(/^\(data \(i32.const (\d+)\)/gm), m => Number(m[1]));
const first = segments.reduce((minimum, offset) => Math.min(minimum, offset), Infinity);
assert.ok(segments.length && segments.length === (vm.match(/^\(data /gm) ?? []).length && first >= page,
  'VM data overlaps AOT page or uses an unknown initializer');

assert.ok(vm.startsWith('(module\n') && vm.trimEnd().endsWith('\n)'));
vm = vm.replace(memory, '(export "memory" (memory 0))')
  .replace('(module\n', '(module\n(import "env" "memory" (memory ' + pages + ' ' + maximum + '))\n');
const cell = only(vm, /^\(func \$vm_cell .*$/gm)[0];
vm = vm.trimEnd().slice(0, -1) + '(func (export "capture_env") (param $ctx i32) (result i32) (i32.load (local.get $ctx))))';
const [callerMemory] = only(caller, /^\(memory \(export "memory"\) 1 1\)$/gm);
caller = caller.replace(callerMemory, '(memory (export "memory") 1 ' + maximum + ')');
for (const name of ['open', 'get', 'put']) {
  const [decl] = only(caller, new RegExp('^\\(import "vm" "' + name + '" .*$', 'gm'));
  caller = caller.replace(decl, name === 'open' ? '(import "vm" "open" (func $open_shared (param i32) (result i32)))' : '');
}
assert.ok(caller.trimEnd().endsWith(')'));
caller = caller.trimEnd().slice(0, -1) + cell + `
(global $env (mut i32) (i32.const 0))
(func $open (param $method i32) (global.set $env (call $open_shared (local.get $method))))
(func $get (param $slot i32) (result i64)
  (i64.shr_s (i64.load offset=32 (call $vm_cell (global.get $env) (local.get $slot))) (i64.const 3)))
(func $put (param $slot i32) (param $value i64)
  (i64.store offset=32 (call $vm_cell (global.get $env) (local.get $slot))
    (i64.or (i64.shl (local.get $value) (i64.const 3)) (i64.const 1))))
)`;

const sectionName = Buffer.from('chiburu.capture.layout.v1');
const identity = createHash('sha256').update(fs.readFileSync(file('plan.json'))).digest();
const limits = Buffer.alloc(8);
limits.writeUInt32LE(pages);
limits.writeUInt32LE(maximum, 4);
for (const [name, wat] of [['shared-caller', caller], ['shared-vm', vm]]) {
  const source = file(name + '.wat'), binary = file(name + '.wasm');
  fs.writeFileSync(source, wat);
  execFileSync(process.env.WAT2WASM ?? 'wat2wasm', [source, '-o', binary], {stdio: 'inherit'});
  const payload = [Buffer.from([sectionName.length]), sectionName, identity];
  if (name === 'shared-vm') payload.push(limits);
  const data = Buffer.concat(payload);
  // The fixed section and its name both have a single-byte LEB128 length.
  assert.ok(sectionName.length < 128 && data.length < 128);
  fs.appendFileSync(binary, Buffer.concat([Buffer.from([0, data.length]), data]));
}
fs.writeFileSync(file('layout.json'), JSON.stringify({aot_pages: 1, vm_pages: pages, max_pages: maximum,
  first_data: first, heap_start: heap, segments: segments.length}));
