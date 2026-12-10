// Validate the optimizer boundary without instantiating or running the module.
import fs from 'node:fs';
import assert from 'node:assert/strict';
const [before,after]=process.argv.slice(2).map(p=>new WebAssembly.Module(fs.readFileSync(p)));
assert.deepEqual(WebAssembly.Module.imports(after),WebAssembly.Module.imports(before));
assert.deepEqual(WebAssembly.Module.exports(after),WebAssembly.Module.exports(before));
console.log(JSON.stringify({valid:true,imports_and_exports_unchanged:true,request_execution_used:false}));
