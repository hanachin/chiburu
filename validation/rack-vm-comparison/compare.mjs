import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {pathToFileURL} from "node:url";

const [casesPath, oraclePath, referenceDir, selectedDir, outputPath, mode, ...extra] = process.argv.slice(2);
if (!outputPath || extra.length || (mode !== undefined && mode !== "--rack-exception-site")) {
  throw new Error("Usage: compare.mjs cases.json cruby.json reference-dir selected-dir report.json [--rack-exception-site]");
}
const json = file => JSON.parse(fs.readFileSync(file, "utf8"));
const tests = json(casesPath);
const oracle = json(oraclePath);
const file = (dir, name) => path.resolve(dir, name);
const hex = bytes => Buffer.from(bytes).toString("hex");
const bigintJSON = (_, value) => typeof value === "bigint" ? String(value) : value;
const stringify = v => JSON.stringify(v, bigintJSON);
const equal = (a, b) => stringify(a) === stringify(b);
const sortHeaders = headers => Object.fromEntries(Object.entries(headers).sort(([a], [b]) => a.localeCompare(b)));
const logSignature = log => log.split("\n").filter(line => line && !/^\s+(?:from |at )/.test(line)).map(line =>
  line.replace(/(?:\/[^\s:]+)+\/(\w+\.rb)(?=:)/g, "$1"));
function rackException(log) {
  const lines = log.split("\n");
  const headline = /^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d - [\w:]+ - .*:$/;
  if (!headline.test(lines[0]) || lines.slice(1).some(line => headline.test(line))) return null;
  const frame = lines.slice(1).map(line => /^\t(.+):(\d+):in /.exec(line)).find(Boolean);
  return {headline: lines[0], source: frame ? [path.basename(frame[1]), Number(frame[2])] : null};
}
function equivalentHostEffects(effects) {
  return effects.map(effect => {
    const [operation, value] = effect;
    const clock = /^(?:time|timestamp)\.(now|local-offset|local-dst)$/.exec(operation);
    if (!clock) return effect;
    if (clock[1] === "now") return ["clock.now"];
    if (typeof value === "bigint" || Number.isSafeInteger(value)) {
      return ["clock." + clock[1], String(value)];
    }
    return effect;
  });
}
const input = test => ({body: test.body_hex === undefined ?
  Buffer.from(test.body ?? "") : Buffer.from(test.body_hex, "hex")});
const traceBytes = bytes => ({hex: hex(bytes)});

async function load(dir) {
  const manifest = json(file(dir, "release.json"));
  const hash = bytes => createHash("sha256").update(bytes).digest("hex");
  const bytes = fs.readFileSync(file(dir, "app.wasm"));
  assert.equal(hash(bytes), manifest.wasm_sha256);
  assert.equal(hash(fs.readFileSync(file(dir, "app.mjs"))), manifest.js_sha256);
  const engine = await WebAssembly.compile(bytes);
  const {instantiate} = await import(pathToFileURL(file(dir, "app.mjs")));
  let deferred;
  function loadFullVM() {
    return deferred ??= (async () => {
      const image = fs.readFileSync(file(dir, manifest.uri_vm_path ?? manifest.entry_vm_path ?? "full.wasm"));
      assert.equal(hash(image), manifest.full_vm_sha256);
      return WebAssembly.compile(image);
    })();
  }
  return {manifest, instantiate, engine, loadFullVM};
}

async function execute(build, test) {
  const writes = [], effects = [];
  const timestamp = oracle.timestamp ?? {seconds: "1793877600", nanoseconds: 123456000};
  const services = {
    time: {
      now() { effects.push(["time.now"]); return Number(timestamp.seconds) * 1000 + Math.floor(timestamp.nanoseconds / 1e6); },
      "local-epoch"(...parts) { effects.push(["time.local-epoch", parts]); return Date.UTC(parts[0], parts[1]-1, ...parts.slice(2)) / 1000; },
      "local-offset"(value) { effects.push(["time.local-offset", value]); return 0; },
      "local-dst"(value) { effects.push(["time.local-dst", value]); return 0; },
    },
    timestamp: {
      now() {
        effects.push(["timestamp.now"]);
        return {ok: {seconds: BigInt(timestamp.seconds), nanoseconds: timestamp.nanoseconds}};
      },
      "local-offset"(value) { effects.push(["timestamp.local-offset", value]); return {ok: 0}; },
      "local-dst"(value) { effects.push(["timestamp.local-dst", value]); return {ok: 0}; },
    },
    stdio: {
      read() { effects.push(["stdio.read"]); return {ok: new Uint8Array()}; },
      write(bytes) {
        effects.push(["stdio.write", traceBytes(bytes)]);
        writes.push(Buffer.from(bytes));
        return {ok: bytes.length};
      },
    },
  };
  let vmLoads = build.manifest.execution_backend === "full-vm" ? 1 : 0;
  let outcome;
  try {
    const app = await build.instantiate(build.engine, {services, loadFullVM() { vmLoads++; return build.loadFullVM(); }});
    const response = await app.call(test.env, input(test));
    outcome = {status: response.status, headers: sortHeaders(response.headers), body_hex: hex(response.body)};
  } catch (error) {
    outcome = {error: error.message};
  }
  return {outcome, log: Buffer.concat(writes).toString(), writes: writes.map(hex), effects, vmLoads};
}

const [reference, selected] = await Promise.all([load(referenceDir), load(selectedDir)]);
assert.equal(reference.manifest.execution_backend, "full-vm");
assert.equal(reference.manifest.prepared_sha256, selected.manifest.prepared_sha256);
assert.equal(tests.length, oracle.rows.length);
assert.ok(tests.length > 0);
const rows = [];
for (const [i, test] of tests.entries()) {
  // Large Wasm memories can outlive their request until the next JS collection.
  globalThis.gc?.();
  const ruby = oracle.rows[i];
  assert.equal(test.name, ruby.name);
  const expected = ruby.error ? {error: ruby.error} :
    {status: ruby.status, headers: sortHeaders(ruby.headers), body_hex: ruby.body_hex};
  const vm = await execute(reference, test);
  const primary = await execute(selected, test);
  const rubyLog = ruby.logs ?? "";
  const exceptions = {ruby: rackException(rubyLog), vm: rackException(vm.log), selected: rackException(primary.log)};
  const matches = {
    vmRuby: equal(vm.outcome, expected),
    selectedRuby: equal(primary.outcome, expected),
    selectedVM: equal(primary.outcome, vm.outcome),
    vmRubyLog: equal(logSignature(vm.log), logSignature(rubyLog)),
    selectedRubyLog: equal(logSignature(primary.log), logSignature(rubyLog)),
    selectedVMWriteCount: primary.writes.length === vm.writes.length,
    selectedVMHostOrder: equal(primary.effects.map(effect => effect[0]), vm.effects.map(effect => effect[0])),
    selectedVMWrites: equal(primary.writes, vm.writes),
    selectedVMHost: equal(primary.effects, vm.effects),
    selectedVMEquivalentEffects: equal(equivalentHostEffects(primary.effects), equivalentHostEffects(vm.effects)),
  };
  rows.push({name: test.name, matches, vmLoads: primary.vmLoads,
    referenceHostCalls: vm.effects.length, selectedHostCalls: primary.effects.length,
    ...(exceptions.ruby || exceptions.vm || exceptions.selected ? {exceptions} : {}),
    ...(Object.values(matches).every(Boolean) ? {} : {expected, vm, primary, rubyLog})});
}
const summary = {
  prepared_sha256: reference.manifest.prepared_sha256,
  cases: rows.length,
  cruby: oracle.ruby,
  matches: Object.fromEntries(Object.keys(rows[0].matches).map(key => [key, rows.filter(row => row.matches[key]).length])),
  exceptionSites: {
    ruby: rows.filter(row => row.exceptions?.ruby).length,
    vmMatches: rows.filter(({exceptions}) => exceptions?.ruby?.source && equal(exceptions.vm, exceptions.ruby)).length,
    selectedMatches: rows.filter(({exceptions}) => exceptions?.ruby?.source && equal(exceptions.selected, exceptions.ruby)).length,
  },
  noVMLoads: rows.filter(row => row.vmLoads === 0).length,
  builds: [reference, selected].map(({manifest: m}) => ({
    backend: m.execution_backend, wasm_bytes: m.wasm_bytes, js_bytes: m.js_bytes, deferred_bytes: m.deferred_bytes,
  })),
};
fs.writeFileSync(outputPath, JSON.stringify({summary, rows}, bigintJSON, 2) + "\n");
console.log(JSON.stringify(summary));
function passes(row) {
  const {matches, exceptions} = row;
  if (!matches.vmRuby || !matches.selectedRuby || !matches.selectedVM || !matches.selectedVMWrites) return false;
  if (mode === "--rack-exception-site") {
    if (!matches.selectedVMEquivalentEffects) return false;
    if (exceptions) {
      return Boolean(exceptions.ruby?.source && equal(exceptions.vm, exceptions.ruby) &&
        equal(exceptions.selected, exceptions.ruby));
    }
  }
  return matches.vmRubyLog && matches.selectedRubyLog;
}
if (rows.some(row => !passes(row))) process.exitCode = 1;
