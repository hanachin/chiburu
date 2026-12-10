import fs from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {verify} from "./check.mjs";

const [release, casesFile] = process.argv.slice(2);
const asset = name => path.resolve(release, name);
const manifest = JSON.parse(await fs.readFile(asset("release.json")));
if (manifest.execution_backend !== "aot-with-vm" || !manifest.rescue_site || manifest.request_replay) {
  throw Error("expected returning VM rescue release");
}
const module = async name => WebAssembly.compile(await fs.readFile(asset(name)));
const [api, runtime, primary, full, cases] = await Promise.all([
  import(pathToFileURL(asset("app.mjs"))),
  import(pathToFileURL(asset(manifest.array_provider_runtime))),
  module("app.wasm"), module("full.wasm"),
  fs.readFile(casesFile, "utf8").then(JSON.parse),
]);
console.log(JSON.stringify(await verify({
  instantiate: api.instantiate, instantiateFull: runtime.instantiate, primary, full, cases,
})));
