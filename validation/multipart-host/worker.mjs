import assert from "node:assert/strict";
import {createWorker} from "../../examples/sinatra-blog/worker-runtime.mjs";

const origin = "https://blog.example.test";
const environment = {ACCESS_AUD: "blog", ADMIN_ORIGIN: origin};
const editor = {access: {aud: "blog", async getIdentity() {return {email:"editor@example.test"};}}};
const type = 'Multipart/Form-Data; boundary="quoted"';
const body = "--quoted\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\n沖縄\r\n--quoted--\r\n";
const calls = [];
const worker = createWorker(undefined, async (_wasm, {accessIdentity}) => ({async fetch(_request, {fields, body}) {
  calls.push([fields, body, accessIdentity]);
  return new Response("ok");
}}));
const send = (contentType, payload, context = editor) => worker.fetch(new Request(origin + "/admin/posts", {
  method: "POST", body: payload, headers: {origin, "content-type": contentType},
}), environment, context);

const formData = Request.prototype.formData;
Request.prototype.formData = () => assert.fail("Worker tried to parse the body eagerly");
try {
  assert.equal((await send(type, body)).status, 200);
  assert.equal(calls[0][0].CONTENT_TYPE, type);
  assert.equal(new TextDecoder().decode(calls[0][1]), body);
  assert.deepEqual(calls[0][2], {email:"editor@example.test"});
  assert.equal((await send("application/x-www-form-urlencoded", "title=Rack")).status, 200);
  assert.equal((await send("text/plain", body)).status, 415);
  assert.equal((await send(type, "x".repeat(32769))).status, 413);
  assert.equal((await send(type, body, {})).status, 403);
  assert.equal(calls.length, 2);
} finally {
  Request.prototype.formData = formData;
}
console.log("Worker forwards multipart bytes and preserves content type, size and access checks");
