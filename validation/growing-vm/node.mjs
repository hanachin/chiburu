import fs from 'node:fs/promises';
import {verify} from './check.mjs';
import {instantiate} from './release/app.mjs';
import {instantiate as instantiateFull} from './release/vm/d25b922b5b7b857b.mjs';
const read = name => fs.readFile(new URL(name,import.meta.url));
const wasm = name => read(name).then(b=>WebAssembly.compile(b));
const [main,full,arrayAot,arrayVM,cases,contract]=await Promise.all([wasm('release/app.wasm'),wasm('release/full.wasm'),
  wasm('array-aot.wasm'),wasm('array-vm.wasm'),read('cases.json').then(b=>JSON.parse(b)),read('application.json').then(b=>JSON.parse(b))]);
console.log(JSON.stringify(await verify({main,full,arrayAot,arrayVM,instantiate,instantiateFull,cases,contract})));
