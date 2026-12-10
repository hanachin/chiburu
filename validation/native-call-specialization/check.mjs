import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const app = await instantiate(await readFile(join(release, "app.wasm")));

for (const [method, header, stripped] of [
  ["GET", "", false],
  ["POST", "", true],
  ["PUT", "yes", true],
  ["PUT", "no", false],
]) {
  const response = await app.fetch(new Request("https://test.example/value", {
    method, headers: {"x-strip": header},
  }));
  assert.equal(response.status, 200);
  assert.equal(await response.text(), "/value");
  assert.deepEqual(Object.fromEntries(response.headers), {
    "content-type": "text/plain",
    "x-after": "done",
    "x-alias": "same",
    "x-branch": stripped ? "strip" : "keep",
    ...(stripped ? {} : {"x-present": "yes"}),
  });
}
