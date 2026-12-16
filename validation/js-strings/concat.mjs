import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {readFileSync} from 'node:fs';
import {fileURLToPath, pathToFileURL} from 'node:url';
import {join, resolve} from 'node:path';

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, 'app.mjs')));
const app = await instantiate(readFileSync(join(release, 'app.wasm')));
const source = fileURLToPath(new URL('./concat.rb', import.meta.url));
const oracle = String.raw`
require "json"
module Chiburu
  def self.run(app); @app = app; end
  def self.app; @app; end
end
load ARGV.fetch(0)
# Include the two individually broken halves of a valid three-byte character.
values = ["", "a", "\xff", "あ", "\xe3", "\x81\x82", "\x80", "\x00"]
tags = %w[UTF-8 US-ASCII ASCII-8BIT]
puts JSON.generate(values.product(values, tags, tags).map do |x, y, a, b|
  status, _, chunks = Chiburu.app.call("LEFT" => x, "RIGHT" => y,
                                       "LEFT_ENCODING" => a, "RIGHT_ENCODING" => b)
  [x.unpack1("H*"), y.unpack1("H*"), a, b, status, chunks.join.unpack1("H*")]
end)
`;
const cases = JSON.parse(execFileSync(process.env.RUBY || 'ruby', ['-e', oracle, source]));
function input(hex, useText) {
  const bytes = Buffer.from(hex, 'hex');
  const text = bytes.toString();
  return useText && bytes.equals(Buffer.from(text)) ? text : bytes;
}
for (const useText of [false, true]) {
  for (const [x, y, a, b, status, hex] of cases) {
    const reply = await app.call({
      LEFT: input(x, useText), RIGHT: input(y, useText), LEFT_ENCODING: a, RIGHT_ENCODING: b,
    });
    assert.deepEqual([reply.status, Buffer.from(reply.body).toString('hex')],
      [status, hex], `${a}(${x}) + ${b}(${y}), text=${useText}`);
  }
}
console.log(`${cases.length} concatenation pairs matched CRuby with text and byte inputs`);
