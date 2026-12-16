import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(release, "app.wasm")), stringOptions);
const cases = JSON.parse(await readFile(process.argv[3], "utf8"));
for (const [hex, encoding, status, body] of cases) {
  const app = await instantiate(wasm);
  const bytes = Buffer.from(hex, "hex");
  const path = encoding === "text" ? bytes.toString("utf8") : bytes;
  const result = await app.call({PATH_INFO: path, HTTP_X_ENCODING: encoding});
  assert.deepEqual([result.status, Buffer.from(result.body).toString("hex")], [status, body], hex);
}
console.log(`${cases.length} Regexp affix captures matched CRuby`);
