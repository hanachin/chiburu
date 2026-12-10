import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";

function initialMemory(path) {
  const module = new WebAssembly.Module(readFileSync(path));
  const imports = {};
  for (const { module: namespace, name, kind } of WebAssembly.Module.imports(module)) {
    assert.equal(kind, "function");
    (imports[namespace] ??= {})[name] = () => {
      throw new Error(`Unexpected host call during initialization: ${namespace}/${name}`);
    };
  }
  return Buffer.from(new WebAssembly.Instance(module, imports).exports.memory.buffer);
}

assert.equal(process.argv.length, 4);
const [before, after] = process.argv.slice(2).map(initialMemory);
assert.deepEqual(after, before);
console.log(JSON.stringify({
  passed: true,
  bytes: after.length,
  sha256: createHash("sha256").update(after).digest("hex"),
}));
