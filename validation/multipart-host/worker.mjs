import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {createWorker} from "../../examples/sinatra-blog/worker-runtime.mjs";

const origin = "https://blog.example.test";
const environment = {ACCESS_AUD: "blog", ADMIN_ORIGIN: origin};
const editor = {access: {aud: "blog", async getIdentity() {return {email:"editor@example.test"};}}};
const type = 'Multipart/Form-Data; boundary="quoted"';
const body = "--quoted\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\n沖縄\r\n--quoted--\r\n";
const dir = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(resolve(dir, "app.mjs")));
const app = await instantiate(await readFile(resolve(dir, "app.wasm")));
const worker = createWorker({fetch(request, options) {
  assert.deepEqual(options.bindings.accessIdentity, {email:"editor@example.test"});
  assert.equal(options.body, undefined);
  assert.equal(request.bodyUsed, false);
  return app.fetch(request, {...options, fields: {...options.fields, PATH_INFO: "/form"}});
}});
async function send(contentType, payload, context = editor) {
  const request = new Request(origin + "/admin/posts", {
    method: "POST", body: payload, headers: {origin, "content-type": contentType, "content-length": "1"},
  });
  // Only the parser called by Rack may construct and parse its own Request.
  request.formData = () => assert.fail("Worker tried to parse the body eagerly");
  const response = await worker.fetch(request, environment, context);
  if ([403, 415].includes(response.status)) assert.equal(request.bodyUsed, false);
  return response;
}

assert.equal(await (await send(type, body)).text(), "cached|title|沖縄");
assert.equal(await (await send("application/x-www-form-urlencoded", "title=Rack")).text(), "cached|title|Rack");
assert.equal((await send("text/plain", body)).status, 415);
assert.equal((await send(type, "x".repeat(32769))).status, 413);
assert.equal((await send(type, body, {})).status, 403);
console.log("Worker forwards multipart bytes and preserves content type, size and access checks");
