import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {measureWasm} from "../../compiler/ruby/build/wasm_measure.mjs";
import {observeInstances} from "../observe_instances.mjs";

const release = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const bytes = await readFile(join(release, "app.wasm"));
const info = measureWasm(bytes);
const manifest = JSON.parse(await readFile(join(release, "release.json")));
assert.equal(manifest.request_storage, "wasm-gc");
assert.deepEqual(manifest.mutable_globals, []);
assert.ok(manifest.request_fields.includes("heap"));
assert.deepEqual(info.memories, []);
assert.ok(!info.sections.some(s => s.id === 6 || s.id === 8), "global or start section");
assert.ok(info.imports.every(i => (i.kind === "function" || i.module === "wasm:js/string-constants")
  && !["chiburu:text/v2", "chiburu:field/v1"].includes(i.module)));
const direct = info.exports.some(e => e.name === "set_text");
assert.ok(info.exports.every(e => e.kind === "function"));
const module = await WebAssembly.compile(bytes, stringOptions);
let count = 0;
let wasm, returnedBytes = 0, decodes = 0, writes = 0;
const stop = observeInstances({
  imports(imports) {
    if (direct) {
      const bridge = imports["chiburu:bridge/v1"];
      const decode = bridge["decode-ref"], write = bridge.write;
      bridge["decode-ref"] = (...args) => { decodes++; return decode(...args); };
      bridge.write = (...args) => { writes++; return write(...args); };
    }
    const frame = imports["chiburu:frame/v1"];
    for (const [name, width] of [["setInt32", 4], ["setUint8", 1]]) {
      const store = frame[name];
      frame[name] = (...args) => {
        returnedBytes += width;
        return store(...args);
      };
    }
  },
  instance(instance) {
    count++;
    wasm = instance.exports;
  },
});
const url = "https://blog.example/api/articles";
const decoder = new TextDecoder();
const article = i => ({slug: "post-" + i, title: "沖縄 " + i, body: "🍓".repeat(1997) + "/" + i});
const send = (app, row) => app.fetch(new Request(url, {method: "POST"}), {
  fields: {PATH_INFO: "/api/articles"}, body: Buffer.from(JSON.stringify(row)),
});

try {
  // Every facade has a different D1 binding. All 24 activations must
  // reach the suspension point before any is permitted to finish.
  const requests = [];
  for (let i = 0; i < 24; i++) {
    const row = article(i);
    const gate = Promise.withResolvers();
    const entered = Promise.withResolvers();
    const DB = {prepare(sql) {
      assert.match(sql, /^INSERT INTO posts/);
      return {bind(...values) {
        assert.deepEqual(values, [row.slug, row.title, row.body]);
        return {run() { entered.resolve(); return gate.promise; }};
      }};
    }};
    const app = await instantiate(module, {databases: {DB}});
    const result = send(app, row);
    await Promise.race([entered.promise, result.then(() => assert.fail("did not reach D1"))]);
    requests.push({row, gate, result, i});
  }
  assert.equal(count, 1);
  // Exercise unaligned word and tail transfers using the actual exported
  // GC ABI while all service calls are suspended.
  const left = wasm.new_request({});
  const right = wasm.new_request({});
  const base = wasm.alloc_input(32, left);
  assert.equal(wasm.alloc_input(32, right), base);
  if (direct) {
    wasm.set_text(base + 1, "猫", 3, 1, left);
    wasm.set_text(base + 2, "abc", 3, 3, left);
    assert.equal(wasm.get_text(base + 1, left), "猫");
    assert.equal(wasm.get_text(base + 2, left), "abc");
    assert.throws(() => wasm.get_text(base + 1, right), WebAssembly.RuntimeError);
    assert.throws(() => wasm.set_text(67108864, "x", 1, 1, right), WebAssembly.RuntimeError);
    wasm.set_text(base + 1, "犬", 3, 1, right);
    assert.equal(wasm.get_text(base + 1, left), "猫");
    assert.equal(wasm.get_text(base + 1, right), "犬");
    // Growing one packed arena must preserve existing references and leave
    // the other request's index at its original size.
    const far = wasm.alloc_input(400000, left) + 399996;
    wasm.set_text(far, "🍓", 4, 1, left);
    assert.equal(wasm.get_text(far, left), "🍓");
    assert.equal(wasm.get_text(base + 1, left), "猫");
    assert.equal(wasm.get_text(base + 2, left), "abc");
    assert.throws(() => wasm.set_text(far, "x", 1, 1, right), WebAssembly.RuntimeError);
  }
  for (let n = 1; n <= 9; n++) {
    const text = Uint8Array.from({length: n}, (_, i) => 255 - i);
    wasm.write_frame(new DataView(text.buffer), base + 1, n, left);
    const out = new Uint8Array(n);
    wasm.read_frame(new DataView(out.buffer), base + 1, n, right);
    assert.deepEqual(out, new Uint8Array(n));
    wasm.read_frame(new DataView(out.buffer), base + 1, n, left);
    assert.deepEqual(out, text);
  }
  const buf = new DataView(new ArrayBuffer(4));
  assert.throws(() => wasm.write_frame(buf, 67108863, 4, right), WebAssembly.RuntimeError);
  assert.throws(() => wasm.read_frame(buf, -1, 4, right), WebAssembly.RuntimeError);
  // An overflowing address + length must trap before even the first word.
  buf.setInt32(0, -1);
  assert.throws(() => wasm.write_frame(buf, base, -1, right), WebAssembly.RuntimeError);
  wasm.read_frame(buf, base, 4, right);
  assert.equal(buf.getInt32(0), 0);
  // An exceptional entry must not disable this instance or resume a peer.
  const invalid = await instantiate(module, {databases: {DB: {}}});
  // One PATH_INFO field with a reference marker and no typed field.
  const forged = Buffer.concat([Buffer.from([1,0,0,0,9,0,0,0]), Buffer.from("PATH_INFO"),
    Buffer.from([3,0,0,0xc0,0,0,0,0])]);
  await assert.rejects(invalid.callBytes(forged), /Guest exception/);
  await assert.rejects(invalid.callBytes(Uint8Array.of(255)), /Guest exception/);
  await assert.rejects(invalid.callBytes(new Uint8Array(1048577)), /input limit/);
  for (const {row, gate, result, i} of requests.reverse()) {
    const conflict = i % 3 === 0;
    gate.resolve({success: true, results: [], meta: {changes: conflict ? 0 : 1, last_row_id: i + 1}});
    const response = await result;
    assert.equal(response.status, conflict ? 409 : 201);
    assert.equal(response.headers.get("location"), conflict ? null : "/api/articles/" + row.slug);
    assert.deepEqual(await response.json(), conflict ? {error: "slug_already_exists"} : row);
  }

  // Each post contains almost 8 KB of text. A copied request body,
  // reserved JSON or D1 payload, or response would exceed this budget.
  if (direct) {
    assert.ok(info.imports.some(i => i.module === "wasm:js-string"));
    assert.ok(returnedBytes < 24 * 1024, "copied large text spans back from Wasm");
  }

  // Reenter the same module before the outer service returns. A large
  // result grows one arena while other invocations retain their frames.
  const run = async (i, rows, nested) => {
    const DB = {prepare() { return {async run() {
      if (nested) await nested();
      await new Promise(resolve => setImmediate(resolve));
      return {success: true, results: rows, meta: {changes: 0, last_row_id: i + 1}};
    }}; }};
    const app = await instantiate(module, {databases: {DB}});
    const response = await app.fetch(new Request(url));
    assert.equal(response.status, 200);
    assert.deepEqual(JSON.parse(decoder.decode(await response.arrayBuffer())), rows);
  };
  if (direct) {
    const list = async rows => {
      writes = decodes = 0;
      await run(0, rows);
      return [writes, decodes];
    };
    // A repeated column name should neither require an individual write
    // for Hash nor be sent back through a separate decoder for JSON.
    const one = await list([{slug: "a", title: "b"}]);
    const many = await list(Array.from({length: 32}, (_, i) => ({
      slug: "post-" + i,
      title: ["", "a".repeat(16), "b".repeat(17), "沖縄🍓", "\0\n", "\uFEFF"][i % 6],
    })));
    assert.deepEqual(many, one);
  }
  await Promise.all(Array.from({length: 8}, (_, i) =>
    run(i, [{slug: "outer-" + i, title: "x".repeat(i ? i : 150000)}],
      () => run(10 + i, [{slug: "inner-" + i, title: "別の値"}]))));
  assert.equal(count, 1);
  console.log("One instance: 24 suspended posts, reverse completion, failed entries, nested calls and growth passed");
} finally {
  stop();
}
