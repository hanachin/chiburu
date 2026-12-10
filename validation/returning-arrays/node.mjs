import {readFile} from 'node:fs/promises';
import {pathToFileURL} from 'node:url';
import path from 'node:path';
import {verify} from './check.mjs';
const root = path.resolve(process.argv[2] ?? ".");
const cases = JSON.parse(await readFile(path.join(root, "cases.json")));
for (const [name, inputs] of Object.entries(cases)) {
  const dir = path.join(root, name === 'app' ? 'rack' : name, 'static/release');
  const release = JSON.parse(await readFile(path.join(dir, "release.json")));
  if (release.execution_backend !== "aot-with-vm") throw new Error("Expected AOT with VM calls");
  const {instantiate: instantiateFull} = await import(pathToFileURL(path.join(dir, release.array_provider_runtime)));
  const {instantiate} = await import(pathToFileURL(path.join(dir, 'app.mjs')));
  const module = async file => WebAssembly.compile(await readFile(path.join(dir, file)));
  const result = await verify({name, cases: inputs, instantiate, instantiateFull,
    primary: await module('app.wasm'), full: await module('full.wasm')});
  console.log(JSON.stringify(result));
}
