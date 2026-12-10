import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const release = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(release, "app.mjs")));
const app = await instantiate(await readFile(join(release, "app.wasm")));
const keys = Array.from({length: 16}, (_, i) => "x-feature-" + i);
for (const path of ["/", "/rewrite", "/raise"]) {
  for (const mask of [0, 1, 0x8000, 0x5555, 0xaaaa, 0xffff]) {
    const headers = Object.fromEntries(keys.flatMap((k, i) => mask & (1 << i) ? [[k, "on"]] : []));
    const response = await app.fetch(new Request("https://worker.example" + path, {headers}));
    assert.equal(response.status, path === "/raise" ? 409 : 200);
    assert.equal(await response.text(), path === "/raise" ? "stopped" : "ok");
    const expected = keys.filter((_, i) => path !== "/raise" && ((mask & (1 << i)) || (path === "/rewrite" && i === 3)));
    assert.deepEqual(keys.filter(k => response.headers.get(k) === "yes"), expected);
  }
}
