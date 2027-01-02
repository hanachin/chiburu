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

// Both runtime paths expose only Ruby captures, at byte offsets in the
// original text. A global match may advance across an empty match.
import {createRegexpService} from '../regexp-service.mjs';
import {createPrecompiledRegexpService} from '../regexp-precompiled-service.mjs';
import {precompilePatterns} from '../regexp-precompile.mjs';
import {replaceRegexp, searchRegexpBytes} from '../regexp-replace.mjs';

for (const [pattern, input, replacement, expected, offsets] of [
  ['(a)?(猫)', '🍣a猫猫', '<\\2-\\1>', '🍣<猫-a><猫->', [[8, 11], null, [8, 11]]],
  ['(a)?', '😀a', '[\\1]', '[]😀[a][]', [[5, 5], null]],
  ['(?<name>x)(?<digit>1)?', 'x1x', '<\\k<name>\\k<digit>\\1>', '<x1><x>', [[2, 3], [2, 3], null]],
  ['\\b(猫)\\b', '猫 猫a', '<\\1>', '<猫> 猫a', [[0, 3], [0, 3]]],
  ['(x)', 'a', '\\1', 'a', null],
  ['(x)', 'x', '\\0\\&\\+\\\\\\9', 'xxx\\', [[0, 1], [0, 1]]],
  ['(?>a)(b)', 'ab', '\\1', 'b', [[0, 2], [1, 2]]],
]) {
  const definitions = precompilePatterns({complete: true, patterns: [
    {source_hex: Buffer.from(pattern).toString('hex'), options: 0},
  ]});
  for (const service of [createRegexpService(), createPrecompiledRegexpService(definitions, {replaceRegexp, searchRegexpBytes})]) {
    const actual = service.replace(Buffer.from(pattern), 0n, Buffer.from(input), Buffer.from(replacement));
    assert.deepEqual(actual.ok, {text: expected, 'last-match': offsets?.map(
      pair => pair && {start: BigInt(pair[0]), end: BigInt(pair[1])}) ?? null});
  }
}

{
  const pattern = String.raw`(\S)(.)?`;
  const definitions = precompilePatterns({complete: true, patterns: [
    {source_hex: Buffer.from(pattern).toString("hex"), options: 0},
  ]});
  for (const service of [createRegexpService(), createPrecompiledRegexpService(definitions, {replaceRegexp, searchRegexpBytes})]) {
    assert.deepEqual(service["search-bytes"](Buffer.from(pattern), 0n, Uint8Array.of(0x80, 0xfe, 0x20, 0xff), 2n).ok,
      [{start: 3n, end: 4n}, {start: 3n, end: 4n}, null]);
    const rewrite = (input, first = false) => service["replace-bytes"](Buffer.from(pattern), 0n,
      Uint8Array.from(input), Buffer.from(String.raw`\2\1`), first).ok;
    assert.deepEqual(rewrite([0x80, 0xfe, 0x20, 0xff]), {
      output: Uint8Array.of(0xfe, 0x80, 0x20, 0xff),
      "last-match": [{start: 3n, end: 4n}, {start: 3n, end: 4n}, null],
    });
    assert.deepEqual(rewrite([1, 2, 3, 4], true).output, Uint8Array.of(2, 1, 3, 4));
    assert.deepEqual(rewrite([0x20]), {output: Uint8Array.of(0x20), "last-match": null});
  }
}

// In binary mode every byte above ASCII is a non-word character.
// Test both sides of every possible byte, including invalid UTF-8.
for (const boundary of [String.raw`\b`, String.raw`\B`]) {
  const source = Buffer.from(boundary);
  const definitions = precompilePatterns({complete: true, patterns: [
    {source_hex: source.toString("hex"), options: 0},
  ]});
  for (const service of [createRegexpService(), createPrecompiledRegexpService(definitions, {replaceRegexp, searchRegexpBytes})]) {
    for (let byte = 0; byte <= 255; byte++) {
      const input = Uint8Array.of(97, byte, 95);
      const word = /[A-Za-z0-9_]/.test(String.fromCharCode(byte));
      const match = boundary === String.raw`\b` ? !word : word;
      const actual = service["search-bytes"](source, 0n, input, 1n).ok;
      assert.equal(actual?.[0].start === 1n, match);
      const result = service["replace-bytes"](source, 0n, input, Buffer.from("|"), false).ok;
      const output = [...input];
      if (match) output.splice(1, 1, 124, byte, 124);
      if (boundary === String.raw`\b`) {
        output.unshift(124);
        output.push(124);
      }
      assert.deepEqual(result.output, Uint8Array.from(output));
    }
  }
}

const supplementary = String.raw`(?<name>[\u{10000}-\u{EFFFF}]+)`;
assert.deepEqual(ops.metadata(supplementary, 0)[3], ['name']);
assert.ok(ops.test(supplementary, 16, '猫🍧', 0));
assert.ok(!ops.test(supplementary, 16, '猫', 0));
assert.ok(ops.test('\\u{1F408 1F408}', 16, '🐈🐈', 0));
assert.throws(() => ops.metadata('\\u{D800}', 16));
assert.throws(() => ops.metadata('\\u{110000}', 16));

{
  const service = createRegexpService();
  const replace = (source, flags = 0n) => service["replace-bytes"](
    Buffer.from(source), flags, Uint8Array.of(0x80, 0xff, 0x2a), Buffer.from("r"), false);
  assert.deepEqual(replace("(?=.)[a]|\\*").ok.output, Uint8Array.of(0x80, 0xff, 0x72));
  for (const source of ["猫", "(?i:abc)", "[[:alpha:]]", "\\p{L}", "\\xFF", "\\uE080"])
    assert.throws(() => replace(source), /unsupported binary Regexp pattern/);
  assert.throws(() => replace(".", 1n), /unsupported binary Regexp pattern/);
  assert.throws(() => replace(String.raw`\377`), /unsupported binary Regexp pattern/);
  const same = String.raw`(.)\1`;
  assert.deepEqual(service["search-bytes"](Buffer.from(same), 0n, Uint8Array.of(0x81, 0xff, 0xff), 0n).ok,
    [{start: 1n, end: 3n}, {start: 1n, end: 2n}]);
}
