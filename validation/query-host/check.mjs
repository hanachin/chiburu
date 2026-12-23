import {observeInstances} from "../observe_instances.mjs";
import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {readFile} from "node:fs/promises";
import {resolve} from "node:path";
import {fileURLToPath, pathToFileURL} from "node:url";
import {createQueryService} from "../../compiler/ruby/host/query-service.mjs";

async function load(directory, multipart, limitStatus) {
  const release = JSON.parse(await readFile(resolve(directory, "release.json"), "utf8"));
  assert.equal(release.execution_backend, "static-aot");
  assert.equal(release.requires_jspi, multipart);
  assert.ok(release.host_operations.includes("query.parse"));
  const module = await WebAssembly.compile(await readFile(resolve(directory, "app.wasm")), stringOptions);
  assert.ok(WebAssembly.Module.imports(module).some(({module, name}) =>
    module === "chiburu:query/query@0.1.0+typed-buffer-core-v2" && name === "parse"));
  const {instantiate} = await import(pathToFileURL(resolve(directory, "app.mjs")));
  let transfers = 0;
  const shared = WebAssembly.Module.exports(module).some(e => e.name === "new_ruby_state");
  const restore = observeInstances({frames: {parse() { transfers++; }}});
  const normal = await instantiate(module);
  restore();
  if (limitStatus) {
    const failed = await instantiate(module, {services: {query: {parse(input) {
      assert.equal(input.length, 0);
      return {err: "custom limit"};
    }}}});
    const result = await failed.call({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: ""});
    assert.equal(result.status, limitStatus);
    assert.equal(Buffer.from(result.body).toString(), "custom limit");
  }
  const service = createQueryService();
  let calls = 0;
  const counted = await instantiate(module, {services: {query: {parse(...args) {
    calls++;
    return service.parse(...args);
  }}}});
  async function check(env, options, status, expected, parses) {
    const previous = calls;
    const before = transfers;
    for (const app of [normal, counted]) {
      const response = await app.call(env, options);
      assert.equal(response.status, status, JSON.stringify(env));
      assert.deepEqual(Buffer.from(response.body), Buffer.from(expected), JSON.stringify(env));
    }
    assert.equal(calls - previous, parses, JSON.stringify(env));
    if (shared && env.PATH_INFO === "/query") {
      // The custom provider shares the instance. It still observes empty input.
      assert.equal(transfers - before, env.QUERY_STRING ? 2 : 1);
    }
  }
  return check;
}

const get = await load(resolve(process.argv[2]), false, 400);
await get({PATH_INFO: "/query", REQUEST_METHOD: "PATCH", QUERY_STRING: ""}, {}, 200, "changed|-", 1);
await get({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: ""}, {}, 200, "-|-", 1);
await get({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: "title="}, {}, 200, "|-", 1);
const valid = "title=first&items[][name]=Ruby&title=%E5%BE%8C+%E3%81%AE&items[][name]=Rack";
await get({PATH_INFO: "/ignored", REQUEST_METHOD: "GET", QUERY_STRING: valid}, {}, 200, "ignored", 0);
await get({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: valid}, {}, 200, "後 の|Rack", 1);
await get({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: "title=&title"}, {}, 200, "-|-", 1);
await get({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: "title=%FF"}, {}, 422, "invalid UTF-8", 1);
await get({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: "title=x&b=%ZZ"}, {}, 400, "invalid %-encoding (%ZZ)", 1);
await get({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: "title=x&title[]=y&b=%ZZ"},
  {}, 400, "expected Array (got String) for param `title'", 1);
await get({PATH_INFO: "/query", REQUEST_METHOD: "GET", QUERY_STRING: "&".repeat(4096)},
  {}, 400, "total number of query parameters (4097) exceeds limit (4096)", 1);
console.log("Rack GET preserves query identity, mutations, provider calls and errors");

if (process.argv[3] && process.argv[3] !== "--blocks") {
  const post = await load(resolve(process.argv[3]), true);
  const fields = [["title", "first"], ["items[][name]", "Ruby"], ["title", "後の題名"], ["items[][name]", "Rack"]];
  const form = new FormData();
  for (const [key, value] of fields) form.append(key, value);
  for (const [body, parses] of [[form, 0], [new URLSearchParams(fields), 1]]) {
    const request = new Request("https://rack.example.test/", {method: "POST", body});
    const bytes = new Uint8Array(await request.arrayBuffer());
    await post({
      PATH_INFO: "/", REQUEST_METHOD: "POST", CONTENT_TYPE: request.headers.get("content-type"),
      CONTENT_LENGTH: String(bytes.length),
    }, {body: bytes}, 200, "後の題名|Rack", parses);
  }
  console.log("Rack POST uses the query Host for URL-encoded bodies and the existing multipart Host for multipart bodies");
}

if (process.argv[3] === "--blocks") {
  const check = await load(resolve(process.argv[4]), false, 413);
  await check({PATH_INFO: "/override", REQUEST_METHOD: "GET", QUERY_STRING: "bad=%ZZ"}, {}, 200, "fixed", 0);
  const cases = [
    ["/flat", "a=1&a=2&a=3", 200, "1|2|3"],
    ["/flat", "a=1&a&a=3", 200, "1||3"],
    ["/flat", "a&a=2", 200, "2"],
    ["/flat", "a=1&b=%ZZ", 400, "invalid %-encoding (%ZZ)"],
    ["/flat", "", 200, "-"],
    ["/keys", "first=x&a+b=y&%E6%B2%96=z&bare", 200, "first|a b|沖|bare"],
    ["/keys", "", 200, ""],
    ["/pairs", "a=1&a=2", 200, "2"],
    ["/pairs", "a=1&flag", 200, "nil"],
    ["/pairs", "a=1&flag=", 200, ""],
    ["/reversed", "a=1&b=2", 200, "b"],
    ["/select", "a=1&skip=b&c=d&stop=y&bad=%ZZ", 200, "a|c"],
    ["/select", "a=1&bad=%ZZ&stop=y", 400, "invalid %-encoding (%ZZ)"],
    ["/check", "bad=x&y=%ZZ", 400, "bad field"],
    ["/check", "done=x&y=%ZZ", 200, "done"],
    ["/check", "done=x&&&&&&&&", 413, "total number of query parameters (9) exceeds limit (8)"],
    ["/check", "valid=1", 200, "ok"],
    ["/rescue-keys", "a=1&b=2&bad=%ZZ", 200, "a|b"],
    ["/rescue", "good=1&bad=%ZZ", 200, "good"],
    ["/rescue", "bad=%ZZ", 200, "empty"],
    ["/rescue", "good=1&good=2", 200, "ok"],
  ];
  for (const [path, query, status, body] of cases) {
    await check({PATH_INFO: path, REQUEST_METHOD: "GET", QUERY_STRING: query}, {}, status, body, 1);
  }
  console.log(`${cases.length} query block checks passed with one custom parser call each`);
  await compareBlocks(check);
}

// Compare bytes directly so distinct malformed UTF-8 inputs cannot agree
// merely because a text decoder would replace both with the same character.
async function compareBlocks(check) {
  const fields = ["flag", "a=", "a", "a=h%20j", "a=後", "a=+", "bad=x", "bad=%ZZ", "stop=y", "done=z",
    "skip=", "", "a=%00", "  a=2", "a=%E6%B2%96", "b=1", "a=x=y", "=x", "a=3", "%61=%2B", "  ",
    "a=%FF", "%FF=%FF", "a=foo%26bar"];
  let seed = 329;
  function field() {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return fields[seed % fields.length];
  }
  const inputs = [];
  for (const path of ["/flat", "/keys", "/select", "/pairs", "/reversed", "/check", "/rescue", "/rescue-keys", "/override"]) {
    for (let i = 0; i < 300; i++) {
      inputs.push({PATH_INFO: path, REQUEST_METHOD: "GET", QUERY_STRING: Array.from({length: i % 11}, field).join("&")});
    }
  }
  const fixture = fileURLToPath(new URL("blocks.rb", import.meta.url));
  const ruby = spawnSync(process.env.RUBY ?? "ruby", ["-rbundler/setup", "-rjson", "-e", `
    module Chiburu
      def self.run(app)
        puts JSON.generate(JSON.parse(STDIN.read).map do |env|
          status, _, body = app.call(env)
          [status, body.join.b.unpack1('H*')]
        end)
      end
    end
    load ARGV.fetch(0)
  `, fixture], {encoding: "utf8", input: JSON.stringify(inputs)});
  assert.equal(ruby.status, 0, ruby.stderr);
  const reference = JSON.parse(ruby.stdout);
  for (const [i, env] of inputs.entries()) {
    const [status, hex] = reference[i];
    await check(env, {}, status, Buffer.from(hex, "hex"), env.PATH_INFO === "/override" ? 0 : 1);
  }
  console.log(`${inputs.length} query block responses matched CRuby byte for byte`);
}
