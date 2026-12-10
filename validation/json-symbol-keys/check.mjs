import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {resolve, join} from "node:path";
import {pathToFileURL} from "node:url";

const path = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(path, "app.mjs")));
const module = await WebAssembly.compile(await readFile(join(path, "app.wasm")));
const app = await instantiate(module);
const decoder = new TextDecoder();

const fields = {REQUEST_METHOD: "GET"};
const object = {id: "id", items: [{"名前": "沖縄"}], "": true};
const input = JSON.stringify(object);
const request = (path, text) => app.call({...fields, PATH_INFO: path, QUERY_STRING: text});

const symbols = await request("/symbols", input);
assert.equal(symbols.status, 200);
assert.deepEqual(JSON.parse(decoder.decode(symbols.body)), {
  symbol: true, same: true, name: "id", lookup: "id", dynamic_lookup: "id",
  missing_string: true, nested: "沖縄", empty: true, roundtrip: object,
});
const strings = await request("/strings", input);
assert.equal(strings.status, 200);
assert.deepEqual(JSON.parse(decoder.decode(strings.body)), {
  string: true, missing_symbol: true, roundtrip: object,
});
const unknownKey = "runtime-only";
const unknown = await request("/symbols", JSON.stringify({[unknownKey]: "value"}));
assert.equal(unknown.status, 200);
assert.deepEqual(JSON.parse(decoder.decode(unknown.body)), {
  symbol: true, same: false, name: unknownKey, lookup: null, dynamic_lookup: "value",
  missing_string: true, nested: null, empty: null, roundtrip: {[unknownKey]: "value"},
});
for (const path of ["/strings", "/symbols"]) {
  const array = await request(path, "[null,1,{\"x\":false}]");
  assert.equal(array.status, 200);
  assert.deepEqual(JSON.parse(decoder.decode(array.body)), [null, 1, {x: false}]);
  assert.equal((await request(path, "{")).status, 400);
}
console.log("JSON String and Symbol key checks passed");
