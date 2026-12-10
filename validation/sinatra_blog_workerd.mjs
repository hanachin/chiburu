import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {createRequire} from "node:module";
import {join} from "node:path";

export async function createWorkerdHarness(directory, bytes, schema) {
  const require = createRequire(new URL("../examples/sinatra-blog/package.json", import.meta.url));
  const {Miniflare} = require("miniflare");
  const {manifest, access, ...config} = JSON.parse(await readFile(join(directory, "worker.config.json"), "utf8"));
  const origin = config.env?.ADMIN_ORIGIN?.value;
  assert.ok(origin && access?.dev, "Build the blog with cf build --mode local-access");

  const modulesRoot = join(directory, "bundle");
  const entries = Object.entries(manifest.modules).map(([path, {type}]) => [path, type]);
  if (!entries.some(([path]) => path === manifest.mainModule)) entries.unshift([manifest.mainModule, "esm"]);
  const modules = {};
  let wasmModules = 0;
  for (const [path, type] of entries) {
    const contents = await readFile(join(modulesRoot, path));
    if (type === "wasm") {
      assert.ok(contents.equals(bytes), "Cloudflare bundle Wasm differs from the AOT release");
      wasmModules++;
    }
    modules[path] = {type, contents: type === "wasm" ? new Uint8Array(contents) : contents.toString("utf8")};
  }
  assert.equal(wasmModules, 1);

  const start = (settings) => new Miniflare({
    host: "127.0.0.1", cf: false,
    workers: [{config: {...settings, manifest: {mainModule: manifest.mainModule, modulesRoot, modules}}}],
  });
  const authenticated = start({...config, access});
  let anonymous;
  const close = () => Promise.all([authenticated.dispose(), anonymous?.dispose()]);
  try {
    const database = await authenticated.getD1Database("DB");
    await database.exec(schema.trim().replaceAll("\n", " "));
    anonymous = start(config);
    return {
      origin, close,
      fetch(url, options, editor) {
        // The public routes and editor share the seeded database. Anonymous
        // admin requests should stop at Access, before reaching the database.
        const runtime = !editor && new URL(url).pathname.startsWith("/admin/") ? anonymous : authenticated;
        return runtime.dispatchFetch(url, options);
      },
      async first(sql, ...params) {
        const statement = database.prepare(sql);
        return (params.length ? statement.bind(...params) : statement).first();
      },
    };
  } catch (error) {
    await close();
    throw error;
  }
}
