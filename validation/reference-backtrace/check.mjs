import assert from "node:assert/strict";
import fs from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";

const root = path.resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(path.join(root, "app.mjs")));
const bytes = await fs.readFile(path.join(root, "app.wasm"));
const app = await instantiate(bytes, {services: {stdio: {
  read: () => ({ok: new Uint8Array()}), write: bytes => ({ok: bytes.length}),
}}});
const responses = await Promise.all([app.call({}), app.call({})]);
for (const result of responses) {
  assert.equal(result.status, 200);
  const lines = new TextDecoder().decode(result.body).split("\n");
  assert.equal(lines[0], "trace message");
  assert.match(lines[1], /app\.rb:3:in 'missing'$/);
  assert.match(lines[2], /app\.rb:7:in 'inner'$/);
  assert.match(lines[3], /app\.rb:14:in 'call'$/);
}
assert.deepEqual(responses[0], responses[1]);
console.log(JSON.stringify({requests: responses.length, originalBacktraceAfterReraise: true}));
