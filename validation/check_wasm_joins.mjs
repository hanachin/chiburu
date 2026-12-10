// Compare values, traps, and writes that occur before a trap.
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {mkdtempSync, readFileSync, rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {fileURLToPath} from "node:url";

const [assembler, compiler] = process.argv.slice(2);
const dir = mkdtempSync(join(tmpdir(), "chiburu-wasm-joins-"));
const source = fileURLToPath(new URL("./wasm-joins.wat", import.meta.url));

function observe(app, cond, x, y) {
  const memory = new Int32Array(app.memory.buffer);
  memory[0] = 424242;
  let result;
  try {
    result = app.run(cond, x, y);
  } catch (error) {
    assert.ok(error instanceof WebAssembly.RuntimeError);
    result = error.message;
  }
  return {result, stored: memory[0]};
}

try {
  const before = join(dir, "before.wasm");
  const after = join(dir, "after.wasm");
  execFileSync(assembler, [source, before]);
  const report = JSON.parse(execFileSync(compiler, ["--compact-wasm-joins", before, after]));
  for (const name of ["equal_arguments", "typed_tails", "unwind_drops"]) {
    assert.ok(report.stages.some(stage => stage.name === name && stage.accepted), name);
  }
  const instances = await Promise.all([before, after].map(async file =>
    (await WebAssembly.instantiate(readFileSync(file))).instance.exports));
  const values = [-2147483648, -7, -1, 0, 1, 5, 2147483647];
  let cases = 0, traps = 0;
  for (let cond = 0; cond < 16; cond++) {
    for (const x of values) {
      for (const y of values) {
        const expected = observe(instances[0], cond, x, y);
        assert.deepEqual(observe(instances[1], cond, x, y), expected, JSON.stringify([cond, x, y]));
        cases++;
        if (typeof expected.result === "string") traps++;
      }
    }
  }
  const observeUnwind = ({unwind, memory}, x, address) => {
    let result;
    try { result = unwind(x, address); }
    catch (error) { assert.ok(error instanceof WebAssembly.RuntimeError); result = error.message; }
    return [result, new Int32Array(memory.buffer)[0]];
  };
  let unwinds = 0;
  for (const x of values) {
    for (const address of [0, 4, 65535, -1]) {
      assert.deepEqual(observeUnwind(instances[0], x, address), observeUnwind(instances[1], x, address));
      unwinds++;
    }
  }
  assert.equal(traps, 128);
  console.log(`${cases} Wasm join cases matched, including ${traps} traps. ${unwinds} stack unwind cases matched.`);
} finally {
  rmSync(dir, {recursive: true, force: true});
}
