import assert from "node:assert/strict";
import fs from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";

const [release, input, reference] = process.argv.slice(2);
const {instantiate} = await import(pathToFileURL(path.join(release, "app.mjs")));
const recipe = JSON.parse(await fs.readFile(path.join(release, "release.json")));
const wasm = await fs.readFile(path.join(release, "app.wasm"));
const rows = JSON.parse(await fs.readFile(input));
const hex = value => Buffer.from(value).toString("hex");
const word = n => {
  const bytes = Buffer.alloc(4);
  bytes.writeUInt32LE(n);
  return bytes;
};
const chunk = value => [word(value.length), value];
if (recipe.execution_backend === "static-aot") {
  const expected = JSON.parse(await fs.readFile(reference));
  let loads = 0;
  for (const [index, row] of rows.entries()) {
    let calls = 0;
    const now = () => {
      const next = row.host[calls++];
      if (Object.hasOwn(next, "error")) return {err: next.error};
      const reply = Buffer.from(next.hex, "hex");
      return {ok: {seconds: reply.readBigInt64LE(0), nanoseconds: reply.readUInt32LE(8)}};
    };
    const app = await instantiate(wasm, {loadFullVM: () => ++loads, services: {timestamp: {now}}});
    const fields = row.fields?.flatMap(([key, value]) => [
      ...chunk(Buffer.from(key, "hex")), ...chunk(Buffer.from(value, "hex")),
    ]);
    const request = row.raw_hex !== undefined ? Buffer.from(row.raw_hex, "hex") :
      Buffer.concat([word(row.fields?.length ?? 0), ...(fields ?? []), ...chunk(Buffer.from(row.body ?? "", "hex"))]);
    assert.equal(row.id, expected[index].id);
    if (expected[index].status !== 0) {
      await assert.rejects(() => app.callBytes(request));
    } else {
      assert.equal(hex(await app.callBytes(request)), expected[index].hex);
    }
    assert.equal(calls, expected[index].calls?.length ?? 0);
  }
  assert.equal(loads, 0);
} else {
  const referenceModule = await WebAssembly.compile(await fs.readFile(reference));
  const provider = await fs.readFile(path.join(release, "full.wasm"));
  for (const row of rows) {
    const events = [];
    let loads = 0;
    const app = await instantiate(wasm, {
      loadFullVM: async () => {
        loads++;
        return provider;
      },
      services: {stdio: {write: bytes => { events.push(hex(bytes)); return {ok: bytes.length}; }}},
    });
    const request = Buffer.from(row.request, "hex");
    if (row.expected.status) {
      await assert.rejects(() => app.callBytes(request));
    } else {
      assert.equal(hex(await app.callBytes(request)), row.expected.bytes);
    }
    assert.deepEqual(events, row.expected.events.filter(row => row[0] === "write").map(row => row[1]));
    assert.equal(loads, Number(row.returns.length > 0));

    let old;
    let callIndex = 0;
    const oldEvents = [];
    const args = (site, rp, rn, re, sp, sn, se) => {
      const memory = old.memory.buffer;
      const operation = ["dynamic", site, hex(new Uint8Array(memory, rp, rn)), re,
        sp ? hex(new Uint8Array(memory, sp, sn)) : null, se];
      const observed = row.expected.events.filter(row => row[0] === "dynamic")[callIndex];
      assert.deepEqual(operation, observed, "reference operation arguments");
      const answer = row.returns[callIndex++];
      if (answer.status) return [answer.status, 0, 0, 0];
      const bytes = Buffer.from(answer.result, "hex");
      const p = old.alloc_input(bytes.length);
      new Uint8Array(old.memory.buffer, p, bytes.length).set(bytes);
      return [0, p, bytes.length, answer.mode];
    };
    old = (await WebAssembly.instantiate(referenceModule, {
      host: {write: (p, n) => { oldEvents.push(hex(new Uint8Array(old.memory.buffer, p, n))); return 0; }},
      dynamic: {call_encoded: args, call: (site, rp, rn, sp, sn) => args(site, rp, rn, 0, sp, sn, 0).slice(0, 3)},
    })).exports;
    const p = old.alloc_input(request.length);
    new Uint8Array(old.memory.buffer, p, request.length).set(request);
    const [status, q, n] = old.wit_call(p, request.length);
    assert.equal(status, row.expected.status);
    if (!status) assert.equal(hex(new Uint8Array(old.memory.buffer, q, n)), row.expected.bytes);
    assert.deepEqual(oldEvents, events);
    assert.equal(callIndex, row.returns.length);
  }
}
console.log(JSON.stringify({cases: rows.length}));
