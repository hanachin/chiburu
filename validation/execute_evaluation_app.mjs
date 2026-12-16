import {stringOptions} from "./compile_options.mjs";
// Execute the original snapshot's output using the pinned WIT services.
import fs from "node:fs";
import path from "node:path";
import {pathToFileURL} from "node:url";

const [base, file, cases, traceMode, release] = process.argv.slice(2);
const load = name => import(pathToFileURL(path.join(base, name)));
let startApplication;
if (release) {
  const {instantiate} = await import(pathToFileURL(path.resolve(release)));
  startApplication = (module, services) => instantiate(module, {services});
} else {
  const [
    {bind}, {rackApplication}, {contract: host}, {contract: timestamp}, {contract: uri},
    {createRegexpService}, {createURIService},
  ] = await Promise.all(
    ["binding.mjs", "application.mjs", "generated/binding.mjs", "generated/timestamp-binding.mjs",
      "generated/uri-binding.mjs", "regexp-service.mjs", "uri-service.mjs"].map(load),
  );
  const operations = {operations: [...host.operations, ...timestamp.operations, ...uri.operations]};
  startApplication = (module, services) => {
    const binding = bind(operations, module, {
      regexp: createRegexpService(), uri: createURIService(), ...services,
    });
    binding.attach(new WebAssembly.Instance(module, binding.imports));
    return rackApplication(binding);
  };
}
const requests = cases ? JSON.parse(fs.readFileSync(cases, "utf8")) : [
  ["GET", "/health", ""], ["HEAD", "/health", ""], ["GET", "/items", ""],
  ["GET", "/items", "limit=1"], ["GET", "/items", "q=a"], ["GET", "/%68ealth", ""],
  ["GET", "/missing", ""], ["POST", "/items", ""], ["GET", "/items", "q=%zz"],
];
const encoder = new TextEncoder();
const module = new WebAssembly.Module(fs.readFileSync(file), stringOptions);
const rows = [];
const hex = bytes => Buffer.from(bytes).toString("hex");
for (const [method, pathname, query, extra = {}, bodyHex = ""] of requests) {
  const effects = [];
  const services = {
    timestamp: {
      now: () => ({ok: {seconds: 1767225600n, nanoseconds: 0}}),
      "local-offset": () => ({ok: 0}), "local-dst": () => ({ok: 0}),
    },
    stdio: {write(bytes) {
      if (traceMode === "--stdio") effects.push(["stdio", hex(bytes)]);
      return {ok: bytes.length};
    }},
  };
  const fields = Object.entries({
    REQUEST_METHOD: method, SCRIPT_NAME: "", PATH_INFO: pathname,
    QUERY_STRING: query, SERVER_NAME: "example.test", SERVER_PORT: "80",
    SERVER_PROTOCOL: "HTTP/1.1", HTTP_HOST: "example.test", ...extra,
  }).map(([name, value]) => ({name, value: encoder.encode(value)}));
  const request = {method, path: pathname, query};
  if (traceMode === "--stdio") request.effects = effects;
  try {
    const application = await startApplication(module, services);
    const result = await application.handle({fields, body: Buffer.from(bodyHex, "hex")});
    rows.push({
      ...request,
      status: result.status,
      headers: result.headers.map(({name, value}) => [name, hex(value)]),
      body: hex(result.body),
    });
  } catch (error) {
    rows.push({...request, error: error.message});
  }
}
process.stdout.write(JSON.stringify(rows));
