import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFile} from "node:fs/promises";
import {resolve} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const manifest = JSON.parse(await readFile(resolve(release, "../compiled/manifest.json"), "utf8"));
assert.ok(manifest.joined_source_returns >= 4, "Each request-local escape call should share its continuation");
const producers = manifest.native_recursive_functions.filter(fn => fn.entry === "EscapeJoin#escape_text");
assert.equal(producers.length, 1, "Calls on the saved receiver should share one function");
assert.ok(producers[0].source_string_producer && producers[0].stable);

const keys = ["HTTP_X_FIRST", "HTTP_X_SECOND", "HTTP_X_THIRD", "HTTP_X_FOURTH"];
const values = ["沖縄<&🍓", '"second"', "", "fourth >"];
const requests = Array.from({length: 16}, (_, mask) => Object.fromEntries(
  keys.flatMap((key, i) => mask & (1 << i) ? [[key, values[i]]] : []),
));
const oracle = `
  require "json"
  module Chiburu
    def self.run(app); @app = app; end
    def self.app; @app; end
  end
  load ARGV.fetch(0)
  puts JSON.generate(JSON.parse(STDIN.read).map do |env|
    status, headers, chunks = Chiburu.app.call(env)
    {status: status, headers: headers, body: chunks.join.bytes}
  end)
`;
const source = fileURLToPath(new URL("./app.rb", import.meta.url));
const expected = JSON.parse(execFileSync(process.env.RUBY || "ruby", ["-e", oracle, source], {
  input: JSON.stringify(requests),
}));
const {instantiate} = await import(pathToFileURL(resolve(release, "app.mjs")));
const app = await instantiate(await readFile(resolve(release, "app.wasm")));
for (const [index, env] of requests.entries()) {
  const {status, headers, body} = await app.call(env);
  assert.deepEqual({status, headers, body: [...body]}, expected[index], "input mask " + index);
}
console.log(requests.length + " responses with joined string returns matched CRuby");
