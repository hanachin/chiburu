import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const dir = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const app = await instantiate(await readFile(join(dir, "app.wasm")));
for (const [words, expected] of [
  [undefined, "/-/"],
  ["", "//"],
  ["🌊;沖縄,日,x", "🌊|沖縄|日|x//🌊|日"],
  [",,end", "||end/|/|"],
  [" one ;b,two;", "one|b|two|/b/b"],
]) {
  const env = {REQUEST_METHOD: "GET", PATH_INFO: "/"};
  if (words !== undefined) env.HTTP_X_WORDS = words;
  const response = await app.call(env);
  assert.equal(response.status, 200);
  assert.equal(new TextDecoder().decode(response.body), expected + "/" + expected.split("/")[0], words);
}
console.log("Private string loops preserve character counts and prefix boundaries");
