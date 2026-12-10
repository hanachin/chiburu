import {readFile} from "node:fs/promises";
import {createRequire} from "node:module";
import {createInterface} from "node:readline";

// Use the same Miniflare version as the blog's locked local development tools.
const blog = new URL("../examples/sinatra-blog/", import.meta.url);
const require = createRequire(new URL("package.json", blog));
const {Miniflare, convertV4MiniflareOptions} = require("miniflare");
const mf = new Miniflare(convertV4MiniflareOptions({
  host: "127.0.0.1",
  cf: false,
  modules: true,
  script: "export default {fetch() {return new Response()}}",
  compatibilityDate: "2026-10-30",
  d1Databases: ["DB"],
}));

try {
  const db = await mf.getD1Database("DB");
  const schema = await readFile(new URL("migrations/0001_create_posts.sql", blog), "utf8");
  await db.exec(schema.trim().replaceAll("\n", " "));
  for await (const line of createInterface({input: process.stdin})) {
    const {database, sql, params, action} = JSON.parse(line);
    if (database !== "DB" || params.some(p => p.kind !== 3)) {
      throw new Error("Expected the blog's DB binding and text parameters");
    }
    let statement = db.prepare(sql);
    if (params.length) statement = statement.bind(...params.map(p => p.text));
    let result;
    if (action === "first") {
      const row = await statement.first();
      result = {rows: row ? [row] : [], changes: 0};
    } else if (action === "run") {
      const {results, meta} = await statement.run();
      result = {rows: results, changes: meta.changes, "last-row-id": meta.last_row_id};
    } else {
      throw new Error("Unknown D1 action: " + action);
    }
    process.stdout.write(JSON.stringify(result) + "\n");
  }
} finally {
  await mf.dispose();
}
