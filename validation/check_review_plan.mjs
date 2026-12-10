// Check current review-plan encoding, independent expansion and validation.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const compiler = process.argv[2] ?? process.env.CHIBURU_ANALYSIS;
if (!compiler) throw Error('usage: check_review_plan.mjs COMPILER');
const fixtures = JSON.parse(fs.readFileSync(new URL('./fixtures/review-plans.json', import.meta.url)));
const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'chiburu-review-'));
const source = path.join(directory, 'source.json');
const target = path.join(directory, 'target.json');
let checks = 0;

function run(operation, input, status = 0) {
  fs.writeFileSync(source, JSON.stringify(input));
  fs.rmSync(target, {force: true});
  const result = spawnSync(compiler, [operation, source, target], {encoding: 'utf8'});
  if (result.error) throw result.error;
  assert.equal(result.status, status, result.stderr);
  if (status === 0) return JSON.parse(fs.readFileSync(target));
  assert.ok(!fs.existsSync(target));
}

// Expand independently of the Rust decoder.
function expand(packed) {
  if (!packed.review_encoding) return packed;
  assert.equal(packed.review_encoding, 'chiburu-review-step-sequences-v1');
  const {review_encoding, review_sequences, review_instructions, ...plan} = packed;
  const sequences = [[]];
  for (const [parent, index] of review_sequences) {
    assert.ok(Number.isInteger(parent) && parent >= -1 && parent + 1 < sequences.length);
    assert.ok(Number.isInteger(index) && index >= 0 && index < review_instructions.length);
    sequences.push([...sequences[parent + 1], review_instructions[index]]);
  }
  for (const row of [plan, ...plan.blocks]) {
    if (!Object.hasOwn(row, 'steps')) continue;
    assert.deepEqual(Object.keys(row.steps), ['sequence']);
    const index = row.steps.sequence;
    assert.ok(Number.isInteger(index) && index >= -1 && index + 1 < sequences.length);
    row.steps = sequences[index + 1];
  }
  return plan;
}

try {
  for (const plain of fixtures) {
    const packed = run('--review-pack', plain);
    assert.deepEqual(expand(structuredClone(packed)), plain);
    assert.deepEqual(run('--review-expand', packed), plain);
    checks += 2;
  }
  const plain = fixtures[0];
  const shared = run('--review-pack', plain);
  assert.deepEqual(run('--review-expand', {plan: shared, ir: {}}), plain);
  const tree = {review_encoding: null, tree: {}};
  assert.deepEqual(run('--review-expand', tree), tree);
  assert.deepEqual(plain.blocks.map(row => row.steps.length), [0, 2, 1, 2]);
  checks += 2;
  for (const edge of [[0, 0], [-2, 0], [-1, 100], [true, 0], [-1, true], [0], 'edge']) {
    const bad = structuredClone(shared);
    bad.review_sequences[0] = edge;
    run('--review-expand', bad, 2);
    checks++;
  }
  for (const steps of [{sequence: 1000}, {sequence: true}, {sequence: -2}, {sequence: 0, extra: 1}, null]) {
    const bad = structuredClone(shared);
    bad.blocks[0].steps = steps;
    run('--review-expand', bad, 2);
    checks++;
  }
  run('--review-expand', {review_encoding: 'future'}, 2);
  checks++;
  const sparsePlain = structuredClone(plain);
  const sparseShared = structuredClone(shared);
  delete sparsePlain.blocks[0].steps;
  delete sparseShared.blocks[0].steps;
  assert.deepEqual(run('--review-expand', sparseShared), sparsePlain);
  assert.deepEqual(expand(run('--review-pack', sparsePlain)), sparsePlain);
  const invalidBlock = structuredClone(sparseShared);
  invalidBlock.blocks[0] = null;
  run('--review-expand', invalidBlock, 2);
  console.log(JSON.stringify({passed: true, cases: checks + 3, fixtures: fixtures.length}));
} finally {
  fs.rmSync(directory, {recursive: true, force: true});
}
