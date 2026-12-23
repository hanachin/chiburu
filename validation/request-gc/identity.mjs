import {stringOptions} from "../compile_options.mjs";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {createAccessService} from "../../runtime/host/cloudflare/access.mjs";
import {observeInstances} from "../observe_instances.mjs";

const dir = resolve(process.argv[2]);
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const module = await WebAssembly.compile(await readFile(join(dir, "app.wasm")), stringOptions);
let count = 0;
const stop = observeInstances({instance: () => count++});

try {
  // Suspend Access in the guest, bypassing the Worker's own admin gate.
  // The guest must never reuse another request's authorization or email.
  const pending = [];
  for (let i = 0; i < 18; i++) {
    const email = i % 3 ? "editor-" + i + "@example.org" : undefined;
    const service = createAccessService(email && {email});
    const gate = Promise.withResolvers();
    const reached = Promise.withResolvers();
    const access = {"get-identity": async () => {
      reached.resolve();
      await gate.promise;
      return service["get-identity"]();
    }};
    const app = await instantiate(module, {services: {access}, asyncHost: true});
    const response = app.fetch(new Request("https://blog.example/admin/posts/new"), {
      fields: {CONTENT_TYPE: null, CONTENT_LENGTH: null},
    });
    await Promise.race([reached.promise, response.then(() => assert.fail("Access was skipped"))]);
    pending.push({email, response, gate});
  }
  for (const {email, response, gate} of pending.reverse()) {
    gate.resolve();
    const result = await response;
    assert.equal(result.status, email ? 200 : 403);
    const html = await result.text();
    if (email) assert.deepEqual(html.match(/editor-\d+@example\.org/g), [email]);
    else assert.equal(html, "Access required");
  }
  // One shared app, distinct per-fetch identities. Supplying a binding
  // object must not inherit an identity from instantiate, even if empty.
  const app = await instantiate(module, {accessIdentity: {email: "default@example.org"}});
  const visit = async (bindings, email) => {
    const response = await app.fetch(new Request("https://blog.example/admin/posts/new"), {bindings});
    assert.equal(response.status, email ? 200 : 403);
    const html = await response.text();
    if (email) assert.deepEqual(html.match(/[a-z0-9-]+@example\.org/g), [email]);
    else assert.equal(html, "Access required");
  };
  await Promise.all([visit({}, null), visit(undefined, "default@example.org"),
    visit({accessIdentity: {email: "one@example.org"}}, "one@example.org"),
    visit({accessIdentity: {email: "two@example.org"}}, "two@example.org")]);
  assert.equal(count, 1);
  console.log("One instance: suspended and per-fetch Access identities isolated");
} finally {
  stop();
}
