import assert from 'node:assert/strict';
import {toRegExpDetails, EmulatedRegExp} from 'oniguruma-to-es';
import {parse} from 'oniguruma-parser/parser';
import {createRegexpOperations} from '../regexp-algorithms.mjs';

let parses = 0;
const ops = createRegexpOperations(() => toRegExpDetails, () => ({
  parse(...args) {
    parses++;
    return parse(...args);
  },
}), () => EmulatedRegExp);

const source = '(?<word>foo)';
const fields = ops.metadata(source, 0);
const first = parses;
assert.ok(first > 0);
fields[3].pop();
fields[4].word.push(17);
const again = ops.metadata(source, 0);
assert.equal(parses, first);
assert.deepEqual(again[3], ['word']);
assert.deepEqual(again[4].word, [1]);
assert.equal(ops.metadata(source, 1)[0], 1);
assert.equal(ops.test(source, 1, 'FOO', 0), true);
assert.equal(ops.test(source, 0, 'FOO', 0), false);
assert.equal(ops.metadata('猫', 0)[1], 'UTF_8');
assert.throws(() => ops.metadata('猫', 32));
assert.throws(() => ops.metadata('[', 0));
assert.throws(() => ops.metadata('[', 0));

for (let i = 0; i < 80; ++i) ops.metadata('value' + i, 0);
const afterEviction = parses;
assert.deepEqual(ops.metadata(source, 0)[3], ['word']);
assert.ok(parses > afterEviction);
const long = 'a'.repeat(4097);
ops.metadata(long, 0);
const afterLong = parses;
ops.metadata(long, 0);
assert.ok(parses > afterLong);
console.log('Regexp metadata reuse, result isolation and cache bounds passed');
