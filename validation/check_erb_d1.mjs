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
db.exec("CREATE TABLE posts(id INTEGER PRIMARY KEY, slug TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL)");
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
db.close();
console.log(`${inserts.length + 3} D1-backed ERB responses matched`);
