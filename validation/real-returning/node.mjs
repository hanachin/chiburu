import fs from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {verify} from "./check.mjs";
import {createHash} from "node:crypto";

const dir = path.resolve(process.argv[2]);
const vmEntry = createHash("sha256").update("host/uri-runtime.mjs").digest("hex").slice(0, 16);
const {instantiate: instantiateFull} = await import(pathToFileURL(path.join(dir, "vm", vmEntry + ".mjs")));
const {instantiate} = await import(pathToFileURL(path.join(dir,"app.mjs")));
const [main, fullBytes] = await Promise.all([WebAssembly.compile(await fs.readFile(path.join(dir,"app.wasm"))), fs.readFile(path.join(dir,"full.wasm"))]);
const summary = await verify(main, await WebAssembly.compile(fullBytes), instantiate, instantiateFull);
// Exercise the default loader, including failure eviction and shared compilation.
const originalFetch = globalThis.fetch;
let reads = 0;
try {
  globalThis.fetch = async url => {
    if (url.href !== pathToFileURL(path.join(dir,"full.wasm")).href) throw Error("wrong provider URL");
    return ++reads === 1 ? new Response("", {status:503}) : new Response(fullBytes);
  };
  const run = async writes => {
    const app = await instantiate(main, {services:{stdio:{write(b) {writes.push(new TextDecoder().decode(b));return {ok:b.length};}}}});
    return app.call({PATH_INFO:"/abc", HTTP_X_FIRST:"reverse", HTTP_X_SECOND:"reverse"});
  };
  const writes = [];
  let rejected = false;
  try {await run(writes);} catch {rejected = true;}
  if (!rejected || writes.join() !== "prefix" || reads !== 1) throw Error("failed request replayed");
  const results = await Promise.all([run([]),run([])]);
  if (reads !== 2 || results.some(r => r.status !== 201)) throw Error("default provider retry or sharing failed");
} finally {globalThis.fetch = originalFetch;}
console.log(JSON.stringify({...summary,default_fetch_retry:true,shared_compilation:true}));
