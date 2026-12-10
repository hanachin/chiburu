import assert from "node:assert/strict";
import {AsyncLocalStorage} from "node:async_hooks";
import {createHash} from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";

const [casesPath, oraclePath, releaseDir, comparisonPath, outputPath] = process.argv.slice(2);
if (!outputPath) {
  throw new Error("Usage: entry-check.mjs cases.json cruby.json release-dir comparison.json report.json");
}
const json = async file => JSON.parse(await fs.readFile(file, "utf8"));
const asset = name => path.resolve(releaseDir, name);
const hash = bytes => createHash("sha256").update(bytes).digest("hex");
const [cases, oracle, manifest, comparison] = await Promise.all([
  json(casesPath), json(oraclePath), json(asset("release.json")), json(comparisonPath),
]);
assert.equal(manifest.execution_backend, "entry-dispatch");
assert.equal(manifest.prepared_sha256, comparison.summary.prepared_sha256);
assert.equal(manifest.entry_fallback, false);
assert.equal(manifest.request_replay, false);

const entryBytes = await fs.readFile(asset("app.wasm"));
assert.equal(hash(entryBytes), manifest.wasm_sha256);
assert.equal(hash(await fs.readFile(asset("app.mjs"))), manifest.js_sha256);
const {instantiate} = await import(pathToFileURL(asset("app.mjs")));
const primary = await WebAssembly.compile(entryBytes);
const decoder = new TextDecoder();
function useVM({fields}) {
  return fields.some(({name, value}) =>
    name === "HTTP_FORWARDED" || name === "HTTP_REFERER" || name.startsWith("HTTP_X_FORWARDED_") ||
    (name === "CONTENT_TYPE" && decoder.decode(value).startsWith("application/x-www-form-urlencoded")));
}

const context = new AsyncLocalStorage();
const record = value => context.getStore().push(value);
const {seconds, nanoseconds} = oracle.timestamp ?? {seconds: "1793877600", nanoseconds: 123456000};
const services = {
  time: {
    now() { record("time.now"); return Number(seconds) * 1000 + Math.floor(nanoseconds / 1e6); },
    "local-epoch"(...parts) {
      record("time.local-epoch");
      return Date.UTC(parts[0], parts[1] - 1, ...parts.slice(2)) / 1000;
    },
    "local-offset"() { record("time.local-offset"); return 0; },
    "local-dst"() { record("time.local-dst"); return 0; },
  },
  timestamp: {
    now() { record("timestamp.now"); return {ok: {seconds: BigInt(seconds), nanoseconds}}; },
    "local-offset"() { record("timestamp.local-offset"); return {ok: 0}; },
    "local-dst"() { record("timestamp.local-dst"); return {ok: 0}; },
  },
  stdio: {
    read() { record("stdio.read"); return {ok: new Uint8Array()}; },
    write(bytes) { record("stdio.write"); return {ok: bytes.length}; },
  },
};
let moduleLoads = 0;
const readVM = async () => {
  moduleLoads++;
  const bytes = await fs.readFile(asset(manifest.entry_vm_path));
  assert.equal(hash(bytes), manifest.full_vm_sha256);
  return bytes;
};
let selections = [];
const app = await instantiate(primary, {
  services, loadFullVM: readVM, useVM(request) {
    const selected = useVM(request);
    selections.push(selected);
    return selected;
  },
});
const issue = (runtime, test) => runtime.call(test.env, {
  body: test.body_hex === undefined ? Buffer.from(test.body ?? "") : Buffer.from(test.body_hex, "hex"),
});
const expectedBackend = test => useVM({
  fields: Object.entries(test.env).map(([name, value]) => ({name, value: Buffer.from(value)})),
}) ? "VM" : "AOT";
async function check(runtime, index) {
  const test = cases[index], expected = oracle.rows[index], baseline = comparison.rows[index];
  assert.equal(test.name, expected.name);
  assert.equal(test.name, baseline.name);
  const backend = expectedBackend(test);
  const calls = [];
  const response = await context.run(calls, () => issue(runtime, test));
  assert.deepEqual({
    status: response.status, headers: response.headers, body_hex: Buffer.from(response.body).toString("hex"),
  }, {
    status: expected.status, headers: expected.headers, body_hex: expected.body_hex,
  }, test.name);
  assert.equal(calls.length, backend === "VM" ? baseline.referenceHostCalls : baseline.selectedHostCalls, test.name);
  if (baseline.vm) {
    const effects = backend === "VM" ? baseline.vm.effects : baseline.primary.effects;
    assert.deepEqual(calls, effects.map(effect => effect[0]), test.name);
  }
  return {name: test.name, backend, calls};
}

const defaultApp = await instantiate(primary, {services, loadFullVM: readVM});
await check(defaultApp, 0);
await check(app, 0);
assert.deepEqual(selections, [false]);
assert.equal(moduleLoads, 0);

selections = [];
const warmParallel = cases.map((test, index) => ({index, backend: expectedBackend(test)}));
const firstVM = warmParallel.filter(row => row.backend === "VM").slice(0, 2);
const firstAOT = warmParallel.filter(row => row.backend === "AOT").slice(0, 2);
const coldBatch = [...firstVM, ...firstAOT].map(row => row.index);
const coldRows = await Promise.all(coldBatch.map(index => check(app, index)));
assert.equal(moduleLoads, 1);
assert.deepEqual(selections, coldRows.map(row => row.backend === "VM"));
selections = [];

const rows = [];
for (let i = 0; i < cases.length; i += 4) {
  globalThis.gc?.();
  const group = cases.slice(i, i + 4);
  rows.push(...await Promise.all(group.map((_, offset) => check(app, i + offset))));
}
assert.equal(moduleLoads, 1);
assert.deepEqual(selections, rows.map(row => row.backend === "VM"));
const mixedVMLoads = moduleLoads;

let loadAttempts = 0;
const failure = await instantiate(primary, {
  useVM: () => true,
  services,
  loadFullVM() {
    if (++loadAttempts === 1) return Promise.reject(new Error("intentional VM load failure"));
    return readVM();
  },
});
const loggingCase = rows.findIndex(row => row.calls.includes("stdio.write"));
assert.notEqual(loggingCase, -1);
const effectsAfterFailure = [];
await assert.rejects(() => context.run(effectsAfterFailure, () => issue(failure, cases[loggingCase])),
  /intentional VM load failure/);
assert.deepEqual(effectsAfterFailure, []);
assert.equal(loadAttempts, 1);
const retryEffects = [];
const retry = await context.run(retryEffects, () => issue(failure, cases[loggingCase]));
assert.equal(retry.status, oracle.rows[loggingCase].status);
assert.equal(Buffer.from(retry.body).toString("hex"), oracle.rows[loggingCase].body_hex);
assert.equal(retryEffects.filter(effect => effect === "stdio.write").length, 1);
assert.equal(loadAttempts, 2);

const summary = {
  cases: rows.length, VM: rows.filter(row => row.backend === "VM").length,
  AOT: rows.filter(row => row.backend === "AOT").length, concurrency: 4,
  defaultVMLoads: 0, mixedVMLoads, replayedHostCalls: effectsAfterFailure.length,
  loadFailureRetryWrites: 1, coldParallel: coldRows.length,
};
await fs.writeFile(outputPath, JSON.stringify({summary, rows}, null, 2) + "\n");
console.log(JSON.stringify(summary));
