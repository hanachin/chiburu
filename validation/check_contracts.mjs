import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const file = name => fileURLToPath(new URL(name, import.meta.url));
if (process.argv.length !== 3) throw Error('Usage: check_contracts.mjs ADAPTER');
const lines = text => text.trimEnd().split('\n');
const parse = line => JSON.parse(line, (_key, value, context) =>
  typeof value === 'number' && !Number.isSafeInteger(value) && /^-?\d+$/.test(context.source)
    ? BigInt(context.source) : value);
const read = name => readFileSync(file('fixtures/' + name), 'utf8');
const payload = read('contracts.jsonl');
const inputs = new Map();
const ruby = [];
for (const line of lines(payload)) {
  const row = parse(line);
  assert.ok(!inputs.has(row.id), row.id);
  inputs.set(row.id, {...row, digest:createHash('sha256').update(line).digest('hex')});
  const x = row.input;
  if (row.family === 'arguments' ||
      (row.family === 'block_completion' && x.creator === 'BLOCK' && x.op === 'BREAK' && !x.alive && !x.override) ||
      (row.family === 'boundary' && x.op === 'BLKPUSH' && x.variant === 0)) ruby.push(row);
}
function run(binary, args, input) {
  const proc = spawnSync(binary, args, {encoding:'utf8', input, maxBuffer:16 * 1024 * 1024});
  if (proc.error) throw proc.error;
  assert.equal(proc.status, 0, proc.stderr);
  return proc.stdout;
}
const wanted = new Map();
for (const item of lines(read('native-contracts.jsonl')).map(parse)) {
  assert.equal(item.input_sha256, inputs.get(item.id)?.digest, item.id);
  assert.ok(!wanted.has(item.id), item.id);
  wanted.set(item.id, item.observation);
}
const live = JSON.parse(run(process.env.RUBY || 'ruby', [file('ruby_contracts.rb')], JSON.stringify(ruby)));
assert.deepEqual(Object.keys(live).sort(), ruby.map(row => row.id).sort());
for (const [id, observation] of Object.entries(live)) {
  assert.ok(!wanted.has(id), id);
  wanted.set(id, observation);
}
assert.equal(inputs.size, wanted.size);
const output = run(resolve(process.argv[2]), [file('../validation/fixtures/compiler/app-365.json')], payload);
const observed = new Set();
function normalize(row, observation) {
  if (row.family !== 'closure' || !observation.restored) return observation;
  const loops = observation.loops;
  assert.equal(loops.length, 2);
  assert.ok(loops.every(n => Number.isSafeInteger(n) && n >= row.input.next_loop));
  assert.notEqual(...loops);
  assert.ok(Number.isSafeInteger(observation.next_loop) && observation.next_loop > Math.max(...loops));
  return {...observation, loops:[0,1], next_loop:2};
}
for (const result of lines(output).map(parse)) {
  const input = inputs.get(result.id);
  assert.ok(input && !observed.has(input.id), result.id);
  assert.equal(result.input_sha256, input.digest, input.id);
  assert.equal(result.version, input.version, input.id);
  assert.deepEqual(normalize(input, result.observation), normalize(input, wanted.get(input.id)), input.id);
  observed.add(input.id);
}
assert.equal(observed.size, wanted.size);
console.log(JSON.stringify({passed:observed.size, ruby:ruby.length, native:observed.size-ruby.length}));
