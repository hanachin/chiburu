import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFile} from "node:fs/promises";
import {resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {createMultipartService} from "../../compiler/ruby/host/multipart-service.mjs";

const text = new TextEncoder();
const decode = new TextDecoder();
const service = createMultipartService();
const form = (boundary, pairs) => pairs.map(([name, value]) =>
  "--" + boundary + "\r\nContent-Disposition: form-data; name=\"" + name + "\"\r\n\r\n" + value + "\r\n"
).join("") + "--" + boundary + "--\r\n";
const raw = form("a+b", [["title", "最初"], ["tags[][name]", "Ruby"], ["title", "沖縄"], ["empty", ""]]);
const inputs = [
  ["multipart/form-data; boundary=a+b", raw, null],
  ['Multipart/Form-Data; boundary="a\\+b"', raw, null],
  ["multipart/form-data", raw, null],
  ["text/plain", raw, null],
  ["multipart/form-data; boundary=a+b; boundary*=utf8''other", raw, null],
  ["multipart/form-data; boundary=a+b; boundary=a+b", raw, null],
  ["multipart/form-data; boundary=a+b", raw.slice(0, -30), null],
  ["multipart/form-data; boundary=a+b", raw, "0"],
  ["multipart/form-data; boundary=a+b", raw, "99999"],
  ["multipart/form-data; boundary=a+b", raw, String(text.encode(raw).length)],
  ["multipart/form-data; boundary=a+b", raw + "extra bytes", String(text.encode(raw).length)],
  ["multipart/form-data; boundary=a+b", "--a+b--\r\n", null],
  ["multipart/form-data; boundary=a+b", "preamble\r\n" + raw + "epilogue\r\n", null],
  ["multipart/form-data; boundary=a+b", form("a+b", [["body", "line 1\r\nline 2"]]), null],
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
  rescue Rack::BadRequest
    'error'
  end
end)
`;
const expected = JSON.parse(execFileSync(process.env.RUBY || "ruby", ["-rbundler/setup", "-e", compare], {
  input: JSON.stringify(inputs), encoding: "utf-8",
}));
for (const [index, [header, body, length]] of inputs.entries()) {
  const actual = await service.parse(text.encode(header), length === null ? null : text.encode(length), text.encode(body), 0);
  assert.deepEqual("ok" in actual ? actual.ok.pairs : "error", expected[index], `case ${index} ${header}`);
}
const sampleHeader = "multipart/form-data; boundary=a+b";
const sampleBody = text.encode(raw);
assert.deepEqual(await service.parse(text.encode(sampleHeader), null, text.encode("skip" + raw), 4), {
  ok: {position: sampleBody.length + 4, pairs: expected[0]},
});
const file = text.encode('--a+b\r\nContent-Disposition: form-data; name="f"; filename="x.txt"\r\n\r\ntext\r\n--a+b--\r\n');
assert.match((await service.parse(text.encode(sampleHeader), null, file, 0)).err, /tempfile adapter/);
const invalid = Uint8Array.from([...sampleBody.slice(0, -20), 255, ...sampleBody.slice(-20)]);
assert.ok((await service.parse(text.encode(sampleHeader), null, invalid, 0)).err);
console.log(inputs.length + " multipart requests matched CRuby Rack; 3 additional Host checks passed");

if (process.argv[2]) {
  const directory = resolve(process.argv[2]);
  const {instantiate} = await import(pathToFileURL(resolve(directory, "app.mjs")));
  const release = JSON.parse(await readFile(resolve(directory, "release.json"), "utf8"));
  assert.equal(release.execution_backend, "static-aot");
  assert.ok(release.host_operations.includes("multipart.parse"));
  assert.equal(release.requires_jspi, true);
  const wasm = await WebAssembly.compile(await readFile(resolve(directory, "app.wasm")), stringOptions);
  let calls = 0;
  const app = await instantiate(wasm, {asyncHost: true, services: {multipart: {async parse(...args) {
    calls++;
    return service.parse(...args);
  }}}});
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
  const defaultApp = await instantiate(wasm);
  assert.equal(decode.decode((await call("/form", sampleBody, sampleHeader, defaultApp)).body), "cached|title|最初");
  console.log("Rack form_pairs invoked the Host once for multipart and zero times for other requests");
}
