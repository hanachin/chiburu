import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {createQueryService} from "../../compiler/ruby/host/query-service.mjs";

async function load(directory, multipart) {
  const release = JSON.parse(await readFile(resolve(directory, "release.json"), "utf8"));
  assert.equal(release.execution_backend, "static-aot");
  assert.equal(release.requires_jspi, multipart);
  assert.ok(release.host_operations.includes("query.parse"));
  const module = await WebAssembly.compile(await readFile(resolve(directory, "app.wasm")), stringOptions);
  assert.ok(WebAssembly.Module.imports(module).some(({module, name}) =>
    module === "chiburu:query/query@0.1.0+typed-buffer-core-v2" && name === "parse"));
  const {instantiate} = await import(pathToFileURL(resolve(directory, "app.mjs")));
  const normal = await instantiate(module);
  const service = createQueryService();
  let calls = 0;
  const counted = await instantiate(module, {services: {query: {parse(...args) {
    calls++;
    return service.parse(...args);
  }}}});
  async function check(env, options, status, expected, parses) {
    const previous = calls;
    for (const app of [normal, counted]) {
      const response = await app.call(env, options);
      assert.equal(response.status, status, JSON.stringify(env));
      assert.equal(new TextDecoder().decode(response.body), expected, JSON.stringify(env));
    }
    assert.equal(calls - previous, parses, JSON.stringify(env));
  }
  return check;
}

const get = await load(resolve(process.argv[2]), false);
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
console.log("Rack GET preserves query semantics and invokes the Host once across repeated GET calls");

if (process.argv[3]) {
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
