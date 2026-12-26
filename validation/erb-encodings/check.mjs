import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {readFile} from 'node:fs/promises';
import {resolve, join} from 'node:path';
import {fileURLToPath, pathToFileURL} from 'node:url';

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, 'app.mjs')));
const app = await instantiate(await readFile(join(release, 'app.wasm')));
const first = ['', 'a', '沖縄🍓', '\uFEFF', 'a\0b'];
const last = ['', 'b', '日本語', 'a\0b', '🍓'];
const pairs = first.flatMap(a => last.map(b => [a, b]));
const rows = ['/plus', '/append', '/erb'].flatMap(mode => pairs.map(([a,b]) => [mode,a,b]));
for (const a of first) {
  for (const b of ['', 'a,b', 'a,沖縄,b', '🍓,沖縄']) rows.push(['/list', a, b]);
}
const oracle = String.raw`
require "erb"
require "json"
class Views
  %w[parts list].each do |name|
    source = File.read(File.join(ARGV.fetch(0), "#{name}.erb"))
    ERB.new(source).def_method(self, "#{name}(left, right)")
  end
end
views = Views.new
rows = JSON.parse(STDIN.read).map do |mode, left, raw|
  right = raw.b
  begin
    out = case mode
          when "/plus" then left + right
          when "/append" then left << right
          when "/list" then views.list(left, right)
          else views.parts(left, right)
          end
    [200, (out.encoding.name.b + "\n" + out.b).unpack1("H*")]
  rescue Encoding::CompatibilityError => error
    [422, (error.message.b + "\n" + left.b).unpack1("H*")]
  end
end
puts JSON.generate(rows)
`;
const fixture = fileURLToPath(new URL('./views/', import.meta.url));
const expected = JSON.parse(execFileSync(process.env.RUBY ?? 'ruby', ['-e', oracle, fixture], {
  input: JSON.stringify(rows),
}));
for (const [i, [mode,a,b]] of rows.entries()) {
  const result = await app.call({PATH_INFO: mode, QUERY_STRING: a, HTTP_X_PART: b});
  assert.deepEqual([result.status, Buffer.from(result.body).toString('hex')], expected[i], JSON.stringify(rows[i]));
}
console.log(`${rows.length} ERB and String concatenation responses matched CRuby`);
