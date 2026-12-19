import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const dir = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const app = await instantiate(await readFile(join(dir, "app.wasm")));
for (const [input, expected] of [
  ["title:沖縄|Ref:foo\nTITLE:a", "沖縄 / a/foo/updated"],
  ["title:1|title:2|title:3|title:4|title:5", "-/-/updated"],
  ["title:Hello|unknown:v", "-/-/updated"],
  ["title:x|Title:y", "x / y/-/updated"],
  ["title:initial", "initial/-/updated"],
  ["title:|ref:", "//updated"],
]) {
  const env = {REQUEST_METHOD: "GET", PATH_INFO: "/", HTTP_X_ROWS: input};
  const response = await app.call(env);
  assert.equal(response.status, 200);
  assert.equal(new TextDecoder().decode(response.body), expected, input);
}
console.log("Projected lists respect custom keys, early returns and in-place input edits");
