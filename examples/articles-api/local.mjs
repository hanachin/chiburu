import {readFile} from "node:fs/promises";
import {basename, join} from "node:path";
import {fileURLToPath} from "node:url";
import {Miniflare} from "miniflare";

const root = new URL("./", import.meta.url);
const moduleFiles = {
  "worker.mjs": "esm",
  "same-origin.mjs": "esm",
  "build/static/release/app.mjs": "esm",
  "build/static/release/app.wasm": "wasm",
};

export async function startArticlesAPI({port = 0, persistencePath, releaseDirectory} = {}) {
  const modules = {};
  for (const [path, type] of Object.entries(moduleFiles)) {
    const source = releaseDirectory && path.startsWith("build/")
      ? join(releaseDirectory, basename(path)) : new URL(path, root);
    const data = await readFile(source);
    modules[path] = {type, contents: type === "wasm" ? new Uint8Array(data) : data.toString("utf8")};
  }

  const mf = new Miniflare({
    cf: false, host: "127.0.0.1", port, resourcePersistencePath: persistencePath,
    workers: [{config: {
      name: "chiburu-articles-api",
      compatibilityDate: "2026-10-30",
      compatibilityFlags: ["wasm_esm_integration_builtins"],
      env: {DB: {type: "d1", name: "articles", id: "00000000-0000-4000-8000-000000000001"}},
      manifest: {mainModule: "worker.mjs", modulesRoot: fileURLToPath(root), modules},
    }}],
  });
  try {
    const db = await mf.getD1Database("DB");
    const schema = await readFile(new URL("migrations/0001_create_posts.sql", root), "utf8");
    await db.exec(schema.trim().replaceAll("\n", " "));
    return {url: await mf.ready, close: () => mf.dispose()};
  } catch (error) {
    await mf.dispose();
    throw error;
  }
}
