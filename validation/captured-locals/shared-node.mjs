import fs from 'node:fs/promises';
import {verifyShared} from './shared-verify.mjs';
const read = name => fs.readFile(new URL(name,import.meta.url));
const caller = await WebAssembly.compile(await read('shared-caller.wasm'));
let compiled;
const load = () => compiled ??= read('shared-vm.wasm').then(b => WebAssembly.compile(b));
const data = await Promise.all(['layout.json','plan.json','application.json','cases.json'].map(async n => JSON.parse(await read(n))));
console.log(JSON.stringify(await verifyShared(caller,load,...data)));
