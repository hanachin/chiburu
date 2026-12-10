import {readFile} from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {verifyEntryFallback} from "./check.mjs";

const root = path.resolve(process.argv[2]);
const release = JSON.parse(await readFile(path.join(root, "release.json")));
const {instantiate} = await import(pathToFileURL(path.join(root, "app.mjs")));
const primary = await WebAssembly.compile(await readFile(path.join(root, "app.wasm")));
for (const row of await verifyEntryFallback({instantiate, primary, release})) {
  console.log(JSON.stringify(row));
}
