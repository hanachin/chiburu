// Compare values, traps, and writes that occur before a trap.
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs";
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

// Keep the differing operations sparse, with enough common code to share.
// Each target leaves a visible write, including division before a trap.
async function checkSharing(before, after, values) {
  const wat = join(dir, "sharing.wat");
  const operations = ["i32.add", "i32.sub", "i32.div_s"];
  const targets = operations.map((op, i) => `
    (func (param i32 i32) (result i32)
      i32.const 0 i32.const ${i + 1} i32.store
      local.get 0 local.get 1 ${op})`);
  const bodies = operations.map((_, i) => `
    (func (export "f${i}") (param i32 i32) (result i32) (local i32)
      local.get 0 local.get 1 call ${i} local.set 2
      local.get 2 i32.const ${11 + i} i32.xor
      ${"i32.const 17 i32.mul ".repeat(48)})`);
  const payload = "i32.const 7 i64.const 42";
  const exits = Array.from({length: 6}, (_, i) => `
    local.get 0 i32.const ${i} i32.eq if
      ${i % 2 ? "call 6" : payload} br 1
    end`);
  writeFileSync(wat, `(module
    (type (func (param i32 i32) (result i32)))
    (memory (export "memory") 1)
    (table 3 funcref) (elem (i32.const 0) 3 4 5)
    ${targets.join("")} ${bodies.join("")}
    (func (result i32 i64) ${payload})
    (func (result i32 i64) i32.const 0 i32.const 91 i32.store ${payload})
    (func (export "run") (param i32 i32 i32) (result i32)
      local.get 1 local.get 2 local.get 0 call_indirect (type 0))
    (func (export "direct") (param i32 i32) (result i32)
      local.get 0 local.get 1 call 5)
    (func (export "exit") (param i32) (result i32 i64)
      block (result i32 i64)
        ${exits.join("")}
        local.get 0 i32.const 6 i32.eq if call 7 br 1 end
        block (result i32 i64)
          i32.const 13 i64.const 81 local.get 0 i32.const 7 i32.sub br_table 0 1 2
        end
      end)
    (func (export "guard") (param i32) (result i32)
      block
        block
          local.get 0 if i32.const 0 i32.const 92 i32.store br 1 end
          br 1
        end
        block
          i32.const 9 local.get 0 br_if 0 br 1
        end
        i32.const 0 i32.const 93 i32.store
      end
      i32.const 0 i32.load)
    (func (result i32) i32.const 0 i32.const 55 i32.store i32.const 7)
    (func (export "arms") (param i32) (result i32)
      block (result i32)
        block
          local.get 0 if (result i32) br 1 else call 12 end br 1
        end
        block
          local.get 0 i32.const 1 i32.eq if br 1 end
          local.get 0 i32.const 2 i32.ne if br 1 end
          br 0
        end
        i32.const 3
      end))`);
  execFileSync(assembler, [wat, before]);
  const report = JSON.parse(execFileSync(compiler, ["--compact-wasm-joins", before, after]));
  for (const name of ["shared_exits", "shared_variants"]) {
    assert.ok(report.stages.some(stage => stage.name === name && stage.accepted), name);
  }
  const exitsReport = report.stages.find(stage => stage.name === "shared_exits").detail;
  for (const stat of ["sites", "tests", "branches", "blocks", "arms"]) {
    assert.ok(exitsReport[stat] > 0, stat);
  }
  const [original, optimized] = await Promise.all([before, after].map(async file =>
    (await WebAssembly.instantiate(readFileSync(file))).instance.exports));
  for (const cond of [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, -1]) {
    for (const name of ["exit", "guard", "arms"]) {
      const check = app => {
        const memory = new Int32Array(app.memory.buffer);
        memory[0] = 0;
        return [app[name](cond), memory[0]];
      };
      assert.deepEqual(check(optimized), check(original));
    }
  }
  for (const cond of [0, 1, 2]) {
    for (const x of values) {
      for (const y of values) {
        const expected = observe(original, cond, x, y);
        assert.deepEqual(observe(optimized, cond, x, y), expected);
        for (const name of cond === 2 ? ["f2", "direct"] : ["f" + cond]) {
          const via = app => observe({memory: app.memory, run: (_, a, b) => app[name](a, b)}, cond, x, y);
          assert.deepEqual(via(optimized), expected);
        }
      }
    }
  }
}

// An early exit can bypass a write, carry an earlier write out of the
// region, or discard a partial stack. Ordinary completion returns a pair.
async function checkRegions(before, after) {
  const wat = join(dir, "regions.wat");
  const bodies = Array.from({length: 8}, (_, i) => {
    const tmp = 3 + i;
    const extra = i % 2;
    return `
      (func (export "region${i}") (param i32 i32 i32) (result i32 i64 i32)
        (local ${"i32 ".repeat(i + 1)})
        local.get 1 local.set ${tmp}
        block (result i32 i64)
          block
            ${extra ? "block" : ""}
            block
              i32.const 99
              local.get 0 i32.eqz br_if 0
              local.get 1 i32.const ${11 + i} i32.add local.set ${tmp}
              i32.const 0 local.get ${tmp} i32.store
              local.get 0 i32.const 1 i32.eq br_if ${1 + extra}
              local.get 0 i32.const 2 i32.eq if
                local.get ${tmp} i32.const 5 i32.mul local.set ${tmp}
                br 1
              end
              local.get ${tmp} local.get 2 i32.div_s local.tee ${tmp}
              local.get 1 if (result i64) i64.const 9 else i64.const -42 end
              br ${2 + extra}
            end
            local.get ${tmp} i64.const 23 br ${1 + extra}
            ${extra ? "end" : ""}
          end
          local.get ${tmp} i64.const 17
        end
        local.get ${tmp})`;
  });
  const loops = Array.from({length: 6}, (_, i) => `
    (func (export "loop${i}") (param i32 i32) (result i32) (local ${"i32 ".repeat(i + 1)})
      block
        loop
          local.get 0 i32.eqz br_if 1
          local.get 1 i32.const ${i + 2} i32.mul local.set ${i + 2}
          local.get ${i + 2} i32.const 77 i32.xor local.set 1
          i32.const 0 local.get 1 i32.store
          local.get 0 i32.const 1 i32.sub local.tee 0 br_if 0
          i32.const 23 local.set 1
        end
      end
      local.get 1)`);
  const returns = Array.from({length: 12}, (_, i) => `
    local.get 0 i32.const ${i} i32.eq if
      i32.const 0 i32.const ${i} i32.store
      i32.const 11 i64.const 34 return
    end`);
  writeFileSync(wat, `(module
    (memory (export "memory") 1)
    ${bodies.join("")} ${loops.join("")}
    (func (export "returns") (param i32) (result i32 i64)
      ${returns.join("")}
      block (result i32 i64)
        i32.const 11 i64.const 33 local.get 0 i32.const 12 i32.sub br_table 0 1
      end
      drop i64.const 44))`);
  execFileSync(assembler, [wat, before]);
  const {stages} = JSON.parse(execFileSync(compiler, ["--compact-wasm-joins", before, after]));
  assert.ok(stages.some(s => s.name === "shared_exits" && s.detail.sites >= 12 && s.accepted));
  assert.ok(stages.some(s => s.name === "shared_regions" && s.detail.external_exits >= 2 && s.accepted));
  const [a, b] = await Promise.all([before, after].map(async file =>
    (await WebAssembly.instantiate(readFileSync(file))).instance.exports));
  for (let i = 0; i < 8; i++) {
    for (const cond of [0, 1, 2, 3]) {
      for (const x of [0, 100]) {
        for (const y of [0, -3]) {
          const check = app => observe({memory: app.memory, run: app["region" + i]}, cond, x, y);
          assert.deepEqual(check(b), check(a));
        }
      }
    }
  }
  for (let i = 0; i < 6; i++) {
    for (const count of [0, 1, 3, 11]) {
      const check = app => observe({memory: app.memory, run: app["loop" + i]}, count, 5);
      assert.deepEqual(check(b), check(a));
    }
  }
  for (let i = -1; i <= 13; i++) {
    const check = app => observe({memory: app.memory, run: app.returns}, i);
    assert.deepEqual(check(b), check(a));
  }
}

// Exercise the actual GC lowering as well as the scalar Wasm. Calls made
// from wit_call must start from zero, even on a reused RubyState.
async function checkFrames(before, after) {
  const wat = join(dir, "frames.wat");
  const fields = Array.from({length: 48}, (_, i) => i + 1);
  const types = fields.map(() => "i32").join(" ");
  const read = fields.map(i => `local.get ${i}`).join(" ");
  const write = fields.toReversed().map(i => `local.set ${i}`).join(" ");
  const zeroLocal = "local.get 2 ".repeat(fields.length);
  const literals = "i32.const 0 ".repeat(fields.length);
  const discard = "drop ".repeat(fields.length);
  // Vary how the fresh calls produce zeros so they remain separate sites.
  // Field 1 benefits from sharing. The extra reads of field 48 cost more
  // than forwarding it as a scalar across these calls.
  const fresh = Array.from({length: 6}, (_, bit) => {
    const args = fields.map(n => (n & (1 << bit)) ? "local.get 2" : "i32.const 0");
    return `local.get 0 ${args.join(" ")} call 0 ${discard} drop`;
  });
  const group = [2, 3, 4, 5, 6, 7];
  const save = group.map(i => `local.set ${i}`).join(" ");
  const load = group.map(i => `local.get ${i}`).join(" ");
  const fold = "i32.sub i32.mul i32.add i32.xor i32.sub";
  writeFileSync(wat, `(module
    (memory 1 1024)
    (global (export "__chiburu_global:heap") (mut i32) (i32.const 1024))
    (global (export "__chiburu_global:used") (mut i32) (i32.const 0))
    (func (param i32 ${types}) (result i32 ${types})
      local.get 1 i32.const 7 i32.add local.set 1
      local.get 48 i32.const 13 i32.add
      local.get 48 i32.const 3 i32.shr_u i32.xor
      local.get 48 i32.const 1 i32.shl i32.add
      local.get 48 i32.const 17 i32.shr_u i32.xor local.set 48
      local.get 0 call 2 ${save}
      ${load} ${fold} local.set 8
      local.get 1 call 2 ${save}
      local.get 0 if
        local.get 0 i32.const 1 i32.sub ${read} call 0 ${write} drop
      end
      ${load} ${fold} local.get 8 i32.sub
      local.get 1 local.get 48 i32.add i32.xor ${read})
    (func (export "wit_call") (param i32 i32) (result i32 i32 i32) (local i32)
      ${fresh.join("\n")}
      local.get 0 ${zeroLocal} call 0 ${discard}
      local.get 1 ${literals} call 0 ${discard}
      i32.const 0)
    (func (param i32) (result i32 i32 i32 i32 i32 i32)
      local.get 0 i32.const 3 i32.const 5 i32.const 7 i32.const 11 i32.const 13))`);
  execFileSync(assembler, [wat, before]);
  const lines = execFileSync(compiler, ["--optimizer-trial", before], {
    input: JSON.stringify(["finish", after]) + "\n",
    env: {...process.env, CHIBURU_REQUEST_GC: "1"},
  }).toString().trim().split("\n");
  const {report} = JSON.parse(lines.at(-1));
  assert.equal(report.call_frames?.accepted, true);
  assert.equal(report.call_frames.projected_parameters, fields.length - 1);
  assert.ok(report.call_frames.transfer_sites >= 4);
  const unused = () => assert.fail("unexpected frame transfer");
  const imports = {"chiburu:frame/v1": {getInt32: unused, setInt32: unused, getUint8: unused, setUint8: unused}};
  const [original, optimized] = await Promise.all([before, after].map(async file =>
    (await WebAssembly.instantiate(readFileSync(file), imports)).instance.exports));
  const state = optimized.new_ruby_state();
  for (const [x, y] of [[0, 3], [7, 12], [12, 0], [3, 3], [0, 0]]) {
    assert.deepEqual(optimized.wit_call(x, y, state, null), original.wit_call(x, y));
  }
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
  await checkSharing(before, after, values);
  await checkRegions(before, after);
  await checkFrames(before, after);
  console.log(`${cases} Wasm join cases matched, including ${traps} traps. ${unwinds} stack unwind cases matched.`);
} finally {
  rmSync(dir, {recursive: true, force: true});
}
