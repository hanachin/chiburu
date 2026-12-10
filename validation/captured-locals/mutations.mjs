// Check refusals when the captured block contains unsupported Ruby bytecode.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import {checkMutations} from '../prepared_mutations.mjs';

const [compiler, source] = process.argv.slice(2);
const method = 'CaptureProbe#once';
const results = {};
function parent(s) {
  return s.ireps.find(row => row.id === s.methods[method]);
}
function instruction(s, op) {
  const child = s.ireps.find(row => row.id === parent(s).children[0]);
  return child.instructions.find(row => row.op === op);
}
checkMutations(source, {
  global_read: s => { instruction(s, 'GETUPVAR').op = 'GETGV'; },
  instance_write: s => { instruction(s, 'SETUPVAR').op = 'SETIV'; },
  nested_capture: s => { instruction(s, 'GETUPVAR').args[2] = 1; },
  ruby_send: s => {
    const {symbols} = parent(s);
    const slot = symbols.indexOf('call');
    assert.ok(slot >= 0);
    symbols[slot] = 'public_send';
  },
  custom_integer: s => { s.methods['Integer#+'] = s.methods[method]; },
  dynamic_branch: s => { instruction(s, 'GETUPVAR').op = 'JMPIF'; },
}, (name, file, out) => {
  const result = spawnSync(compiler, [file, out, method], {encoding: 'utf8'});
  if (result.error) throw result.error;
  assert.ok(Number.isInteger(result.status) && result.status !== 0, name);
  assert.ok(result.stderr.includes('Error:'), result.stderr);
  assert.ok(!fs.existsSync(path.join(out, 'caller.wasm')));
  results[name] = result.stderr.trim();
});
console.log(JSON.stringify(results));
