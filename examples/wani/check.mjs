import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";

async function load(directory) {
  const base = pathToFileURL(directory + "/");
  const {instantiate} = await import(new URL("app.mjs", base));
  return instantiate(readFileSync(new URL("app.wasm", base)));
}

const app = await load(process.argv[2]);
const rack = await load(process.argv[3]);
const cases = JSON.parse(readFileSync(0, "utf8"));
const decoder = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});
for (const [input, expected] of cases) {
  assert.equal(app.escape(input), expected);
  const response = await rack.call({PATH_INFO: input});
  assert.equal(response.status, 200);
  assert.equal(decoder.decode(response.body), expected);
}
console.log(`Matched CRuby on ${cases.length} inputs for both entries.`);
