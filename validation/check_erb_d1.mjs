import {schema} from "./blog_schema.mjs";
import {stringOptions} from "./compile_options.mjs";
import assert from "node:assert/strict";
import {DatabaseSync} from "node:sqlite";
import {readFile} from "node:fs/promises";
import {pathToFileURL} from "node:url";
import {join} from "node:path";

const dir = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const wasm = await WebAssembly.compile(await readFile(join(dir, "app.wasm")), stringOptions);
const db = new DatabaseSync(":memory:");
const strict = process.argv.includes("--strict");
if (strict) {
  db.exec(schema);
  db.exec("DELETE FROM posts");
  const contracts = JSON.parse(await readFile(join(dir, "../compiled/row-contracts.json"), "utf8"));
  assert.equal(contracts.length, 2);
  // All partials and the loop carry are UTF-8. No runtime join guard is needed.
  const proof = JSON.parse(await readFile(join(dir, "../compiled/manifest.json"), "utf8"));
  assert.ok(!proof.function_locals.retained_functions.includes("concat_encoding"));
} else db.exec("CREATE TABLE posts(id INTEGER PRIMARY KEY, slug TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL)");
const DB = {
  prepare(sql) {
    const statement = db.prepare(sql);
    return {
      async run() {
        return {success: true, results: statement.all(), meta: {changes: 0, last_row_id: 0}};
      },
      bind(...params) {
        return {async first() { return statement.get(...params) ?? null; }};
      }
    };
  }
};
const inserts = [null, "one", '沖縄<&>"\'', "three", "four", ...Array.from({length: 16}, (_, i) => `記事${i + 5}`)];
const titles = [];
for (const [index, title] of inserts.entries()) {
  if (title !== null) {
    db.prepare("INSERT INTO posts(slug, title, body) VALUES(?, ?, ?)").run("p" + index, title, "<本文>");
    titles.unshift(["/articles/p" + index, index === 2 ? "沖縄&lt;&amp;&gt;&quot;&#39;" : title]);
  }
  const app = await instantiate(wasm, {databases: {DB}});
  const response = await app.call({REQUEST_METHOD: "GET", PATH_INFO: "/"});
  assert.equal(response.status, 200);
  const html = new TextDecoder().decode(response.body);
  const links = [...html.matchAll(/<li><a href="([^"]+)">([^<]*)<\/a><\/li>/g)].map(match => match.slice(1));
  assert.deepEqual(links, titles);
  assert.equal(html.match(/<li>/g)?.length ?? 0, titles.length);
}
for (const [slug, status, fragment] of [
  ["p2", 200, "<p>&lt;本文&gt;</p>"], ["missing", 404, "<title>Post not found</title>"]
]) {
  const app = await instantiate(wasm, {databases: {DB}});
  const response = await app.call({REQUEST_METHOD: "GET", PATH_INFO: "/post", QUERY_STRING: slug});
  assert.equal(response.status, status);
  assert.ok(new TextDecoder().decode(response.body).includes(fragment), slug);
}
// Imported rows may bypass the POST form. HTML escaping alone cannot stop
// '?' from turning part of a slug into a query or '#' into a fragment.
const invalid = ["p1?draft", "p1#part", "p1/other", "p1%2Fother", "..", "p1\n", 'p1" x="y', "a".repeat(81)];
for (const slug of invalid) {
  db.prepare("INSERT INTO posts(slug, title, body) VALUES(?, ?, ?)").run(slug, "<title> &amp;", "body");
}
const boundary = "a".repeat(80);
db.prepare("INSERT INTO posts(slug, title, body) VALUES(?, ?, ?)").run(boundary, "valid", "body");
const app = await instantiate(wasm, {databases: {DB}});
const response = await app.call({REQUEST_METHOD: "GET", PATH_INFO: "/"});
assert.equal(response.status, 200);
const html = new TextDecoder().decode(response.body);
assert.equal(html.split("<li>&lt;title&gt; &amp;amp;</li>").length - 1, invalid.length);
assert.deepEqual([...html.matchAll(/<li><a href="([^"]+)">/g)].map(match => match[1]),
  ["/articles/" + boundary, ...titles.map(([path]) => path)]);
// SQLite can store a BLOB even in a column declared TEXT. Render the
// same bytes through both arms of the D1 value type, including a mixed list.
const bytes = new TextEncoder().encode("沖縄 &");
const encodings = [[[], 200, "UTF-8"], [["沖縄 &"], 200, "UTF-8"]];
if (!strict) encodings.push(
  [[new Uint8Array([65, 38])], 200, "UTF-8"],
  [[bytes], 200, "ASCII-8BIT"],
  [[bytes, "沖縄 &"], 422, "incompatible"],
  [["沖縄 &", bytes], 422, "incompatible"],
);
for (const [values, expectedStatus, encoding] of encodings) {
  db.exec("DELETE FROM posts");
  for (const title of values) {
    db.prepare("INSERT INTO posts(slug, title, body) VALUES(?, ?, ?)").run("entry", title, "body");
  }
  const result = await app.call({REQUEST_METHOD: "GET", PATH_INFO: "/encoding"});
  assert.equal(result.status, expectedStatus);
  assert.equal(new TextDecoder().decode(result.body), encoding);
}
db.close();
console.log(`${inserts.length + 3 + encodings.length} D1-backed ERB responses matched`);
