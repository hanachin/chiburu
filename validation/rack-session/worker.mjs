import {createRequire} from "node:module";
import {join} from "node:path";
import {readFile} from "node:fs/promises";

// Exercise the Worker binding and Web Crypto on workerd. Share the same
// compiled module and the same instance across all requests.
export async function worker(dir, secret) {
  const require = createRequire(new URL("../../examples/articles-api/package.json", import.meta.url));
  const {Miniflare, convertV4MiniflareOptions} = require("miniflare");
  return new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", cf: false, compatibilityDate: "2026-10-30",
    compatibilityFlags: ["wasm_esm_integration_builtins"],
    bindings: {SESSION_SECRET: secret},
    modulesRoot: dir,
    modules: [
      {type: "ESModule", path: join(dir, "worker.mjs"), contents: `
        import wasm from "./app.wasm";
        import {instantiate} from "./app.mjs";
        const app = await instantiate(wasm);
        export default {fetch(request, env) {
          return app.fetch(request, {bindings: {sessionSecret: env.SESSION_SECRET}});
        }};
      `},
      {type: "ESModule", path: join(dir, "app.mjs"), contents: await readFile(join(dir, "app.mjs"), "utf8")},
      {type: "CompiledWasm", path: join(dir, "app.wasm"), contents: await readFile(join(dir, "app.wasm"))},
    ],
  }));
}
