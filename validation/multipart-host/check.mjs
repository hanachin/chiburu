import {observeInstances} from "../observe_instances.mjs";
import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFile} from "node:fs/promises";
import {resolve} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";
import {createMultipartService} from "../../compiler/ruby/host/multipart-service.mjs";

const text = new TextEncoder();
const decode = new TextDecoder();
const service = createMultipartService();
const form = (boundary, pairs) => pairs.map(([name, value]) =>
  "--" + boundary + "\r\nContent-Disposition: form-data; name=\"" + name + "\"\r\n\r\n" + value + "\r\n"
).join("") + "--" + boundary + "--\r\n";
const raw = form("a+b", [["title", "最初"], ["tags[][name]", "Ruby"], ["title", "沖縄"], ["empty", ""]]);
const sampleHeader = "multipart/form-data; boundary=a+b";
const truncatedBody = raw.slice(0, -30);
const tooMany = form("a+b", Array(4096).fill(["a", "x"]));
const errors = [
  ["multipart/form-data; boundary =a+b", raw],
  ["multipart/form-data; boundary", raw],
  ["multipart/form-data; boundary=", raw],
  ['multipart/form-data; boundary=""', raw],
  ['multipart/form-data; boundary="a\u0001b"', raw],
  ["multipart/form-data; boundary=" + "a".repeat(71), raw],
  [sampleHeader, ""],
  [sampleHeader, "x".repeat(16 * 1024 + 1)],
  [sampleHeader, raw.slice(0, -10)],
  [sampleHeader, raw, "-1"],
  [sampleHeader, truncatedBody, "99999"],
  [sampleHeader, raw, "15"],
  [sampleHeader, raw, "10737418241"],
  [sampleHeader, tooMany],
];
const inputs = [
  ["multipart/form-data; boundary=a+b", raw, null],
  ['Multipart/Form-Data; boundary="a\\+b"', raw, null],
  ["multipart/form-data", raw, null],
  ["text/plain", raw, null],
  ["multipart/form-data; boundary=a+b; boundary*=utf8''other", raw, null],
  ["multipart/form-data; boundary=a+b; boundary=a+b", raw, null],
  [sampleHeader, truncatedBody, null],
  ["multipart/form-data; boundary=a+b", raw, "0"],
  ["multipart/form-data; boundary=a+b", raw, "99999"],
  ["multipart/form-data; boundary=a+b", raw, String(text.encode(raw).length)],
  ["multipart/form-data; boundary=a+b", raw + "extra bytes", String(text.encode(raw).length)],
  ["multipart/form-data; boundary=a+b", "--a+b--\r\n", null],
  ["multipart/form-data; boundary=a+b", "preamble\r\n" + raw + "epilogue\r\n", null],
  ["multipart/form-data; boundary=a+b", form("a+b", [["body", "line 1\r\nline 2"]]), null],
  ...errors,
];
const compare = String.raw`
require 'json'
require 'stringio'
require 'rack'
input = JSON.parse(STDIN.read)
puts JSON.generate(input.map do |header, body, length|
  env = {'CONTENT_TYPE'=>header, 'rack.input'=>StringIO.new(body.b)}
  env['CONTENT_LENGTH']=length if length
  begin
    Rack::Multipart.parse_multipart(env, Rack::Multipart::ParamList)
  rescue Rack::Multipart::Error => e
    kind = e.message.start_with?('multipart Content-Length', 'multipart upload exceeds') ? 'size' : 'boundary'
    {kind: kind, message: e.message, consumed: env['rack.input'].pos}
  rescue Rack::Multipart::EmptyContentError
    {kind: 'truncated', message: '', consumed: env['rack.input'].pos}
  rescue EOFError => e
    {kind: 'length', message: e.message, consumed: env['rack.input'].pos}
  rescue Rack::Multipart::MultipartTotalPartLimitError => e
    {kind: 'parts', message: e.message, consumed: env['rack.input'].pos}
  end
end)
`;
async function checkInputs(cases, byteLimit, partLimit) {
  const expected = JSON.parse(execFileSync(process.env.RUBY || "ruby", ["-rbundler/setup", "-e", compare], {
    input: JSON.stringify(cases), encoding: "utf-8",
    env: {...process.env, RACK_MULTIPART_PARSER_BYTESIZE_LIMIT: String(byteLimit),
      RACK_MULTIPART_TOTAL_PART_LIMIT: String(partLimit)},
  }));
  for (const [index, [header, body, length]] of cases.entries()) {
    const actual = await service.parse(text.encode(header), length == null ? null : text.encode(length),
      text.encode(body), 0, BigInt(byteLimit), BigInt(partLimit));
    assert.deepEqual("ok" in actual ? actual.ok.pairs : actual.err, expected[index], `case ${index} ${header}`);
  }
  return expected;
}
const expected = await checkInputs(inputs, 10 * 1024 ** 3, 4096);
await checkInputs([[sampleHeader, raw], [sampleHeader, raw, "99"]], 80, 0);
await checkInputs([[sampleHeader, raw]], 0, 4);
await checkInputs([[sampleHeader, raw, "10737418241"]], 0, 0);
const sampleBody = text.encode(raw);
assert.deepEqual(await service.parse(text.encode(sampleHeader), null, text.encode("skip" + raw), 4), {
  ok: {position: sampleBody.length + 4, pairs: expected[0]},
});
const file = text.encode('--a+b\r\nContent-Disposition: form-data; name="f"; filename="x.txt"\r\n\r\ntext\r\n--a+b--\r\n');
assert.match((await service.parse(text.encode(sampleHeader), null, file, 0)).err.message, /tempfile adapter/);
const invalid = Uint8Array.from([...sampleBody.slice(0, -20), 255, ...sampleBody.slice(-20)]);
assert.equal((await service.parse(text.encode(sampleHeader), null, invalid, 0)).err.kind, "unsupported");
console.log(inputs.length + " multipart requests and 4 configured limits matched CRuby Rack; 3 additional Host checks passed");

if (process.argv[2]) {
  const directory = resolve(process.argv[2]);
  const {instantiate} = await import(pathToFileURL(resolve(directory, "app.mjs")));
  const release = JSON.parse(await readFile(resolve(directory, "release.json"), "utf8"));
  assert.equal(release.execution_backend, "static-aot");
  assert.ok(release.host_operations.includes("multipart.parse"));
  assert.equal(release.requires_jspi, true);
  const wasm = await WebAssembly.compile(await readFile(resolve(directory, "app.wasm")), stringOptions);
  let calls = 0, fills = 0, borrows = 0, written = 0;
  const textWrites = [];
  let exports;
  const stop = observeInstances({instance(instance) { exports = instance.exports; }, imports(imports) {
    const frame = imports["chiburu:frame/v1"];
    for (const [op, width] of [["getInt32", 4], ["getUint8", 1]]) {
      const read = frame[op];
      frame[op] = (...args) => { written += width; return read(...args); };
    }
    const bridge = imports["chiburu:bridge/v1"];
    const write = bridge.write;
    bridge.write = (value, ...args) => { textWrites.push(value); return write(value, ...args); };
    const fill = bridge["materialize-body"], borrow = bridge["borrow-body"];
    bridge["materialize-body"] = (...args) => { fills++; return fill(...args); };
    bridge["borrow-body"] = (target, start, n, state) => {
      borrows++;
      // Large form arguments leave just a marker and the following fields.
      const extent = exports.alloc_input(0, state) - target;
      if (n >= 1024) assert.ok(extent >= 4 && extent < 1024);
      return borrow(target, start, n, state);
    };
  }});
  const app = await instantiate(wasm, {asyncHost: true, services: {multipart: {async parse(...args) {
    calls++;
    return service.parse(...args);
  }}}});
  stop();
  const call = (path, body, header, target = app) => target.call({
    REQUEST_METHOD: "POST", PATH_INFO: path, CONTENT_TYPE: header,
    CONTENT_LENGTH: String(body.length),
  }, {body});
  assert.equal(decode.decode((await call("/ignored", sampleBody, sampleHeader)).body), "ignored");
  assert.equal(calls, 0);
  const response = await call("/form", sampleBody, sampleHeader);
  assert.equal(response.status, 200);
  assert.equal(decode.decode(response.body), "cached|title|最初");
  assert.equal(calls, 1);
  const urlEncoded = await call("/form", text.encode("title=Rack"), "application/x-www-form-urlencoded");
  assert.equal(decode.decode(urlEncoded.body), "cached|title|Rack");
  assert.equal(calls, 1);
  const malformed = await call("/form", sampleBody, sampleHeader + "; boundary=duplicate");
  assert.equal(malformed.status, 400);
  assert.equal(calls, 2);
  const ended = await call("/form", text.encode(truncatedBody), sampleHeader);
  assert.equal(ended.status, 422);
  assert.equal(decode.decode(ended.body), "true|Rack::Multipart::EmptyContentError|");
  assert.equal(calls, 3, "Rack should re-raise the cached form error without parsing again");
  const defaultApp = await instantiate(wasm);
  assert.equal(decode.decode((await call("/form", sampleBody, sampleHeader, defaultApp)).body), "cached|title|最初");
  console.log("Rack form_pairs invoked the Host once for multipart and zero times for other requests");

  // Observe real transfers on this module, including the original Rack
  // parser's trailing-NUL check and reads after a suspended host call.
  const urlType = "application/x-www-form-urlencoded";
  // Form values live in a shared array. Changing an encoding through an
  // alias must preserve proven UTF-8 and must not bless malformed bytes.
  const value = "沖縄🍓".repeat(40);
  const field = "title=" + encodeURIComponent(value);
  textWrites.length = 0;
  assert.equal(decode.decode((await call("/valid", text.encode(field), urlType)).body), "true");
  assert.ok(!textWrites.includes(value), "retagging re-encoded a proven form value");
  assert.equal(decode.decode((await call("/valid", text.encode(field + "%FF"), urlType)).body), "false");
  const large = "title=Rack&note=" + "%E6%B2%96".repeat(250);
  const transfers = () => ({fills, borrows});
  fills = borrows = written = 0;
  assert.equal(decode.decode((await call("/ignored", sampleBody, sampleHeader)).body), "ignored");
  assert.deepEqual(transfers(), {fills: 0, borrows: 0});
  // The same fields with a longer unused value require no additional
  // writes into Wasm. Both Content-Length strings have four digits.
  let firstSize;
  for (const body of [large, large + "%E6%B2%96".repeat(500)]) {
    fills = borrows = written = 0;
    assert.equal(decode.decode((await call("/form", text.encode(body), urlType)).body), "cached|title|Rack");
    assert.deepEqual(transfers(), {fills: 0, borrows: 1});
    firstSize ??= written;
    assert.equal(written, firstSize);
  }
  assert.equal(decode.decode((await call("/form", sampleBody, sampleHeader)).body), "cached|title|最初");
  assert.deepEqual(transfers(), {fills: 0, borrows: 2});

  // Long values that are not valid UTF-8 stay byte strings. Never
  // normalize a BOM or turn a malformed sequence into a replacement.
  for (const [encoded, expected] of [
    ["%EF%BB%BF" + "%E6%B2%96".repeat(80), text.encode("\uFEFF" + "沖".repeat(80))],
    ["a".repeat(128) + "%FF", Uint8Array.from([...text.encode("a".repeat(128)), 255])],
  ]) {
    const response = await call("/form", text.encode("title=" + encoded), urlType);
    assert.deepEqual(response.body, Uint8Array.from([...text.encode("cached|title|"), ...expected]));
  }

  for (const [path, input, vars] of [
    ["/vars", large, large], ["/partial", "skip!" + large, large],
    ["/vars", large + "\0", large], ["/vars", "", ""],
  ]) {
    fills = borrows = 0;
    const reply = await call(path, text.encode(input), urlType);
    assert.equal(decode.decode(reply.body), vars + "|-|" + input);
    assert.equal(fills, input.length ? 1 : 0);
  }
  for (const size of [3, 63, 64, 65, 8192]) {
    fills = borrows = 0;
    const bytes = Uint8Array.from({length: size}, (_, i) => (i * 171) & 255);
    const reply = await call("/read", bytes, "application/octet-stream");
    const expected = Uint8Array.from([...bytes.slice(0, 3), 124, ...bytes.slice(3), 124, ...bytes]);
    assert.deepEqual(reply.body, expected);
    assert.equal(fills, size < 64 ? 0 : 1);
    fills = 0;
    const request = new Request("https://example.test/read", {method: "POST", body: bytes});
    const response = await app.fetch(request, {deferBody: true});
    assert.deepEqual(new Uint8Array(await response.arrayBuffer()), expected);
    assert.equal(request.bodyUsed, true);
    assert.equal(request.body.locked, false);
    assert.equal(fills, size < 64 ? 0 : 1);
  }
  // Replacing the original String must not invalidate a pending view,
  // another String header or the source the next read will use.
  fills = borrows = 0;
  const copied = await call("/copy", text.encode(large), "application/octet-stream");
  assert.equal(decode.decode(copied.body), "changed|" + large.slice(5, 29) + "|" + large + "|" + large);
  assert.deepEqual(transfers(), {fills: 1, borrows: 0});

  // handle and callBytes use the canonical frame, with no borrowable
  // snapshot. Mismatched body lengths must still fail entry validation.
  const frameBody = text.encode(large);
  fills = borrows = 0;
  const rawReply = await app.handle({
    fields: [{name: "PATH_INFO", value: text.encode("/read")}], body: frameBody,
  });
  assert.equal(decode.decode(rawReply.body), large.slice(0, 3) + "|" + large.slice(3) + "|" + large);
  assert.deepEqual(transfers(), {fills: 0, borrows: 0});
  const truncated = new Uint8Array(8 + frameBody.length);
  new DataView(truncated.buffer).setUint32(4, frameBody.length + 1, true);
  await assert.rejects(app.callBytes(truncated), /typed entry/);

  const gate = Promise.withResolvers(), entered = Promise.withResolvers();
  const suspended = await instantiate(wasm, {asyncHost: true, services: {multipart: {
    async parse(type, length, data, start, ...limits) {
      entered.resolve();
      await gate.promise;
      const result = await service.parse(type, length, data, start, ...limits);
      data.fill(0);
      return result;
    },
  }}});
  const callerBytes = sampleBody.slice();
  const pending = call("/vars", callerBytes, sampleHeader, suspended);
  await Promise.race([entered.promise, pending.then(() => assert.fail("missing multipart dispatch"))]);
  callerBytes.fill(42);
  assert.equal(decode.decode((await call("/vars", text.encode(large), urlType)).body), large + "|-|" + large);
  gate.resolve();
  assert.equal(decode.decode((await pending).body), "-|-|" + raw);
  console.log("Rack input spans, form_vars, EOF, rewind and concurrent snapshots passed");
}

if (process.argv[3]) {
  const directory = resolve(process.argv[3]);
  const {instantiate} = await import(pathToFileURL(resolve(directory, "app.mjs")));
  const wasm = await WebAssembly.compile(await readFile(resolve(directory, "app.wasm")), stringOptions);
  const app = await instantiate(wasm);
  const custom = parse => instantiate(wasm, {asyncHost: true, services: {multipart: {parse}}});
  const invoke = async parse => (await custom(parse)).call({
    REQUEST_METHOD: "POST", PATH_INFO: "/bad", CONTENT_TYPE: sampleHeader,
  }, {body: sampleBody});
  // The kind alone selects the Ruby exception, even for identical messages.
  for (const [kind, status] of [["boundary", 400], ["parts", 413], ["length", 411]]) {
    const reply = await invoke(async () => ({err: {kind, message: "test", consumed: 2}}));
    assert.deepEqual([reply.status, decode.decode(reply.body)], [status, "test|true|" + raw.slice(2)]);
  }
  await assert.rejects(invoke(async () => ({err: "untyped"})), /WIT record/);
  await assert.rejects(invoke(async () => { throw Error("transport"); }), /transport/);
  const cases = [
    ["/ok", sampleHeader, raw, String(sampleBody.length)],
    ["/url", "application/x-www-form-urlencoded", "title=Rack"],
    ["/bad", sampleHeader + "; boundary=other", raw],
    ["/truncated", sampleHeader, truncatedBody],
    ["/partial", sampleHeader, "skip" + truncatedBody],
    ...errors.map(args => ["/failure", ...args]),
    ["/zero", sampleHeader, raw],
    ["/partial", sampleHeader, "skip" + raw],
    ["/short", sampleHeader, raw + "tail", String(sampleBody.length)],
    ["/decimal", sampleHeader, raw + "tail", " +0_" + sampleBody.length + "bytes"],
    ["/none", sampleHeader, raw],
    ["/no-boundary", "multipart/form-data", raw],
  ];
  const oracle = String.raw`
require 'json'
require 'stringio'
module Chiburu
  def self.run(app)
    puts JSON.generate(JSON.parse(STDIN.read).map do |path, header, body, length|
      env = {'PATH_INFO'=>path, 'CONTENT_TYPE'=>header, 'rack.input'=>StringIO.new(body.b)}
      env['CONTENT_LENGTH'] = length if length
      status, _, parts = app.call(env)
      [status, parts.join.force_encoding('UTF-8')]
    end)
  end
end
require ARGV.fetch(0)
`;
  const fixture = new URL("./state.rb", import.meta.url);
  const reference = JSON.parse(execFileSync(process.env.RUBY || "ruby",
    ["-rbundler/setup", "-e", oracle, fileURLToPath(fixture)], {input: JSON.stringify(cases), encoding: "utf8"}));
  for (const [i, [path, header, body, length]] of cases.entries()) {
    const env = {REQUEST_METHOD: "POST", PATH_INFO: path, CONTENT_TYPE: header};
    if (length !== undefined) env.CONTENT_LENGTH = length;
    const reply = await app.call(env, {body: text.encode(body)});
    assert.deepEqual([reply.status, decode.decode(reply.body)], reference[i], path);
  }
  console.log("Rack tempfile identity, error state and input position matched CRuby");
}
