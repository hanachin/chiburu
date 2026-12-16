import assert from "node:assert/strict";
import fs from "node:fs";
import {pathToFileURL} from "node:url";

function sameImport(a, b) {
  return b && a.module === b.module && a.name === b.name && a.kind === b.kind;
}

export function compareImports(before, after) {
  // Binaryen can discard an unused immutable string or group globals
  // separately from functions. Match constants by their literal bytes.
  const constant = i => i.kind === "global" && i.module === "wasm:js/string-constants";
  const available = new Set(before.filter(constant).map(i => i.name));
  for (const item of after.filter(constant)) assert.ok(available.delete(item.name), "unexpected string constant");
  before = before.filter(i => !constant(i));
  after = after.filter(i => !constant(i));
  const removed = [];
  let index = 0;
  for (const item of before) {
    if (sameImport(item, after[index])) {
      index++;
      continue;
    }
    assert(item.kind === "function" && item.module !== "dynamic",
      `optimizer removed required import ${item.module}.${item.name}`);
    removed.push(item);
  }
  assert.equal(index, after.length, "optimizer added or reordered imports");
  return removed;
}

export function validateOptimizerInterfaces(before, after, removedExports = []) {
  const kept = WebAssembly.Module.exports(before).filter(item => !removedExports.includes(item.name));
  assert.deepEqual(WebAssembly.Module.exports(after), kept);
  return compareImports(WebAssembly.Module.imports(before), WebAssembly.Module.imports(after));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [before, after] = process.argv.slice(2, 4).map(file => new WebAssembly.Module(fs.readFileSync(file)));
  const markers = process.argv[4] === "--sealed"
    ? WebAssembly.Module.exports(before)
        .filter(e => e.kind === "global" && e.name.startsWith("__chiburu_global:"))
        .map(e => e.name)
    : [];
  const removed = validateOptimizerInterfaces(before, after, markers);
  console.log(JSON.stringify({
    valid: true,
    imports_and_exports_unchanged: markers.length === 0 &&
      WebAssembly.Module.imports(before).length === WebAssembly.Module.imports(after).length && !removed.length,
    removed_function_imports: removed,
    request_execution_used: false,
  }));
}
