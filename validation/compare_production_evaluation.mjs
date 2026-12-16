import {stringOptions} from "./compile_options.mjs";
// Compare production class-entry releases with a CRuby Rack oracle.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';

const args = process.argv.slice(2);
if (args[0] === '--cruby-only') args.shift();
if (args.length !== 4) throw Error('Expected CASES CRUBY RUST_RELEASE REPORT');
const [casesPath, crubyPath, rustRelease, outputPath] = args;
const json = file => JSON.parse(fs.readFileSync(file));
const cases = json(casesPath);
const cruby = json(crubyPath).rows;
const sorted = headers => Object.fromEntries(Object.entries(headers).sort(([a], [b]) => a.localeCompare(b)));
const hex = bytes => Buffer.from(bytes).toString('hex');
const elapsed = '2026-11-05 11:20:00';
const normalizeLog = raw => {
  if (!raw) return '';
  const lines = raw.split('\n');
  const first = lines[0];
  const site = raw.match(/app\.rb:\d+/)?.[0] ?? '';
  return [first.startsWith(elapsed), first.match(/\b\w+Error\b/)?.[0] ?? '',
    first.includes('to_i'), site, /sinatra\/base\.rb:\d+/.test(raw)];
};
async function execute(directory, {env, body}, asyncHost, engine) {
  const {instantiate} = await import(pathToFileURL(path.resolve(directory, 'app.mjs')));
  const logs = [], effects = [];
  const write = bytes => {
    effects.push('stdio.write');
    logs.push(Buffer.from(bytes).toString());
    return {ok: bytes.length};
  };
  const wrap = fn => asyncHost ? (...args) => Promise.resolve().then(() => fn(...args)) : fn;
  const timestamp = {
    now: wrap(() => { effects.push('timestamp.now'); return {ok:{seconds:1793877600n,nanoseconds:123456000}}; }),
    'local-offset': wrap(() => { effects.push('timestamp.local-offset'); return {ok:0}; }),
    'local-dst': wrap(() => { effects.push('timestamp.local-dst'); return {ok:0}; }),
  };
  try {
    const services = {timestamp, stdio:{write:wrap(write)}};
    const app = await instantiate(engine, {asyncHost, services, errors:wrap(write)});
    const value = await app.call(env, {body:Buffer.from(body ?? '')});
    return {status:value.status, headers:sorted(value.headers), body_hex:hex(value.body),
      log:logs.join(''), effects};
  } catch (error) { return {error:error.message, log:logs.join(''), effects}; }
}
const engine = dir => new WebAssembly.Module(fs.readFileSync(path.join(dir, 'app.wasm')), stringOptions);
const r = engine(rustRelease);
const response = ({status,headers,body_hex,error}) => error ? {error} : {status,headers:sorted(headers),body_hex};
const equal = (a,b) => JSON.stringify(a) === JSON.stringify(b);
assert.equal(cases.length, cruby.length);
const rows = [];
for (const asyncHost of [false, true]) for (const [i, test] of cases.entries()) {
  const ruby = cruby[i];
  assert.equal(ruby.name, test.name);
  const rust = await execute(rustRelease, test, asyncHost, r);
  const row = {name:test.name, asyncHost, rust_cruby_response:equal(response(rust),response(ruby)),
    rust_cruby_log:equal(normalizeLog(rust.log),normalizeLog(ruby.logs)), expected_log:Boolean(ruby.logs)};
  const expectedEffects = row.expected_log ? ['timestamp.now','timestamp.local-offset','stdio.write'] : [];
  row.timestamp_stdio_order = equal(rust.effects, expectedEffects);
  if (row.expected_log || Object.entries(row).some(([key,value]) =>
    key !== 'asyncHost' && key !== 'expected_log' && value === false)) {
    Object.assign(row,{rust,ruby});
  }
  rows.push(row);
}
const keys = ['rust_cruby_response','rust_cruby_log','timestamp_stdio_order'];
const summary = {cases:rows.length, expected_logs:rows.filter(row=>row.expected_log).length,
  expected_logs_matching_cruby:rows.filter(row=>row.expected_log && row.rust_cruby_log).length,
  matches:Object.fromEntries(keys.map(k=>[k,rows.filter(row=>row[k]).length]))};
fs.writeFileSync(outputPath,JSON.stringify({summary,rows},null,2)+'\n');
console.log(JSON.stringify(summary));
if (!rows.length || Object.values(summary.matches).some(n => n !== rows.length)) process.exitCode = 1;
