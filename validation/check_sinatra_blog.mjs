import {schema} from "./blog_schema.mjs";
import {stringOptions} from "./compile_options.mjs";
import {observeInstances} from "./observe_instances.mjs";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFile, writeFile} from "node:fs/promises";
import {join, resolve} from "node:path";
import {DatabaseSync} from "node:sqlite";
import {pathToFileURL} from "node:url";
import {blogServices, createWorker} from "../examples/sinatra-blog/worker-runtime.mjs";

const release = resolve(process.argv[2]);
const workerd = process.argv[3] === "--workerd";
const sessions = process.argv[3] === "--sessions";
const reportPath = workerd || sessions ? undefined : process.argv[3];
let restore;
const bytes = await readFile(join(release, "app.wasm"));
let counters, startup, resetShared;
const requests = [];
const editor = {access: {aud: "blog", async getIdentity() {return {email: "editor@example.com"};}}};

async function createSqliteHarness() {
  const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
  let wasm;
  if (reportPath) {
    const {instrument, resetCounters} = await import("./instrument_wasm.mjs");
    wasm = await WebAssembly.compile(instrument(bytes).wasm, stringOptions);
    restore = observeInstances({instance(value) {
      assert.equal(counters, undefined, "Unexpected extra Wasm instance");
      if (value.exports.new_ruby_state) resetShared = resetCounters;
      counters = value.exports;
      startup = Number(counters.__chiburu_count_instructions.value);
    }});
  } else {
    wasm = await WebAssembly.compile(bytes, stringOptions);
  }
  const db = new DatabaseSync(":memory:");
  db.exec(schema);
  let d1Unavailable = false;
  const DB = {prepare(sql) {
    if (d1Unavailable) throw new Error("test database failure");
    const statement = db.prepare(sql);
    function bound(params) {
      return {
        bind(...values) { return bound(values); },
        async first() { return statement.get(...params) ?? null; },
        async run() {
          if (statement.columns().length) return {success: true, results: statement.all(...params)};
          const {changes, lastInsertRowid} = statement.run(...params);
          return {success: true, results: [], meta: {changes, last_row_id: lastInsertRowid}};
        },
      };
    }
    return bound([]);
  }};
  const origin = "https://blog.example.com";
  const env = {ACCESS_AUD: "blog", ADMIN_ORIGIN: origin, DB};
  const diagnostics = [];
  const services = blogServices(message => diagnostics.push(message));
  const app = await instantiate(wasm, {services});
  const session = sessions ? {sessionSecret: "fixture-only-".repeat(6)} : {};
  const worker = createWorker(sessions ? {
    fetch(request, options) {
      return app.fetch(request, {...options, bindings: {...options.bindings, ...session}});
    },
  } : app);
  return {
    origin,
    diagnostics,
    failD1() { d1Unavailable = true; },
    async fetchApp(request, fields = {}, accessIdentity) {
      if (!resetShared) counters = undefined;
      const app = await instantiate(wasm, {services, databases: {DB}, accessIdentity, ...session});
      return app.fetch(request, {fields});
    },
    fetch: (url, options, authenticated) => worker.fetch(new Request(url, options), env, authenticated ? editor : {}),
    first: (sql, ...params) => db.prepare(sql).get(...params),
    close: () => db.close(),
  };
}

const harness = workerd
  ? await (await import("./sinatra_blog_workerd.mjs")).createWorkerdHarness(resolve(process.argv[4]), bytes, schema)
  : await createSqliteHarness();
const {origin} = harness;
let count = 0;
async function request(path, status, {method = "GET", ctx = {}, form, cookie, from = origin, contentType = "application/x-www-form-urlencoded"} = {}) {
  const options = {method, redirect: "manual"};
  if (form !== undefined) {
    options.headers = {origin: from, "content-type": contentType};
    options.body = form;
  }
  if (cookie) options.headers = {...options.headers, cookie};
  if (resetShared) resetShared(counters);
  else counters = undefined;
  let response;
  try {
    response = await harness.fetch(origin + path, options, ctx === editor);
  } catch (error) {
    throw new Error("Request " + (count + 1) + " (" + method + " " + path + ") failed: " + error.message);
  }
  const body = Buffer.from(await response.arrayBuffer());
  const text = body.toString("utf8");
  assert.equal(response.status, status, method + " " + path + ": " + text.slice(0, 300));
  if (reportPath) {
    if (count < 3) assert.ok(counters, "Expected one Wasm instance for " + path);
    const instantiation = counters ? startup : 0;
    assert.equal(instantiation, 0, "Wasm instructions executed during instantiation");
    const instructions = Number(counters?.__chiburu_count_instructions.value ?? 0);
    const builtins = Object.entries(counters ?? {}).filter(([key]) => key.startsWith("__chiburu_count_builtin_"));
    requests.push({path, method, status, headers: Array.from(response.headers),
      ...(builtins.length && {
        builtin_calls: Object.fromEntries(builtins.map(([key, count]) =>
          [key.slice("__chiburu_count_builtin_".length), Number(count.value)])),
        string_constant_reads: Number(counters.__chiburu_count_string_constants?.value ?? 0),
        string_results: Number(counters.__chiburu_count_string_results?.value ?? 0),
      }),
      body_sha256: createHash("sha256").update(body).digest("hex"),
      instantiation_instructions: instantiation, request_instructions: instructions - instantiation,
      host_calls: Number(counters?.__chiburu_count_host_calls.value ?? 0)});
  }
  count++;
  return {text, headers: response.headers};
}

try {
  // Exercise the filter inside Wasm, including requests the Worker would reject first.
  if (harness.fetchApp) {
    const form = "slug=denied&title=T&body=B";
    const post = new Request(origin + "/admin/posts", {method: "POST", body: form});
    const denied = await harness.fetchApp(post, {CONTENT_TYPE: "application/x-www-form-urlencoded", CONTENT_LENGTH: String(form.length)});
    assert.equal(denied.status, 403);
    assert.equal(await denied.text(), "Access required");
    assert.match(denied.headers.get("content-type"), /^text\/plain\b/);
    assert.equal((await harness.first("SELECT count(*) AS n FROM posts WHERE slug='denied'")).n, 0);
    const missing = new Request(origin + "/admin/missing");
    assert.equal((await harness.fetchApp(missing)).status, 403);
    assert.equal((await harness.fetchApp(missing, {}, {email: "editor@example.com"})).status, 404);
    assert.equal((await harness.fetchApp(new Request(origin + "/admin/"))).status, 403);
    assert.equal((await harness.fetchApp(new Request(origin + "/administrator/missing"))).status, 404);
  }
  const index = await request("/", 200);
  assert.equal(index.headers.get("x-frame-options"), "SAMEORIGIN");
  assert.equal(index.headers.get("x-content-type-options"), "nosniff");
  assert.equal(index.headers.get("x-xss-protection"), "1; mode=block");
  assert.match(index.text, /href="\/articles\/island-notes"/);
  assert.match(index.text, /Island notes/);
  assert.match(index.text, /Hello, Chiburu!/);
  assert.match(index.headers.get("content-type"), /text\/html/);
  assert.match((await request("/articles/hello-chiburu", 200)).text, /stored in D1/);
  assert.match((await request("/articles/missing", 404)).text, /Post not found/);
  assert.equal((await request("/", 200, {method: "HEAD"})).text, "");
  await request("/admin/posts/new", 403);
  // The worker only vouches for the literal admin prefix. The Ruby
  // filter must still guard paths normalized by the router.
  await request("/%61dmin/posts/new", 403);
  await request("/admin%2Fposts", 403, {method: "POST", ctx: editor, form: "slug=denied&title=T&body=B"});
  assert.equal((await harness.first("SELECT count(*) AS n FROM posts WHERE slug='denied'")).n, 0);
  assert.match((await request("/admin/posts/new", 200, {ctx: editor})).text, /editor@example\.com/);
  const post = (form, status, options = {}) => request("/admin/posts", status, {method: "POST", ctx: editor, form, ...options});
  const fields = new URLSearchParams({slug: "new-post", title: "沖縄 & <Ruby>", body: "A+B <本文>"}).toString();
  await post(fields, 403, {ctx: {}});
  await post(fields, 403, {from: "https://untrusted.example"});
  await post("slug=bad%2Fslug&title=A&body=B", 422);
  await post("slug=bad&title=%FF&body=B", 422);
  await post("slug=bad&title=&body=C", 422);
  await post("slug=bad&title=T", 422);
  await post("slug=bad&title[]=T&body=B", 422);
  await post("slug=bad&title=T&body[text]=B", 422);
  await post("slug[]=bad&title=T&body=B", 422);
  await post("slug=bad&title=T&body=+++", 422);
  await post("slug=bad&title=%ZZ&body=C", 400);
  await post("slug=bad&title=A&title[]=B&body=C", 400);
  assert.equal((await harness.first("SELECT count(*) AS n FROM posts")).n, 2);
  const published = await post(fields, 303);
  assert.equal(published.headers.get("location"), origin + "/articles/new-post");
  if (sessions) {
    const cookie = ({headers}) => {
      const value = headers.get("set-cookie");
      assert.ok(value);
      return value.split(";")[0];
    };
    const article = "/articles/new-post";
    assert.doesNotMatch((await request(article, 200)).text, /Article published/);
    const first = await request(article, 200, {cookie: cookie(published)});
    assert.match(first.text, /<p>Article published<\/p>/);
    assert.doesNotMatch((await request(article, 200, {cookie: cookie(first)})).text, /Article published/);
  }
  await post(fields, 409);
  const stored = await harness.first("SELECT title,body FROM posts WHERE slug=?", "new-post");
  assert.deepEqual({...stored}, {title: "沖縄 & <Ruby>", body: "A+B <本文>"});
  assert.match((await request("/articles/new-post", 200)).text, /A\+B &lt;本文&gt;/);
  const updated = await request("/", 200);
  assert.match(updated.text, /沖縄 &amp; &lt;Ruby&gt;/);
  assert.ok(updated.text.indexOf("/articles/new-post") < updated.text.indexOf("/articles/island-notes"));
  assert.match((await request("/articles/%6Eew-post", 200)).text, /A\+B &lt;本文&gt;/);
  await request("/articles/new-post/extra", 404);
  await request("/articles/%FF", 404);
  await request("/articles/%ZZ", 404);
  await post(fields, 415, {contentType: "text/plain"});
  const multipart = new FormData();
  for (const [name, value] of [["slug", "multipart-post"], ["title", "first"], ["title", "後の題名"], ["body", "本文"]]) {
    multipart.append(name, value);
  }
  const encodedMultipart = new Request(origin, {method: "POST", body: multipart});
  assert.equal((await post(await encodedMultipart.arrayBuffer(), 303, {
    contentType: encodedMultipart.headers.get("content-type"),
  })).headers.get("location"), origin + "/articles/multipart-post");
  assert.deepEqual({...await harness.first("SELECT title,body FROM posts WHERE slug='multipart-post'")},
    {title: "後の題名", body: "本文"});
  await post("x".repeat(32 * 1024 + 1), 413);
  await request("/posts/hello-chiburu", 404);
  await request("/unknown/route", 404);
  assert.equal((await request("/", 405, {method: "DELETE"})).headers.get("allow"), "GET, HEAD");
  await request("/admin/posts?title=query", 303, {
    method: "POST", ctx: editor, form: "slug=repeat&title=first&title=last&body=from+Rack",
  });
  assert.deepEqual({...await harness.first("SELECT title,body FROM posts WHERE slug='repeat'")}, {title: "last", body: "from Rack"});
  const found = await request("/?q=%E6%B2%96%E7%B8%84", 200);
  assert.match(found.text, /href="\/articles\/new-post"/);
  assert.doesNotMatch(found.text, /href="\/articles\/repeat"/);
  assert.match((await request("/?q=first&q=last", 200)).text, /href="\/articles\/repeat"/);
  assert.match((await request("/?q=", 200)).text, /href="\/articles\/repeat"/);
  for (const [query, status] of [["q=%ZZ", 400], ["q=%FF", 422], ["q[]=one", 422], ["q[text]=one", 422], ["q=x&q[]=y", 400]]) {
    await request("/?" + query, status);
  }
  await request("/admin/posts?body=Ruby%2BD1", 303, {
    method: "POST", ctx: editor, form: "slug=query-body&title=%3D%26&tags[][name]=Ruby&tags[][name]=Rack",
  });
  const fallback = await harness.first("SELECT title, body FROM posts WHERE slug = ?", "query-body");
  assert.deepEqual({...fallback}, {title: "=&", body: "Ruby+D1"});

  // Older data may not satisfy the editor's slug rules. A query or fragment
  // must never turn a different row into a link to the existing new-post.
  for (const slug of ["new-post?draft", "new-post#part"]) {
    await post(new URLSearchParams({slug, title: "draft", body: "text"}).toString(), 422);
    await harness.first("INSERT INTO posts (slug, title, body) VALUES (?, ?, ?) RETURNING id",
      slug, 'draft <"title"> &amp;', "imported");
  }
  const imported = await request("/?q=imported", 200);
  assert.equal(imported.text.split("<li>draft &lt;&quot;title&quot;&gt; &amp;amp;</li>").length - 1, 2);
  assert.doesNotMatch(imported.text, /href="\/articles\//);
  await request("/articles/new-post%3Fdraft", 404);
  await request("/articles/new-post%23part", 404);
  await request("/%61rticles/new-post", 200);
  await request("/articles%2Fnew-post", 200);
  assert.equal((await request("/articles/missing", 404, {method: "HEAD"})).text, "");
  const limits = {slug: "limits", title: "あ".repeat(66) + "AB", body: "b".repeat(8000)};
  await post(new URLSearchParams({...limits, title: "あ".repeat(67)}).toString(), 422);
  await post(new URLSearchParams({...limits, body: "b".repeat(8001)}).toString(), 422);
  await post(new URLSearchParams(limits).toString(), 303);
  if (harness.fetchApp) {
    const site = "http://example.org:8080";
    const body = "slug=port-test&title=T&body=B";
    const fields = {CONTENT_TYPE: "application/x-www-form-urlencoded", CONTENT_LENGTH: String(body.length)};
    const post = new Request(site + "/admin/posts", {method: "POST", body});
    const result = await harness.fetchApp(post, fields, {email: "editor@example.com"});
    assert.equal(result.status, 303);
    assert.equal(result.headers.get("location"), site + "/articles/port-test");
  }
  if (harness.failD1) {
    harness.failD1();
    const before = harness.diagnostics.length;
    const failure = await request("/", 500);
    assert.ok(harness.diagnostics.length > before, "Sinatra should log a failed query");
    assert.doesNotMatch(failure.text, /test database failure|app\.rb:\d+/);
    await request("/articles/new-post%3Fdraft", 404);
    await request("/articles/new-post", 500);
  }
  if (reportPath) {
    const report = {wasm_bytes: bytes.length, wasm_sha256: createHash("sha256").update(bytes).digest("hex"), requests};
    await writeFile(reportPath, JSON.stringify(report, null, 2) + "\n");
  }
  console.log(count + " blog Worker requests passed with " + (workerd ? "workerd and local D1" : "SQLite"));
} finally {
  restore?.();
  await harness.close();
}
