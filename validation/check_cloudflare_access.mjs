import {stringOptions} from "./compile_options.mjs";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {DatabaseSync} from "node:sqlite";
import {pathToFileURL} from "node:url";
import {createWorker} from "../examples/sinatra-blog/worker-runtime.mjs";

const location = process.argv[2];
const wasm = await WebAssembly.compile(await readFile(join(location, "app.wasm")), stringOptions);
const {instantiate} = await import(pathToFileURL(join(location, "app.mjs")));
const db = new DatabaseSync(":memory:");
db.exec("CREATE TABLE posts (email TEXT, form TEXT)");

let rackCalls = 0;
// Count entries, including any erroneous entry before the Worker gate.
const {promising} = WebAssembly;
WebAssembly.promising = fn => {
  const enter = promising(fn);
  return (...args) => {
    rackCalls++;
    return enter(...args);
  };
};
const worker = createWorker(await instantiate(wasm));
WebAssembly.promising = promising;
const origin = "https://blog.example.com";
const audience = "expected-audience";
const email = "editor@example.com";
const binding = {
  prepare(sql) {
    const statement = db.prepare(sql);
    return {
      bind(...params) {
        return {
          async run() {
            const {changes, lastInsertRowid} = statement.run(...params);
            return {success: true, results: [], meta: {changes, last_row_id: lastInsertRowid}};
          },
        };
      },
    };
  },
};
const env = {ACCESS_AUD: audience, ADMIN_ORIGIN: origin, DB: binding};
const authorized = {access: {aud: audience, async getIdentity() {return {email,name:"沖縄",groups:[{name:"editors"}],uid:42};}}};
const forged = {"cf-access-authenticated-user-email": "other@example.com", "chiburu-access-identity": JSON.stringify({email: "other@example.com"})};
const fields = new URLSearchParams({slug: "test", title: "沖縄 & café", body: "Text + body"});
const get = (ctx, headers = {}) => worker.fetch(new Request(`${origin}/admin/posts/new`, {headers}), env, ctx);
const post = (ctx, from, body = fields) => worker.fetch(new Request(`${origin}/admin/posts`, {
  method: "POST", headers: from === undefined ? {} : {origin: from}, body,
}), env, ctx);

try {
  const publicPage = await worker.fetch(new Request(origin, {headers: forged}), env, authorized);
  assert.equal(await publicPage.text(), "public");

  assert.equal((await get({}, forged)).status, 403);
  assert.equal((await get({access: {...authorized.access, aud: "other"}})).status, 403);
  assert.equal((await worker.fetch(new Request("https://preview.example.com/admin/posts/new"), env, authorized)).status, 403);
  assert.equal((await get({access: {aud: audience, async getIdentity() {return {};}}})).status, 403);
  assert.equal((await post(authorized)).status, 403);
  assert.equal((await post(authorized, "https://untrusted.example")).status, 403);
  assert.equal((await post(authorized, origin, JSON.stringify({}))).status, 415);
  assert.equal((await post(authorized, origin, new URLSearchParams({body: "x".repeat(32768)}))).status, 413);
  assert.equal(rackCalls, 1);
  assert.deepEqual(db.prepare("SELECT email, form FROM posts").all(), []);

  const form = await get(authorized, forged);
  assert.equal(form.status, 200);
  assert.equal(form.headers.get("cache-control"), "no-store");
  assert.equal(await form.text(), email + "|沖縄|editors|42");

  const created = await post(authorized, origin);
  assert.equal(created.status, 303);
  assert.equal(created.headers.get("location"), "/");
  assert.equal(created.headers.get("cache-control"), "no-store");
  const [row] = db.prepare("SELECT email, form FROM posts").all();
  assert.equal(row.email, email);
  assert.equal(row.form, fields.toString());
  assert.equal(rackCalls, 3);
  assert.equal((await get({})).status, 403);
  assert.equal(rackCalls, 3);
  console.log(JSON.stringify({requests: 12, wasm_calls: rackCalls, inserted_rows: 1}));
} finally {
  db.close();
}
