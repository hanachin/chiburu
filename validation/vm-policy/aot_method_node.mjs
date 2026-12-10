import {readFile} from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {checkAotMethods} from "./aot_method_check.mjs";

const release = path.resolve(process.argv[2]);
const asset = file => path.join(release, file);
const manifest = JSON.parse(await readFile(asset("release.json")));
const [{instantiate}, {instantiate: instantiateFull}, primary, full, cases] = await Promise.all([
  import(pathToFileURL(asset("app.mjs"))),
  import(pathToFileURL(asset(manifest.operation_provider_runtime))),
  readFile(asset("app.wasm")).then(WebAssembly.compile),
  readFile(asset("full.wasm")).then(WebAssembly.compile),
  readFile(new URL("aot_method_cases.json", import.meta.url)).then(JSON.parse),
]);
console.log(JSON.stringify(await checkAotMethods({manifest, primary, full, instantiate, instantiateFull, cases})));
