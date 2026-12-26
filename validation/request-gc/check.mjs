import {bindText} from "../../build/request_text.mjs";
import {decode} from "../../compiler/ruby/host/codec.mjs";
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
assert.deepEqual(manifest.external_operations, ["d1.execute", "stdio.write", "timestamp.local-offset", "timestamp.now"]);
assert.equal(manifest.requires_jspi, true);
assert.ok(manifest.library_operations.includes("json.generate-value"));
assert.deepEqual([...manifest.external_operations, ...manifest.library_operations].sort(), [...manifest.host_operations].sort());
assert.deepEqual(manifest.mutable_globals, []);
assert.ok(manifest.request_fields.includes("heap"));
assert.deepEqual(info.memories, []);
assert.ok(!info.sections.some(s => s.id === 6 || s.id === 8), "global or start section");
assert.ok(info.imports.every(i => (i.kind === "function" || i.module === "wasm:js/string-constants")
  && !["chiburu:text/v2", "chiburu:field/v1", "chiburu:arena/v1"].includes(i.module)));
const direct = info.exports.some(e => e.name === "set_text");
assert.ok(info.exports.every(e => e.kind === "function"));
const module = await WebAssembly.compile(bytes, stringOptions);
let count = 0;
let wasm, bridge, returnedBytes = 0, decodes = 0, writes = 0;
// The application reads D1. Sinatra's production diagnostics also use
// the clock and standard error. Library operations stay outside this ABI.
const active = new Set();
const {promising} = WebAssembly;
WebAssembly.promising = fn => {
  const enter = promising(fn);
  return async (p, n, state, services) => {
    assert.deepEqual(Object.keys(services).sort(), ["d1", "stdio", "timestamp"]);
    assert.ok(!active.has(state));
    active.add(state);
    try { return await enter(p, n, state, services); }
    finally { active.delete(state); }
  };
};
// Observe actual import arguments before JSPI suspends. A small transfer
// alone would not prove that the guest also skipped the allocation.
const frames = new WeakMap();
function recordFrame(name) {
  return (p, n, state) => {
    const observed = frames.get(state) ?? {};
    observed[name] = {p, n, extent: wasm.alloc_input(0, state) - p};
    frames.set(state, observed);
  };
}
let offers = 0, lastOffer, rejectOffer = false, parses = 0, lastParseState;
// Count physical frame stores. A static Regexp source is supplied by
// the linked module, even when multiple requests are suspended.
let regexpBytes = 0;
function measureRegexp() {
  const before = returnedBytes;
  return () => { regexpBytes += returnedBytes - before; };
}
const stop = observeInstances({
  frames: direct && {
    search: measureRegexp,
    test: measureRegexp,
    parse() { parses++; },
    "parse-value"(p, n, state) {
      lastParseState = state;
      recordFrame("parse-value")(p, n, state);
    },
    execute: recordFrame("execute"),
    "generate-value": recordFrame("generate-value"),
  },
  imports(imports) {
    if (direct) {
      bridge = imports["chiburu:bridge/v1"];
      assert.ok(!info.imports.some(i => i.name === "reserve"));
      const {offer, write, "decode-ref": decode} = bridge;
      bridge.offer = (text, n, cursor, state) => {
        if (!active.has(state)) return offer(text, n, cursor, state);
        lastOffer = state;
        offers++;
        const accepted = offer(text, n, cursor, state);
        if (rejectOffer) throw Error("interrupted response");
        return accepted;
      };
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
const fields = {CONTENT_TYPE: "application/json"};
const decoder = new TextDecoder();
const article = i => ({slug: "post-" + i, title: "沖縄 " + i, body: "🍓".repeat(1997) + "/" + i});
const shared = await instantiate(module);

try {
  // Ruby can reject these requests before the adapter locks a stream.
  for (const [path, type, expected] of [
    ["", "application/x-www-form-urlencoded", 415], ["", "text/plain", 415],
    ["/other", "application/json", 405], ["/bad%2Fslug", "application/json", 404],
  ]) {
    const request = new Request(url + path, {method: "POST", headers: {"content-type": type}, body: "too long"});
    assert.equal((await shared.fetch(request, {deferBody: true, bodyLimit: 1})).status, expected);
    assert.equal(request.bodyUsed, false);
    assert.equal(request.body.locked, false);
  }
  // A virtual body still consumes the full logical WIT budget, even on a
  // route that never reads the input. The envelope has two list lengths.
  const env = {
    REQUEST_METHOD: "POST", SCRIPT_NAME: "", PATH_INFO: "/api/articles",
    SERVER_NAME: "blog.example", SERVER_PORT: "443", HTTP_HOST: "blog.example", CONTENT_TYPE: "text/plain",
  };
  const overhead = 8 + Object.entries(env).reduce((sum, [key, value]) =>
    sum + 8 + Buffer.byteLength(key) + Buffer.byteLength(value), 0);
  const max = 1048576 - overhead;
  assert.equal((await shared.call(env, {body: new Uint8Array(max)})).status, 415);
  await assert.rejects(shared.call(env, {body: new Uint8Array(max + 1)}), /WIT frame limit/);
  // All 24 fetches use the same app with different D1 bindings. Hold
  // every call at its suspension point before letting any finish.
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
    const bytes = Buffer.from(JSON.stringify(row));
    const result = i % 2
      ? shared.fetch(new Request(url, {method: "POST", body: bytes}),
          {fields, bindings: {databases: {DB}}, deferBody: true})
      : shared.fetch(new Request(url, {method: "POST"}),
          {fields, bindings: {databases: {DB}}, body: bytes});
    await Promise.race([entered.promise, result.then(() => assert.fail("did not reach D1"))]);
    if (direct) {
      const state = [...active].at(-1);
      const {"parse-value": input, execute} = frames.get(state);
      assert.equal(input.n, 4);
      assert.equal(wasm.get_text(input.p, state), bytes.toString());
      assert.ok(input.extent >= 4 && input.extent < 12);
      // SQL and the list of parameters share one aggregate frame.
      assert.ok(execute.n < 256 && execute.extent >= execute.n && execute.extent < execute.n + 8);
    }
    requests.push({row, gate, result, i, state: [...active].at(-1)});
  }
  assert.equal(count, 1);
  assert.equal(parses, 0, "a known empty query must not cross into JS");
  let customCalls = 0;
  const custom = await instantiate(module, {services: {query: {parse(input) {
    customCalls++;
    assert.equal(input.length, 0);
    return {ok: {pairs: [], invalid: null}};
  }}}});
  assert.equal((await custom.call(env)).status, 415);
  assert.equal((await shared.call(env)).status, 415);
  assert.equal(customCalls, 1);
  if (direct) assert.equal(parses, 1);
  assert.equal(active.size, requests.length);
  // Exercise unaligned word and tail transfers using the actual exported
  // GC ABI while all service calls are suspended.
  const left = wasm.new_ruby_state();
  const right = wasm.new_ruby_state();
  assert.notEqual(left, right);
  const base = wasm.alloc_input(32, left);
  assert.equal(wasm.alloc_input(32, right), base);
  if (direct) {
    // Exercise the actual String runtime without a Rack or service binding.
    // Both states have identical byte offsets while the 24 POSTs are pending.
    assert.equal(bridge.measure("A猫🍓"), 8);
    bridge.write("A猫🍓", base + 16, 8, left);
    bridge.write("B犬🍑", base + 16, 8, right);
    assert.equal(bridge["decode-ref"](base + 16, 8, left), "A猫🍓");
    assert.equal(bridge["decode-ref"](base + 16, 8, right), "B犬🍑");
    assert.equal(bridge["decode-ref"](base + 16, 7, left), null);
    assert.throws(() => bridge.write("猫", base + 16, 1, left), /guest text size/);
    wasm.set_text(base + 1, "猫", 3, 1, left);
    wasm.set_text(base + 2, "abc", 3, 3, left);
    assert.equal(wasm.get_text(base + 1, left), "猫");
    assert.equal(wasm.get_text(base + 2, left), "abc");
    assert.throws(() => wasm.get_text(base + 1, right), WebAssembly.RuntimeError);
    assert.throws(() => wasm.set_text(67108864, "x", 1, 1, right), WebAssembly.RuntimeError);
    wasm.set_text(base + 1, "犬", 3, 1, right);
    assert.equal(wasm.get_text(base + 1, left), "猫");
    assert.equal(wasm.get_text(base + 1, right), "犬");
    // An unaligned option and a borrowed binary field precede an inline
    // string, a flag and a final reference. All count against one budget.
    const string = {kind: "string"};
    const type = {kind: "list", args: [{kind: "record", fields: {
      key: {kind: "option", args: [string]}, data: {kind: "list", args: [{kind: "u8"}]},
      label: string, active: {kind: "bool"}, value: string,
    }}]};
    const packed = Uint8Array.of(1,0,0,0, 1, 3,0,0,128, 2,0,0,128, 1,0,0,0,98, 1, 0,0,0,0);
    const field = bindText(wasm, left);
    const binary = Uint8Array.of(255, 0);
    const limit = 1048576 - packed.length - 3 - binary.length;
    wasm.set_text(base + 5, "猫", 3, 1, left);
    function readPacked(length, at = 9) {
      wasm.set_text(base + 19, "x".repeat(length), length, length, left);
      new DataView(packed.buffer).setUint32(19, 0x80000000 + length, true);
      field.borrow(base + at, binary);
      return decode(type, packed, field.fields(base, packed.length));
    }
    const [exact] = readPacked(limit);
    assert.deepEqual(exact, {key: "猫", data: binary, label: "b", active: true, value: "x".repeat(limit)});
    exact.data.fill(42);
    assert.deepEqual(binary, Uint8Array.of(255, 0));
    assert.throws(() => readPacked(limit + 1), /WIT field bounds/);
    assert.throws(() => readPacked(0, 8), /WIT body span/);
    assert.throws(() => decode(type, packed, field.fields(base, packed.length)), /WIT body span/);

    // Linked byte lists consume the same logical budget as inline bytes.
    // A provider may mutate its copy, never the module's constant pool.
    const bytesType = {kind: "list", args: [{kind: "u8"}]};
    const literal = Uint8Array.of(0, 0, 0, 192);
    const source = new TextEncoder().encode("猫");
    const readLiteral = (length = 4) =>
      decode(bytesType, literal, bindText(wasm, left, [source]).fields(base, length));
    readLiteral().fill(0);
    assert.deepEqual(readLiteral(), new TextEncoder().encode("猫"));
    assert.throws(() => readLiteral(1048574), /WIT field bounds/);
    assert.throws(() => decode(bytesType, literal, field.fields(base, 4)), /WIT byte literal/);
    literal[0] = 1;
    assert.throws(() => readLiteral(), /WIT byte literal/);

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
    assert.ok(offers > 0);
    for (const {state} of requests) {
      const tree = frames.get(state)["generate-value"];
      assert.ok(tree.n < 128 && tree.extent >= tree.n && tree.extent < tree.n + 8);
    }
    assert.equal(active.size, 0);
    assert.equal(bridge.offer("late", 4, 0, lastOffer), 0);
    assert.ok(returnedBytes - regexpBytes < requests.length * 1024,
      `copied large text spans back from Wasm (${returnedBytes - regexpBytes} bytes)`);
    assert.ok(regexpBytes < requests.length * 512,
      `excessive Regexp request transfers (${regexpBytes} bytes)`);
  }

  // JSON whitespace varies the wire length without changing the Ruby
  // values. The same four-byte field covers short and long references.
  {
    const row = {slug: "boundary", title: "猫", body: "🍓"};
    const json = Buffer.from(JSON.stringify(row));
    const DB = {prepare() { return {bind(...args) {
      assert.deepEqual(args, [row.slug, row.title, row.body]);
      return {async run() { return {success: true, results: [], meta: {changes: 1, last_row_id: 1}}; }};
    }}; }};
    const positions = new Set();
    for (const deferBody of [false, true]) for (const n of [64, 65, 255, 256, 257, 32768, 32769]) {
      const body = Buffer.concat([json, Buffer.alloc(n - json.length, 32)]);
      const response = await shared.fetch(new Request(url, {method: "POST", body}), {
        fields, bindings: {databases: {DB}}, deferBody, bodyLimit: 32768,
      });
      assert.equal(response.status, n > 32768 ? 413 : 201);
      if (response.ok) {
        assert.deepEqual(await response.json(), row);
        if (direct) positions.add(wasm.alloc_input(0, lastParseState));
      }
    }
    if (direct) assert.equal(positions.size, 1, "unread JSON whitespace occupied the RubyState arena");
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
    const response = await app.fetch(new Request(url), {fields});
    assert.equal(response.status, 200);
    const actual = JSON.parse(decoder.decode(await response.arrayBuffer()));
    assert.deepEqual(actual, rows);
    assert.deepEqual(actual.map(Object.keys), rows.map(Object.keys));
  };
  // Only consecutive rows with identical names, order and types share a
  // column layout. Every returned object must retain its own values.
  const key = "繰り返す長いキー".repeat(4);
  await run(0, [
    {slug: "a", title: "one"}, {slug: "b", title: "two"},
    {title: "three", slug: "c"}, {title: "four", slug: "d"},
    {title: null}, {title: null}, {}, {},
    {[key]: 1, test: false}, {[key]: 2, test: false},
    {[key]: "abc", test: true}, {[key]: "🍓", test: true},
  ]);
  if (direct) {
    // Even a trap after accepting a string must detach the HTTP response.
    rejectOffer = true;
    await assert.rejects(run(0, [{slug: "one", title: "失敗"}]), /interrupted response/);
    rejectOffer = false;
    assert.equal(bridge.offer("late", 4, 0, lastOffer), 0);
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
  WebAssembly.promising = promising;
  stop();
}
