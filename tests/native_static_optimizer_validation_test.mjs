import assert from "node:assert/strict";
import {test} from "node:test";
import {compareImports} from "../build/native_static_optimizer_validation.mjs";

const clock = {module: "host", name: "clock", kind: "function"};
const uri = {module: "host", name: "uri", kind: "function"};
const memory = {module: "host", name: "memory", kind: "memory"};
const dispatch = {module: "dynamic", name: "call_encoded", kind: "function"};

test("allows only removal of ordinary function imports", () => {
  const before = [clock, uri, memory, dispatch];
  assert.deepEqual(compareImports(before, [clock, memory, dispatch]), [uri]);
  assert.throws(() => compareImports(before, [clock, uri, dispatch]), /removed required import/);
  assert.throws(() => compareImports(before, [clock, uri, memory]), /removed required import/);
  assert.throws(() => compareImports(before, [uri, clock, memory, dispatch]));
  assert.throws(() => compareImports([clock], [clock, uri]), /added or reordered imports/);
});
