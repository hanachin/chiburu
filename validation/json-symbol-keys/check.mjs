import {stringOptions} from "../compile_options.mjs";
import {observeInstances} from '../observe_instances.mjs';
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {resolve, join} from "node:path";
import {pathToFileURL} from "node:url";
import {createJSONService} from "../../runtime/host/json/service.mjs";
import {encode} from "../../compiler/ruby/host/codec.mjs";
import {textStorage} from "../../compiler/ruby/host/text-storage.mjs";

const path = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(path, "app.mjs")));
const gc = process.argv.includes("--gc");
const wasm = await readFile(join(path, "app.wasm"));
const module = await WebAssembly.compile(wasm, stringOptions);
const app = await instantiate(module, gc ? {services: {
  get d1() { assert.fail("a JSON-only app read the D1 binding"); },
}} : {});
if (gc) {
  const manifest = JSON.parse(await readFile(join(path, "release.json")));
  assert.deepEqual(manifest.external_operations, []);
  assert.deepEqual(manifest.library_operations, manifest.host_operations);
}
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

// Exercise the bounded JSON tree in both directions. The leaf is never
// inspected as bytes by Ruby, so only the final response needs a write.
const leaf = "\uFEFF沖縄🍓\0".repeat(300);
const payload = JSON.stringify([leaf, "", null, 42, false, true]);
// Rack env values are byte fields and follow TextEncoder's replacement
// semantics. A field name is a WIT string, even on the cached-name path.
assert.deepEqual(JSON.parse(decoder.decode((await request("/strings", '["\ud800"]')).body)), ["\ufffd"]);
await assert.rejects(app.call({...fields, PATH_INFO: "/strings", QUERY_STRING: "[]", "\ud800": ""}), /WIT string/);

// Array header, two references (one empty), null, integer and two booleans.
const packedTreeSize = 5 + 2 * 5 + 1 + 9 + 2;
const writes = [], sizes = [], treeCopies = [], treeSizes = [];
let heap;
const useReferences = !process.argv.includes("--byte-strings");
const restore = observeInstances({
  frames: gc && {"generate-value": (_, n) => treeSizes.push(n)},
  instance: value => { heap = value.exports; },
  imports: imports => {
    if (gc) {
      const bridge = imports["chiburu:bridge/v1"];
      const {write} = bridge;
      bridge.write = (text, p, n, state) => { writes.push(n); return write(text, p, n, state); };
      return;
    }
    // Count copies only while the built-in serializer reads the guest tree.
    // The public Rack result still owns its bytes.
    const json = imports["chiburu:json-values/json@0.1.0"];
    const generate = json["generate-value"];
    json["generate-value"] = (ptr, length) => {
      const slice = Uint8Array.prototype.slice;
      let copied = 0;
      Uint8Array.prototype.slice = function (...args) {
        const result = slice.apply(this, args);
        if (this.buffer === heap.memory.buffer) copied += result.byteLength;
        return result;
      };
      try {
        return generate(ptr, length);
      } finally {
        Uint8Array.prototype.slice = slice;
        treeCopies.push(copied);
      }
    };
    const text = imports?.["chiburu:text/v2"];
    if (text) {
      const size = text.size;
      if (size) text.size = id => {
        const n = size(id);
        sizes.push(n);
        return n;
      };
      const write = text.write;
      text.write = (id, ptr, width) => {
        writes.push(width);
        return write(id, ptr, width);
      };
    }
  },
});
try {
  // A shared instance is already linked for the original module.
  const observed = gc ? await instantiate(wasm) : app;
  const reply = await observed.call({...fields, PATH_INFO: "/strings", QUERY_STRING: Buffer.from(payload)});
  assert.equal(decoder.decode(reply.body), payload);
  if (gc) {
    assert.deepEqual(treeSizes, [4 + packedTreeSize]); // Outer list<u8> length
  } else {
    assert.equal(sizes.includes(Buffer.byteLength(leaf)), useReferences, "JSON string reference");
  }
  assert.ok(!writes.includes(Buffer.byteLength(leaf)), "JSON leaf materialized in Wasm");
  writes.length = 0;
  const response = await observed.fetch(new Request("https://example.org/strings"),
    {fields: {PATH_INFO: "/strings", QUERY_STRING: payload}});
  assert.equal(response.headers.get("content-type"), "application/json");
  assert.equal(await response.text(), payload);
  assert.ok(!writes.includes(Buffer.byteLength(payload)), "fetch materialized the JSON reply in Wasm");
  if (!gc) assert.deepEqual(treeCopies, [0, 0], "built-in JSON generation copied guest bytes");
} finally {
  restore();
}
for (const path of ["/strings", "/symbols"]) {
  for (const bad of ['"\\ud800"', '{"\\udc00":0}', Buffer.from([34, 0xff, 34])]) {
    assert.equal((await request(path, bad)).status, 400);
  }
}

// Early IDs must still resolve to the same strings as the request table grows.
const siblings = Array.from({length: 512}, (_, i) => i % 2 ? "🍓" + i : String(i));
const many = await request("/strings", JSON.stringify(siblings));
assert.equal(many.status, 200);
assert.deepEqual(JSON.parse(decoder.decode(many.body)), siblings);

// An override sees the public list<u8>, never a binding-local string ID.
const json = createJSONService();
const nestedPayload = JSON.stringify([{["長いキー".repeat(20)]: [leaf, true, "", -42]}, {"a": "猫"}, null]);
const canonical = json["parse-value"](nestedPayload).ok;
let generated = 0;
const custom = await instantiate(module, {services: {json: {
  ...json,
  "generate-value"(bytes) {
    generated++;
    assert.deepEqual(bytes, canonical);
    return json["generate-value"](bytes);
  },
}}});
const reply = await custom.call({...fields, PATH_INFO: "/strings", QUERY_STRING: nestedPayload});
assert.equal(generated, 1);
assert.equal(decoder.decode(reply.body), nestedPayload);

// A service may opt into references and still suspend or grow memory.
// Sharing the compiled module with the default service grants no borrow.
{
  let memory, retained;
  const override = async (storage, bytes) => {
    retained = bytes;
    await Promise.resolve();
    if (!gc) memory.grow(0); // Detach the previous buffer without requiring extra pages.
    const generate = json["generate-value"];
    return storage ? generate.withTextStorage(storage, bytes) : generate(bytes);
  };
  const generate = bytes => override(null, bytes);
  generate.withTextStorage = override;
  const api = await instantiate(module, {asyncHost: true, services: {
    json: {...json, "generate-value": generate},
  }});
  const restore = observeInstances({instance: value => { memory = value.exports.memory; }});
  try {
    const result = await api.call({...fields, PATH_INFO: "/strings", QUERY_STRING: payload});
    assert.equal(decoder.decode(result.body), payload);
    assert.equal(retained.byteLength, gc ? packedTreeSize : json["parse-value"](payload).ok.byteLength);
  } finally {
    restore();
  }
}

// Splitting a code point is allowed for a byte response. Quoting the
// same byte must fail before even a custom JSON provider gets control.
const raw = await request("/byte", "🍓");
assert.deepEqual([...raw.body], [0xf0]);
assert.equal(decoder.decode((await request("/quote-byte", "abc")).body), '["a"]');
await assert.rejects(custom.call({...fields, PATH_INFO: "/quote-byte", QUERY_STRING: "🍓"}), /uncaught Guest/);
assert.equal(generated, 1);

// The cached module plan must never capture a handler or text ID from
// a previous binding, including when two calls overlap across suspension.
const tagged = await Promise.all(["左", "🍓"].map(async label => {
  const api = await instantiate(module, {asyncHost: true, services: {json: {
    ...json,
    async "generate-value"(bytes) {
      await Promise.resolve();
      const body = json["generate-value"](bytes).ok;
      return {ok: JSON.stringify([label, JSON.parse(body)])};
    },
  }}});
  return api.call({...fields, PATH_INFO: "/strings", QUERY_STRING: JSON.stringify([label])});
}));
assert.deepEqual(tagged.map(r => JSON.parse(decoder.decode(r.body))), [["左", ["左"]], ["🍓", ["🍓"]]]);
assert.equal(decoder.decode((await request("/strings", payload)).body), payload);
assert.equal(generated, 1);

// The short representation must still charge the canonical UTF-8 width.
const parse = json["parse-value"].withTextStorage;
const storage = textStorage(() => { throw Error("unexpected byte access"); });
for (const value of ["", "ascii", "é", "🍓", "\uFEFF"]) {
  const handle = storage.keep(value);
  const forged = handle ^ 0x40000000;
  assert.equal(handle >>> 30, Number(Buffer.byteLength(value) === value.length));
  assert.equal(storage.imports.size(forged), -1);
  assert.throws(() => storage.lookup(forged), /invalid guest text reference/);
}
const limit = 1048576 - 4 - 5;
const encoded = parse(storage, JSON.stringify("x".repeat(limit))).ok;
assert.equal(encoded.length, 5);
assert.throws(() => parse(storage, JSON.stringify("x".repeat(limit + 1))), /wire limit/);
assert.throws(() => parse(storage, '"\\ud800"'), /WIT string/);
// Quoting changes only ASCII bytes. The measured result must still
// charge multibyte code points and escapes to the WIT string budget.
const generate = json["generate-value"].withTextStorage;
const quote = value => generate(storage, json["parse-value"](JSON.stringify(value)).ok).ok;
const sample = {"🍓": ["\u0000\\\"\r\t\n", "桜\u2028\u2029", "é", true, null, -123]};
const id = storage.keep(quote(sample));
const text = JSON.stringify(sample);
assert.equal(storage.lookup(id).text, text);
assert.equal(storage.imports.size(id), Buffer.byteLength(text));
assert.equal(storage.imports.characters(id), [...text].length);
const boundary = "🍓".repeat((1048576 - 4 - 2 - 10) / 4) + "\n".repeat(5);
const wit = {kind: "string"};
assert.equal(encode(wit, quote(boundary), storage).length, 4);
assert.throws(() => encode(wit, quote(boundary + "x"), storage), /WIT frame limit/);
assert.throws(() => encode(wit, {text: "x", bytes: 1}, storage), /WIT string/);
assert.throws(() => generate(storage, Uint8Array.of(5, 1, 0, 0, 0, 255)), TypeError);
console.log("JSON String, Symbol key and text reference checks passed");
