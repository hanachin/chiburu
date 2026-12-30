import fs from "node:fs";
import path from "node:path";
import {createHash} from "node:crypto";
import {fileURLToPath, pathToFileURL} from "node:url";
import {externalOperations, linkExternal, mappedList} from "./external_services.mjs";
import formatter from "../toolchain/js-formatter/format.cjs";
import {validateOptimizerInterfaces} from "./native_static_optimizer_validation.mjs";

const [root, compiled, wasmPath, destination, globalLayoutPath, mode, referenceDir] = process.argv.slice(2);
const read = file => fs.readFileSync(path.join(root, file), "utf8");
const runtimeRoot = fileURLToPath(new URL("../runtime/host/", import.meta.url));
const hostRoot = "host";
const hash = bytes => createHash("sha256").update(bytes).digest("hex");
const readJson = file => JSON.parse(fs.readFileSync(file));
const proof = readJson(path.join(compiled, "manifest.json"));
const wasm = fs.readFileSync(wasmPath);
const selectedBytes = fs.readFileSync(path.join(compiled, "application.wasm"));
const editing = process.env.CHIBURU_EDIT_SESSION === "1";
const inspection = editing
  ? (await import(pathToFileURL(path.join(root, "build/wasm_measure.mjs")).href)).inspectWasm(wasm)
  : null;
const module = inspection?.module ?? new WebAssembly.Module(wasm);
const operationBoundary = proof.schema === "returning-operation-aot-v1";
const nativeAOT = !operationBoundary && proof.execution_backend === "static-aot";
const uriReference = mode === "--uri-operation-reference";
const stringReference = mode === "--string-operation-reference";
const timeReference = mode === "--time-operation-reference";
const vmOperations = mode === "--vm-operations" || mode === "--returning-operations";
const returningURI = mode === "--returning-uri" || (vmOperations && Boolean(proof.uri_host_sources));
const returningString = vmOperations && Boolean(proof.returning_string);
const vmTimeFormat = vmOperations && Boolean(proof.vm_time_format);
const fullReference = mode === "--full-rack-reference" || uriReference || stringReference || timeReference;
const entryDispatch = mode === "--entry-dispatch";
if (mode && !fullReference && !entryDispatch && !returningURI && !vmOperations) throw Error("Unknown release packaging mode");
if ((entryDispatch || returningURI || vmOperations) && !nativeAOT) {
  throw Error("A static AOT primary is required");
}
if (Boolean(proof.returning_string) !== returningString) throw Error("String VM operation requires static:release");
if (Boolean(proof.vm_time_format) !== vmTimeFormat) throw Error("Time VM operation requires static:release");
if (fullReference !== (proof.execution_backend === "full-vm") ||
    (fullReference && proof.schema !== "standalone-full-rack-v1") ||
    (!fullReference && !operationBoundary && !nativeAOT) ||
    proof.request_execution_used !== false || proof.entry_fallback !== false || proof.request_replay !== false) {
  throw Error("Rust static release proof required");
}
if (proof.wasm_sha256 !== hash(selectedBytes) || (fullReference && proof.wasm_sha256 !== hash(wasm))) throw Error("compiled Wasm hash mismatch");
const selectedModule = new WebAssembly.Module(selectedBytes);
const imports = WebAssembly.Module.imports(module);
const stringImport = i => i.module === "wasm:js-string" || i.module === "wasm:js/string-constants";
const stringBuiltins = imports.some(stringImport);
if (stringBuiltins) {
  const native = new WebAssembly.Module(wasm, {builtins: ["js-string"], importedStringConstants: "wasm:js/string-constants"});
  if (WebAssembly.Module.imports(native).some(stringImport)) {
    throw Error("WebAssembly JavaScript String Builtins unavailable");
  }
}
if (fullReference) {
  const exports = WebAssembly.Module.exports(module);
  if (uriReference || stringReference || timeReference) {
    const entry = uriReference ? "returning_uri_decode" : stringReference ? "returning_string_swapcase" : "vm_time_strftime";
    if (!exports.some(item => item.name === entry && item.kind === "function") ||
        exports.some(item => item.name === "wit_call")) throw Error("Invalid operation provider exports");
  }
  for (const name of ["wit_reference_error_ptr", "wit_reference_error_len"]) {
    if (!exports.some(item => item.name === name && item.kind === "global")) {
      throw Error("missing reference VM diagnostic export " + name);
    }
  }
}
const markers = WebAssembly.Module.exports(selectedModule)
  .filter(item => item.kind === "global" && item.name.startsWith("__chiburu_global:"))
  .map(item => item.name);
const globalLayout = globalLayoutPath && readJson(globalLayoutPath);
const requestGC = Array.isArray(globalLayout?.request_fields);
if (requestGC && (!nativeAOT || entryDispatch || vmOperations || globalLayout.mutable_globals?.length !== 0)) {
  throw Error("request GC requires a standalone static release");
}
if (markers.length || globalLayout) {
  const verified = (globalLayout?.request_fields ?? globalLayout?.mutable_globals)?.map(role => `__chiburu_global:${role}`);
  if (globalLayout?.wasm_sha256 !== hash(wasm) || !verified ||
      verified.length !== markers.length || !markers.every(name => verified.includes(name))) {
    throw Error("verified runtime global layout does not match packaged Wasm");
  }
}
if (editing && !requestGC) throw Error("editor requires request GC");
validateOptimizerInterfaces(selectedModule, module, markers, requestGC);
if (editing) {
  fs.writeFileSync(path.join(compiled, "app.size.json"), JSON.stringify(inspection.measurement, null, 2) + "\n");
}
const arraySites = proof.array_sites ?? {};
const aotStringMethods = proof.aot_string_methods ?? [];
const aotStringABI = proof.aot_string_method_abi ?? 1;
const aotStringExport = "__chiburu_aot_string_method";
const hasImport = name => imports.some(op => op.module === "dynamic" && op.name === name);
const arrays = hasImport("array_call");
const strings = hasImport("call_encoded");
const dynamic = arrays || strings;
const compiledBackend = dynamic ? "aot-with-vm" : "static-aot";
if (operationBoundary && proof.execution_backend !== compiledBackend && proof.execution_backend !== "returning-vm") {
  throw Error("VM operation imports disagree with the compiler backend");
}
if (Number(arrays) + Number(strings) !== proof.runtime_dynamic_imports ||
    arrays !== (Object.keys(arraySites).length > 0) ||
    strings !== proof.dynamic_sites.some(id => !Object.hasOwn(arraySites, id)) ||
    (operationBoundary && imports.some(op => op.kind !== "function" ||
      !((op.module === "dynamic" && ["call_encoded", "array_call"].includes(op.name)) || (op.module === "host" && op.name === "write"))))) {
  throw Error("returning operation import/proof mismatch");
}
if ((aotStringMethods.length > 0 && (!strings || ![1, 2].includes(aotStringABI))) ||
    WebAssembly.Module.exports(module).some(item => item.kind === "function" && item.name === aotStringExport) !==
      (aotStringMethods.length > 0)) throw Error("AOT String method export/proof mismatch");

function isolate(source, names, bindings = "") {
  const code = source.replace(/^import [^\n]+\n/gm, "").replace(/^export (?=(?:async )?function |const )/gm, "");
  if (/^\s*(?:import|export)\s/m.test(code)) throw Error("unsupported release module syntax");
  return `(()=>{${bindings}\n${code}\nreturn {${names}};})()`;
}
const fromHost = file => read(`${hostRoot}/${file}`);
const loadHost = file => import(pathToFileURL(path.join(root, hostRoot, file)));
const compiledRegexps = proof.regexp_definitions;
if (compiledRegexps) {
  for (const [file, digest] of Object.entries(compiledRegexps.sources)) {
    if (hash(fromHost(file)) !== digest) throw Error("compiled Regexp engine source mismatch: " + file);
  }
}
const services = externalOperations(compiled);
const catalog = [];
const contracts = ["generated/binding.mjs", "generated/regexp-bulk-binding.mjs",
  "generated/uri-binding.mjs", "generated/timestamp-binding.mjs"];
if (!operationBoundary || dynamic) {
  for (const file of contracts) catalog.push(...(await loadHost(file)).contract.operations);
  catalog.push(...services);
  catalog.push(...readJson(fileURLToPath(new URL("../src/contracts/json_values.json", import.meta.url))).operations);
  catalog.push(...readJson(fileURLToPath(new URL("../src/contracts/rack_multipart.json", import.meta.url))).operations);
  catalog.push(...readJson(fileURLToPath(new URL("../src/contracts/rack_query.json", import.meta.url))).operations);
  if (process.env.CHIBURU_DATE_TRIAL === "1") {
    const date = await import(pathToFileURL(path.resolve(process.env.CHIBURU_DATE_TRIAL_DIR ?? path.join(root, "diagnostic419"), "date-format-binding.mjs")));
    catalog.push(...date.contract.operations);
  }
}
if (returningString) catalog.push(proof.returning_string);
if (vmTimeFormat) catalog.push(proof.vm_time_format);
function operationsFor(wasmModule, image = false) {
  return WebAssembly.Module.imports(wasmModule).filter(imp => !(requestGC && ["chiburu:frame/v1","chiburu:bridge/v1"].includes(imp.module)) && imp.module !== "chiburu:text/v2" && !stringImport(imp) && !(image && imp.module === "chiburu:image/v1" &&
    ({memory:"memory",base:"global",alloc:"function","call-string-method":"function"})[imp.name] === imp.kind)).map(imp => {
    const op = catalog.find(row => imp.kind === "function" && row.module === imp.module && row.name === imp.name);
    if (!op) throw Error(`unrecognized Host operation ${imp.module}.${imp.name}`);
    const result = {kind: op.result.kind, args: op.result.args?.[1]?.kind === "record"
      ? op.result.args : op.result.args?.slice(0, 1)};
    const rowFlag = requestGC && mappedList(result)?.row_map.flag;
    // The writer owns the physical layout. Leave only a marker on the exact
    // list, so a sibling list in the same reply always uses the WIT codec.
    if (mappedList(result)) {
      result.args = structuredClone(result.args);
      mappedList(result).row_map = !!rowFlag;
    }
    return {module: op.module, name: op.name, interface: op.interface, params: op.params,
      ...(rowFlag ? {rowFlag} : {}), result};
  });
}

const runtimeFiles = ["app.wasm", "app.mjs"];
const deferredFiles = [];
let providerRuntime;
let providerHash = null;
let providerBytes = 0;
if (dynamic) {
  const providerRoot = path.join(compiled, "provider");
  const providerProof = readJson(path.join(providerRoot, "full.manifest.json")).provider;
  if (providerProof.prepared_sha256 !== proof.prepared_sha256 ||
      JSON.stringify(providerProof.dynamic_sites) !== JSON.stringify(proof.dynamic_sites) ||
      JSON.stringify(providerProof.array_sites ?? {}) !== JSON.stringify(arraySites) ||
      JSON.stringify(providerProof.array_origins ?? {}) !== JSON.stringify(proof.array_origins ?? {}) ||
      JSON.stringify(providerProof.aot_string_methods ?? []) !== JSON.stringify(aotStringMethods) ||
      (aotStringMethods.length > 0 && (providerProof.aot_string_method_abi ?? 1) !== aotStringABI) ||
      JSON.stringify(providerProof.rescue_site ?? null) !== JSON.stringify(proof.rescue_site ?? null)) {
    throw Error("operation provider proof mismatch");
  }
  const full = fs.readFileSync(path.join(providerRoot, "full.wasm"));
  const fullModule = new WebAssembly.Module(full);
  if (WebAssembly.Module.imports(fullModule).some(item => item.module === "chiburu:image/v1" &&
      item.name === "call-string-method" && item.kind === "function") !== (aotStringMethods.length > 0)) {
    throw Error("AOT String method import/proof mismatch");
  }
  const providerOps = operationsFor(fullModule,true);
  if (providerOps.length || WebAssembly.Module.customSections(fullModule,"chiburu.image.v1").length) {
    const {copyDeferredModules} = await import(pathToFileURL(path.join(root, "build/deferred_modules.mjs")));
    const graph = copyDeferredModules(path.join(root, hostRoot, "uri-runtime.mjs"), path.join(destination, "vm"));
    providerRuntime = "./vm/" + graph.entry;
    deferredFiles.push(...graph.files.map(name => "vm/" + name));
  }
  for (const name of ["memory", "alloc_input", "__chiburu_provider_token", ...(strings ? ["dynamic_invoke_encoded"] : []),
      ...(arrays ? ["returning_array_new", "returning_array_call", "__chiburu_image_base"] : [])]) {
    if (!WebAssembly.Module.exports(fullModule).some(item => item.name === name)) throw Error("missing provider export " + name);
  }
  providerHash = hash(full);
  providerBytes = full.length;
  fs.mkdirSync(destination, {recursive: true});
  fs.writeFileSync(path.join(destination, "full.wasm"), full);
  deferredFiles.push("full.wasm");
}

const deferredOperations = [];
function addProvider(directory, targetName, expected, operation) {
  const reference = readJson(path.join(directory, "release.json"));
  if (reference.execution_backend !== expected || reference.prepared_sha256 !== proof.prepared_sha256 ||
      reference.entry_fallback !== false || reference.request_replay !== false ||
      hash(fs.readFileSync(path.join(directory, "app.wasm"))) !== reference.wasm_sha256 ||
      hash(fs.readFileSync(path.join(directory, "app.mjs"))) !== reference.js_sha256) {
    throw Error("VM and primary release must match the prepared input");
  }
  for (const file of new Set([...reference.runtime_files, ...reference.deferred_files])) {
    if (!file.split("/").every(part => /^[\w.-]+$/.test(part) && part !== "." && part !== "..")) {
      throw Error("Invalid reference release path");
    }
    const relative = targetName + "/" + file;
    const target = path.join(destination, relative);
    fs.mkdirSync(path.dirname(target), {recursive:true});
    fs.copyFileSync(path.join(directory, file), target);
    deferredFiles.push(relative);
  }
  if (providerHash === null) {
    providerHash = reference.wasm_sha256;
    providerBytes = reference.wasm_bytes;
  }
  if (operation) deferredOperations.push({
    operation, path: targetName + "/app.wasm", wasm_sha256: reference.wasm_sha256, wasm_bytes: reference.wasm_bytes,
  });
}
if (entryDispatch) addProvider(referenceDir, "entry-vm", "full-vm");
if (returningURI) addProvider(vmOperations ? path.join(referenceDir, "uri-operation") : referenceDir,
  "uri-vm", "uri-operation", "uri.decode-component");
if (returningString) addProvider(path.join(referenceDir, "string-operation"), "string-vm", "string-operation", "returning-string.swapcase");
if (vmTimeFormat) addProvider(path.join(referenceDir, "time-operation"), "time-vm", "time-operation", "vm-time.strftime");
const operation = JSON.parse(fromHost("generated/application.json")).operations[0];
const operations = operationBoundary ? [] : operationsFor(module);
const uses = name => operations.some(op => op.interface === name);
// Use the compiler's actual import partition for both linking and reporting.
const libraries = new Set(), external = new Set();
if (requestGC) {
  if (!Array.isArray(globalLayout.library_modules)) throw Error("missing WasmGC library layout");
  const modules = new Set(globalLayout.library_modules);
  for (const op of operations) {
    (modules.has(op.module) ? libraries : external).add(op.interface);
    if (libraries.has(op.interface) && external.has(op.interface)) throw Error("mixed WIT interface");
  }
}
const stringExport = proof.string_export;
if (stringExport !== undefined && (!requestGC || !nativeAOT || mode || typeof stringExport !== "string" ||
    !/^[A-Za-z_]\w*$/.test(stringExport) || stringExport === "then")) throw Error("unsupported string export");
const usesText = requestGC ? WebAssembly.Module.exports(module).some(e => e.name === "set_text")
  : imports.some(i=>i.module==="chiburu:text/v2");
const hasHost = operations.length > 0 || usesText;
if (returningURI && (!proof.uri_host_sources || !operations.some(op => op.interface === "uri" && op.name === "decode-component"))) {
  throw Error("AOT proof must admit the URI component decoder");
}
if (returningString && !operations.some(op => op.interface === "returning-string" && op.name === "swapcase")) {
  throw Error("AOT proof must admit the String case operation");
}
if (vmTimeFormat && !operations.some(op => op.interface === "vm-time" && op.name === "strftime")) {
  throw Error("AOT proof must admit the Time formatting operation");
}
const codec = isolate(fromHost("codec.mjs"), "encode,decode");
const schemaValues = [operation.params.request, operation.result.args[0], operations];
const declarations = ([request, response, host]) =>
  `const entry=[${request},${response}];\n${hasHost ? `const operations=${host};\n` : ""}`;
let wireSchemas = declarations(schemaValues.map(value => JSON.stringify(value)));
const schemaBuilder = path.join(root, "build/schema_constants.mjs");
if (fs.existsSync(schemaBuilder)) {
  const {schemaConstants} = await import(pathToFileURL(schemaBuilder));
  // Keep wire property order, and apply the same JSON conversion used by
  // the unshared representation before interning private schema values.
  const shared = schemaConstants(JSON.parse(JSON.stringify(schemaValues)));
  const candidate = shared.declarations + "\n" + declarations(shared.expressions);
  if (Buffer.byteLength(candidate) < Buffer.byteLength(wireSchemas)) wireSchemas = candidate;
}
let source = stringExport ? (operations.length ? `const codec=${codec};\nconst operations=${JSON.stringify(operations)};` : "") : `const codec=${codec};\n${wireSchemas}`;
const adapters = linkExternal(services, operations, requestGC, isolate);
if (uses("json") || adapters.needsValues) {
  const values = isolate(fs.readFileSync(path.join(runtimeRoot, "json/value-tree.mjs"), "utf8"), "encodeTree,numeric,maxItems,maxDepth,inlineTree");
  source += `const values=${values};\n`;
}
const codecBindings = usesText ? `const {textCodec}=${isolate(fromHost("text-codec.mjs"), "textCodec")};`
  : "const textCodec=undefined;";
const trimming = imports.some(i => i.name === "trim-ref")
  ? `const {trimText}=${isolate(fromHost("text-trim.mjs"), "trimText")};`
  : "const trimText=undefined;";
const substitution = imports.some(i => i.name === "substitute-ascii")
  ? `const {substituteAscii}=${isolate(fromHost("text-substitution.mjs"), "substituteAscii")};`
  : "const substituteAscii=undefined;";
const hostLiterals = proof.host_frames?.byte_literals ?? [];
if (requestGC) {
  const literals = hostLiterals.length ? "hostLiterals.map(s=>new TextEncoder().encode(s))" : "undefined";
  if (hostLiterals.length) source += `const hostLiterals=${JSON.stringify(hostLiterals)};\n`;
  const adapter = ["./state_io.mjs", stringExport ? "./string_export.mjs" : "./request_gc.mjs"]
    .map(file => fs.readFileSync(new URL(file, import.meta.url), "utf8")).join("\n");
  const textHost = usesText ? isolate(fs.readFileSync(new URL("./request_text.mjs", import.meta.url), "utf8"),
    stringExport && !operations.length ? "stringRuntime" : "stringRuntime,bindText", codecBindings + substitution + trimming) : "undefined";
  const host = operations.length ? isolate(fs.readFileSync(new URL("./request_services.mjs", import.meta.url), "utf8"),
    "bindServices") : "undefined";
  source += `const requestGC=${isolate(adapter, "link,linked", `const textHost=${textHost},host=${host},byteLiterals=${literals};`)};\n`;
} else if (hasHost) {
  const storage = usesText
    ? isolate(fromHost("text-storage.mjs"), "textStorage", codecBindings + substitution + trimming) + ".textStorage" : "undefined";
  source += `const hostContract={operations,links:new WeakMap()};\nconst binder=${isolate(fromHost("binding.mjs"), "bind", `const {encode,decode}=codec;const textStorage=${storage};const inlineTree=${uses("json") ? "values.inlineTree" : "undefined"};`)};\n`;
}
const defaults = [];
let regexpRuntime = null;
if (!timeReference && uses("regexp")) {
  const patterns = proof.static_regexp_patterns;
  const emittedInventory = patterns?.basis === "emitted-host-helpers-v1";
  const legacyInventory = patterns?.basis === "static literal propagation over initialized source IR; no matching or requests" &&
    proof.native_recursive_functions?.length === 0;
  const regexpHelpers = operations.some(op => op.interface === "regexp" && ["replace", "replace-bytes", "search-bytes"].includes(op.name))
    ? isolate(fromHost("regexp-replace.mjs"), "replaceRegexp,searchRegexpBytes") : "{}";
  let definitions = null;
  if (patterns?.complete && patterns.sites > 0 && (emittedInventory || legacyInventory) &&
      Array.isArray(patterns.patterns) && patterns.patterns.every(row =>
        Array.isArray(row.operations) && row.operations.length > 0 &&
        row.operations.every(op => ["metadata", "test", "search", "split", "replace", "replace-bytes", "search-bytes"].includes(op)))) {
    try {
      const {precompilePatterns} = await loadHost("regexp-precompile.mjs");
      const key = row => JSON.stringify([row.source_hex, row.options]);
      const compiled = new Map((compiledRegexps?.patterns ?? []).map(row => [key(row), row.definition]));
      const remaining = patterns.patterns.filter(row => !compiled.has(key(row)));
      const generated = precompilePatterns({...patterns, patterns: remaining});
      let next = 0;
      definitions = patterns.patterns.map(row => compiled.get(key(row)) ?? generated[next++]);
    } catch {
      // A source, encoding, or translator feature may require the generic runtime.
    }
  }
  if (definitions !== null) {
    const binding = isolate(fromHost("regexp-precompiled-service.mjs"), "createPrecompiledRegexpService");
    source += `const regexp=${binding};\n`;
    const rows = definitions.map(row => {
      const slot = hostLiterals.indexOf(row[0]);
      return slot < 0 ? JSON.stringify(row) : `[hostLiterals[${slot}],${JSON.stringify(row.slice(1)).slice(1)}`;
    });
    defaults.push(`regexp:regexp.createPrecompiledRegexpService([${rows.join(",")}],${regexpHelpers})`);
    regexpRuntime = "precompiled";
  } else {
    const vendor = file => fromHost("node_modules/" + file).replace(/\n\/\/# sourceMappingURL=[^\n]*\s*$/, "\n");
    const translator = vendor("oniguruma-to-es/dist/index.min.js");
    const parser = vendor("oniguruma-parser/dist/oniguruma-parser.min.js");
    const algorithms = isolate(fromHost("regexp-algorithms.mjs"), "createRegexpOperations");
    const service = isolate(fromHost("regexp-service.mjs"), "createRegexpService", `
      const {toRegExpDetails,EmulatedRegExp}=OnigurumaToEs;
      const {parse}=OnigurumaParser;
      const {createRegexpOperations}=algorithms; const {replaceRegexp,searchRegexpBytes}=${regexpHelpers};`);
    fs.mkdirSync(destination, {recursive: true});
    fs.writeFileSync(path.join(destination, "regexp.mjs"), `
${translator}
${parser}
const algorithms=${algorithms};
export const {createRegexpService}=${service};
`);
    deferredFiles.push("regexp.mjs");
    source += `let defaultRegexp;
const loadRegexp=()=>defaultRegexp??=import("./regexp.mjs")
  .then(({createRegexpService})=>${fullReference ? "binaryRegexp.withBinaryRegexpSplit(createRegexpService())" : "createRegexpService()"});\n`;
    if (fullReference) {
      source += `const binaryRegexp=${isolate(fromHost("regexp-binary-subject.mjs"), "withBinaryRegexpSplit")};\n`;
    }
    regexpRuntime = "deferred";
  }
}
const interfaces = new Set(operations.map(op => op.interface));
const multipartHost = interfaces.has("multipart");
source += adapters.source;
if (interfaces.has("json")) {
  const needsTokens = operations.some(op => op.interface === "json" &&
    !["parse-value", "parse-symbolized-value", "generate-value"].includes(op.name));
  const tokens = needsTokens
    ? isolate(fs.readFileSync(path.join(runtimeRoot, "json/tokens.mjs"), "utf8"), "tokenOperations", "const {numeric}=values;") + ".tokenOperations"
    : "()=>({})";
  const service = isolate(fs.readFileSync(path.join(runtimeRoot, "json/service.mjs"), "utf8"), "createJSONService",
    `const {encodeTree,numeric,maxItems,maxDepth}=values,tokenOperations=${tokens};`);
  source += `const json=${service};\n`;
  defaults.push("json:json.createJSONService()");
}
for (const [name, file, factory] of [
  ["uri", hostRoot + "/uri-service.mjs", "createURIService"],
  ["timestamp", hostRoot + "/timestamp-service.mjs", "createTimestampService"],
  ["multipart", hostRoot + "/multipart-service.mjs", "createMultipartService"],
]) {
  if (interfaces.has(name) || name === "uri" && interfaces.has("query")) {
    source += `const ${name}=${isolate(read(file), factory)};\n`;
  }
  if (interfaces.has(name)) {
    defaults.push(`${name}:${name}.${factory}()`);
  }
}
if (interfaces.has("query")) {
  const query = isolate(fromHost("query-service.mjs"), "createQueryService", "const {createURIService}=uri;");
  defaults.push("query:query.createQueryService()");
  source += `const query=${query};\n`;
}
if (fullReference && !timeReference && interfaces.has("time")) {
  source += `const time=${isolate(read("chiburu/time-host.mjs"), "timeNow,timeLocalEpoch,timeLocalOffset,timeLocalDst")};\n`;
  defaults.push('time:{now:time.timeNow,"local-epoch":time.timeLocalEpoch,"local-offset":time.timeLocalOffset,"local-dst":time.timeLocalDst}');
}
if (interfaces.has("clock")) defaults.push("clock:{now:()=>({ok:BigInt(Date.now())})}");
source += `const defaults={${defaults.join(",")}};\n`;
if (!requestGC && operations.some(op => op.interface === "json" && op.name === "generate-value")) {
  // Keep the synchronous serializer's identity private to this release.
  source += 'hostContract.generateJSON=defaults.json["generate-value"];\n';
}
if (operationBoundary) {
  source += `const {instantiateReturning}=${isolate(fs.readFileSync(path.join(compiled, "app.mjs"), "utf8"), "instantiateReturning")};\n`;
  const manifest = Object.fromEntries(["schema", "returning_encoding_abi", "entry_fallback", "request_replay",
    "prepared_sha256", "dynamic_sites", "array_sites", "rescue_site"].map(key => [key, proof[key]]));
  source += `const manifest=${JSON.stringify(manifest)};\n`;
  source += `let defaultProvider;
function fetchProvider() {
  return defaultProvider??=fetch(new URL("./full.wasm",import.meta.url)).then(response=>{
    if(!response.ok)throw Error("operation provider load failed: "+response.status);
    return response.arrayBuffer().then(WebAssembly.compile);
  }).catch(error=>{defaultProvider=undefined;throw error;});
}
async function loadProvider(options,sharedOwner) {
  const bytes=await (options.loadFullVM??fetchProvider)();
  const module=bytes instanceof WebAssembly.Module?bytes:await WebAssembly.compile(bytes);
  ${providerRuntime ? `const runtime=await import(${JSON.stringify(providerRuntime)});
  const unavailable=()=>{throw Error("Host::Stdio is not configured");};
  const services={...options.services,regexp:undefined,stdio:{read:unavailable,write:unavailable,...options.services?.stdio}};
  const provider=await runtime.instantiate(module,{...options,services,asyncHost:false,sharedOwner,expectedDigest:manifest.prepared_sha256});return provider.instance;`
  : "return WebAssembly.instantiate(module,{});"}
}
export async function instantiate(input, options={}) {
  const write=options.services?.stdio?.write;
  const runtime=await instantiateReturning(input,manifest,{
    loadProvider:options.loadProvider??(owner=>loadProvider(options,owner)),
    write:write&&((bytes)=>{
      const result=write(bytes);
      if(result?.then){Promise.resolve(result).catch(()=>{});return 1;}
      return Number.isInteger(result?.ok) && result.ok>=0 && result.ok<=0xffffffff ? 0 : 1;
    }),
  });
  return rackApplication(async bytes=>{
    const result=await runtime.callBytes(bytes);
    if(result.status)throw Error("uncaught Guest exception at typed entry");
    return result.bytes;
  });
}
`;
} else if (timeReference) {
  source += `export async function instantiate(input) {
  const module=input instanceof WebAssembly.Module?input:await WebAssembly.compile(input);
  const services={};
  const unexpected=()=>{throw Error("Unexpected Host operation in Time VM");};
  for(const op of operations)(services[op.interface]??={})[op.name]=unexpected;
  const binding=binder.bind(hostContract,module,services);
  const instance=await WebAssembly.instantiate(module,binding.imports);
  binding.attach(instance);
  const vm=instance.exports;
  const decode=new TextDecoder("utf-8",{fatal:true});
  return (seconds,offset,separator)=>{
    const [status,p,n]=vm.vm_time_strftime(seconds,offset,separator);
    if(status!==0||p<0||n<1||n>32||p+n>vm.memory.buffer.byteLength)throw Error("Time VM operation failed");
    return {ok:decode.decode(new Uint8Array(vm.memory.buffer,p,n))};
  };
}
`;
} else if (uriReference || stringReference) {
  // Join the normal full-VM Host interfaces without exposing its Rack entry.
  const entry = uriReference ? "returning_uri_decode" : "returning_string_swapcase";
  const signature = uriReference ? "bytes,form" : "bytes,encoding";
  const argument = uriReference ? "form?1:0" : "encoding";
  const kind = uriReference ? "URI" : "String";
  source += `export async function instantiate(input,options={}) {
  const module=input instanceof WebAssembly.Module?input:await WebAssembly.compile(input);
  const services={...defaults,...options.services${regexpRuntime === "deferred" ? ",regexp:await loadRegexp()" : ""}};
  const binding=binder.bind(hostContract,module,services);
  const instance=await WebAssembly.instantiate(module,binding.imports);
  binding.attach(instance);
  const vm=instance.exports;
  return (${signature})=>{
    if(!(bytes instanceof Uint8Array)||bytes.length>1048576)throw Error("${kind} input bounds");
    ${stringReference ? 'if(encoding!==0&&encoding!==4)throw Error("String VM operation encoding");' : ""}
    const pointer=vm.alloc_input(bytes.length)>>>0;
    new Uint8Array(vm.memory.buffer,pointer,bytes.length).set(bytes);
    const [status,p,n]=vm.${entry}(pointer,bytes.length,${argument});
    if(status===2)return {ok:{valid:false,output:new Uint8Array()}};
    if(status!==0||p<0||n<0||n>1048576||p+n>vm.memory.buffer.byteLength)throw Error("${kind} VM operation failed");
    const output=new Uint8Array(vm.memory.buffer,p,n).slice();
    return {ok:{valid:true,output}};
  };
}
`;
} else {
  if (fullReference) {
    source += `function referenceError(wasm,error) {
      const p=wasm.wit_reference_error_ptr.value, n=wasm.wit_reference_error_len.value;
      const bytes=wasm.memory.buffer;
      if(p>0 && n>0 && n<=1048576 && p+n<=bytes.byteLength)
        throw Error("uncaught Guest exception: "+new TextDecoder().decode(new Uint8Array(bytes,p,n)));
      throw error;
    }\n`;
  }
  const operationLoader = returningURI || returningString || vmTimeFormat ? `
  function operationLoader(api,wasm,load,kind) {
    let provider;
    return ()=>provider??=Promise.all([
      api(),
      Promise.resolve().then(()=>load?load():fetch(new URL(wasm,import.meta.url)).then(response=>{
        if(!response.ok)throw Error(kind+" VM load failed: "+response.status);
        return response.arrayBuffer();
      })).then(bytes=>bytes instanceof WebAssembly.Module?bytes:WebAssembly.compile(bytes))
    ]).catch(error=>{provider=undefined;throw error;});
  }
  ${returningURI ? 'const utf8=new TextDecoder("utf-8",{fatal:true});const loadURI=operationLoader(()=>import("./uri-vm/app.mjs"),"./uri-vm/app.wasm",options.loadFullVM?()=>options.loadFullVM():undefined,"URI");' : ""}
  ${returningString ? 'const loadString=operationLoader(()=>import("./string-vm/app.mjs"),"./string-vm/app.wasm",options.loadStringVM?()=>options.loadStringVM():undefined,"String");' : ""}
  ${vmTimeFormat ? 'const loadTime=operationLoader(()=>import("./time-vm/app.mjs"),"./time-vm/app.wasm",options.loadTimeVM?()=>options.loadTimeVM():undefined,"Time");' : ""}
  ` : "";
  const uriServices = returningURI ? `
    if(!options.services?.uri) {
      const decodeBytes=services.uri["decode-component"];
      let operation,remaining=128;
      services.uri={"decode-component":async (input,form)=>{
        // Bound the work of the interpreter for the whole request. The
        // byte decoder also handles input outside the VM Regexp encoding.
        if(input.length>remaining)return decodeBytes(input,form);
        try{utf8.decode(input);}catch{return decodeBytes(input,form);}
        remaining-=input.length;
        if(!operation) {
          const [runtime,engine]=await loadURI();
          operation=await runtime.instantiate(engine,options);
        }
        return operation(input,form);
      }};
    }` : "";
  const stringService = returningString ? `
    let swapcase;
    services["returning-string"]={"swapcase":async (input,encoding)=>{
      if(!swapcase) {
        const [runtime,engine]=await loadString();
        swapcase=await runtime.instantiate(engine,options);
      }
      return swapcase(input,encoding);
    }};
  ` : "";
  const timeService = vmTimeFormat ? `
    let formatTime;
    services["vm-time"]={strftime:async (seconds,offset,separator)=>{
      if(!formatTime) {
        const [runtime,engine]=await loadTime();
        formatTime=await runtime.instantiate(engine);
      }
      return formatTime(seconds,offset,separator);
    }};
  ` : "";
  const entryLoader = entryDispatch ? `const useVM=options.useVM;
  if(useVM!==undefined&&typeof useVM!=="function")throw TypeError("Expected a request backend selector");
  let vm;
  function loadVM() {
    return vm??=Promise.all([
      import("./entry-vm/app.mjs"),
      options.loadFullVM?options.loadFullVM():fetch(new URL("./entry-vm/app.wasm",import.meta.url)).then(async response=>{
        if(!response.ok)throw Error("Rack VM load failed: "+response.status);
        return response.arrayBuffer();
      })
    ]).then(([api,engine])=>api.instantiate(engine,options)).catch(error=>{vm=undefined;throw error;});
  }
  ` : "";
  const selectEntry = entryDispatch ? `if(useVM) {
      const selected=useVM(codec.decode(entry[0],bytes));
      if(typeof selected!=="boolean")throw TypeError("Expected a boolean request backend selection");
      if(selected)return (await loadVM()).callBytes(bytes);
    }
    ` : "";
  const regexpProvider = regexpRuntime === "precompiled" ? "defaults.regexp"
    : regexpRuntime === "deferred" ? "await loadRegexp()" : null;
  const regexpBinding = regexpProvider ? ",regexp:" + regexpProvider : "";
  const multipartAsync = multipartHost ? "!options.services?.multipart?.parse||" : "";
  // The Rack entry has already compiled the module. Only linking is
  // synchronous. JSPI may still suspend the call on an async service.
  const asyncHost = returningString || vmTimeFormat ? "true" : multipartAsync + adapters.asyncTest +
    (returningURI ? "!options.services?.uri||options.asyncHost" : "options.asyncHost");
  // Read only the interfaces imported by this module. In particular, a
  // library-only app must never even evaluate a database binding getter.
  const providers = names => names.size ? "{" + [...names].map(name => {
    const key = JSON.stringify(name);
    return key + ":" + (name === "regexp" && regexpProvider ? regexpProvider : `pick(${key})`);
  }).join(",") + "}" : "null";
  const serviceSetup = `const services={...defaults,...options.services${regexpBinding}};${uriServices}${stringService}${timeService}${adapters.setup}`;
  const requestSetup = !requestGC || !operations.length ? "" : `
    const pick=name=>options.services && Object.hasOwn(options.services,name)?options.services[name]:defaults[name];
    const services=${providers(external)};${adapters.setup}`;
  source += `export async function instantiate(input, options={}) {
  const module=input instanceof WebAssembly.Module?input:await WebAssembly.compile(input${stringBuiltins ? ',{builtins:["js-string"],importedStringConstants:"wasm:js/string-constants"}' : ""});
  ${stringBuiltins ? `if(${requestGC ? "!requestGC.linked.has(module)&&" : hasHost ? "!hostContract.links.has(module)&&" : ""}WebAssembly.Module.imports(module).some(i=>i.module==="wasm:js-string"||i.module==="wasm:js/string-constants"))
    throw Error('Compile with WebAssembly JavaScript String Builtins enabled (builtins: ["js-string"], importedStringConstants: "wasm:js/string-constants")');` : ""}
  ${requestGC ? `const run=requestGC.link(module,${operations.length ? "operations" : "[]"});` : ""}
  `;
  if (stringExport) {
    source += `const bindings=options;
  ${requestSetup}
  const libraries=${providers(libraries)};
  return {[${JSON.stringify(stringExport)}]: text => run(text, ${operations.length ? "services" : "null"}, libraries)};
}
`;
  } else {
    source += `${entryLoader}${operationLoader}return rackApplication(async (bytes,rackInput,http,bindings=options)=>{
    ${selectEntry}${requestGC ? `${requestSetup}
    return run(bytes,${operations.length ? "services" : "null"},${providers(libraries)},${asyncHost},rackInput,http${adapters.rows});` : hasHost ? `${serviceSetup}
    const binding=binder.bind(hostContract,module,services,
      {asyncHost:${asyncHost}});
    const instance=new WebAssembly.Instance(module,binding.imports);
    binding.attach(instance);
    ${usesText && !entryDispatch ? `if(rackInput)bytes=binding.encodeRack(entry[0],rackInput,acceptedFields);
    if(http)return binding.callHttp(bytes,entry[1]);` : ""}
    ${fullReference ? "return binding.callBytes(bytes).catch(error=>referenceError(instance.exports,error));" : "return binding.callBytes(bytes);"}` : `const wasm=new WebAssembly.Instance(module,{}).exports;
    if(bytes.length>1048576)throw Error("WIT input limit");
    const p=wasm.alloc_input(bytes.length)>>>0;
    new Uint8Array(wasm.memory.buffer,p,bytes.length).set(bytes);
    const [status,result,n]=wasm.wit_call(p,bytes.length);
    if(status!==0)${fullReference ? 'referenceError(wasm,Error("uncaught Guest exception at typed entry"));' : 'throw Error("uncaught Guest exception at typed entry");'}
    if(result<0||n<0||n>1048576||result+n>wasm.memory.buffer.byteLength)throw Error("WIT entry output bounds");
    return new Uint8Array(wasm.memory.buffer,result,n).slice();`}
  });
}
`;
  }
}
if (!stringExport) {
  source += fs.readFileSync(new URL("./rack_http.mjs", import.meta.url), "utf8") + "\n";
  // Rack names in the compiler's closed set are Unicode strings. Cache
  // their wire bytes once per module. Overrides outside the set are checked.
  const fieldNames = JSON.stringify(proof.request_field_names);
  const acceptedFields = !proof.request_field_names ? "null"
    : usesText && !entryDispatch && !operationBoundary
      ? `(()=>{const encoder=new TextEncoder();return new Map(${fieldNames}.map(name=>[name,encoder.encode(name)]));})()`
      : `new Set(${fieldNames})`;
  const eagerHeaders = [...(proof.required_request_fields ?? []), ...Object.keys(proof.optional_request_fields ?? {})]
    .filter(name => name.startsWith("HTTP_") && name !== "HTTP_HOST");
  const deferHeaders = requestGC && !proof.request_field_names && imports.some(i => i.module === "chiburu:bridge/v1" && i.name === "request-header");
  source += `const eagerHeaders=${deferHeaders ? JSON.stringify(eagerHeaders) : "null"};
const canDeferBody=${requestGC} && typeof WebAssembly.Suspending==="function" && typeof WebAssembly.promising==="function";
const acceptedFields=${acceptedFields};
function rackApplication(run) {
  const callBytes=bytes=>run(bytes);
  const encoder=new TextEncoder(), decoder=new TextDecoder();
  const handle=async request=>{
    const response=codec.decode(entry[1],await callBytes(codec.encode(entry[0],request)));
    if(response.status<100||response.status>599)throw Error("Rack status");
    return response;
  };
  async function callRack(env,body,http=false,bindings) {
    const bytes=value=>value instanceof Uint8Array?value:encoder.encode(String(value));
    const fields=Object.entries(env).map(([name,value])=>({
      name:name==='rack.url_scheme'?'CHIBURU_URL_SCHEME':name,
      value:${usesText && !entryDispatch && !operationBoundary ? 'typeof value==="string"?value:' : ''}bytes(value)
    }));
    ${requestGC || (usesText && !entryDispatch && !operationBoundary) ? `const result=await run(null,{fields,body:bytes(body)},http,bindings);
    const response=http?result:codec.decode(entry[1],result);` : `const response=codec.decode(entry[1],await run(codec.encode(entry[0],{fields,body:bytes(body)}),null,false,bindings));`}
    if(response.status<100||response.status>599)throw Error("Rack status");
    return response;
  }
  return {callBytes,handle,async call(env={}, {body=new Uint8Array()}={}) {
    const response=await callRack(env,body);
    const headers=Object.create(null);
    for (const {name,value} of response.headers) {
      const text=decoder.decode(value);
      headers[name]=Object.hasOwn(headers,name)?headers[name]+"\\n"+text:text;
    }
    return {...response,headers:{...headers}};
  },fetch(request, options) {
    return rackFetch(callRack,request,options);
  }};
}
`;
}
const plugin = fileURLToPath(new URL("./js_minify_plugin.cjs", import.meta.url));
let jsFormatter = "none";
const compact = editing ? source : formatter.transform(source, "chiburu-release.mjs", plugin);
if (Buffer.byteLength(compact) < Buffer.byteLength(source)) {
  source = compact;
  jsFormatter = "babel-lexical";
}
fs.mkdirSync(destination, {recursive: true});
source = adapters.precompiled + source;
fs.writeFileSync(path.join(destination, "app.mjs"), source);
fs.writeFileSync(path.join(destination, "app.wasm"), wasm);
if (fs.existsSync(path.join(root, "THIRD_PARTY_LICENSE"))) {
  fs.copyFileSync(path.join(root, "THIRD_PARTY_LICENSE"), path.join(destination, "THIRD_PARTY_LICENSE"));
}
const operationName = op => op.interface + "." + op.name;
const vmCalls = dynamic || returningURI || returningString || vmTimeFormat;
const executionBackend = entryDispatch ? "entry-dispatch" : uriReference ? "uri-operation" :
  stringReference ? "string-operation" : timeReference ? "time-operation" :
    fullReference ? "full-vm" : vmCalls ? "aot-with-vm" : "static-aot";
const report = {
  ...(stringExport ? {string_export: stringExport} : {}),
  schema: "chiburu-native-static-release-v1", execution_backend: executionBackend,
  ...(entryDispatch ? {entry_vm_path: "entry-vm/app.wasm"} : {}),
  ...(returningURI ? {uri_vm_path: "uri-vm/app.wasm", returning_operation: "uri.decode-component"} : {}),
  ...(deferredOperations.length ? {returning_operations: deferredOperations} : {}),
  prepared_sha256: proof.prepared_sha256, request_execution_used: false, request_replay: false, entry_fallback: false,
  wasm_sha256: hash(wasm), js_sha256: hash(source), wasm_bytes: wasm.length, js_bytes: Buffer.byteLength(source),
  initial_bytes: wasm.length + Buffer.byteLength(source),
  full_vm_sha256: fullReference ? hash(wasm) : providerHash, full_vm_bytes: fullReference ? wasm.length : providerBytes,
  deferred_bytes: deferredFiles.reduce((bytes, file) => bytes + fs.statSync(path.join(destination, file)).size, 0),
  ...(arrays ? {array_provider_runtime: providerRuntime} : {}),
  ...(aotStringMethods.length ? {aot_string_methods: aotStringMethods, aot_string_method_abi: aotStringABI,
    operation_provider_runtime: providerRuntime} : {}),
  ...(proof.rescue_site ? {rescue_site: proof.rescue_site} : {}),
  runtime_files: runtimeFiles, deferred_files: deferredFiles, dynamic_sites: proof.dynamic_sites, array_sites: arraySites,
  mutable_globals: globalLayout?.mutable_globals,
  ...(requestGC ? {
    request_storage: "wasm-gc", request_fields: globalLayout.request_fields,
    external_operations: operations.filter(op => external.has(op.interface)).map(operationName),
    library_operations: operations.filter(op => libraries.has(op.interface)).map(operationName),
  } : {}),
  requires_jspi: vmCalls || multipartHost || Boolean(adapters.asyncTest), regexp_runtime: regexpRuntime,
  js_formatter: jsFormatter,
  host_operations: operations.map(operationName),
};
fs.writeFileSync(path.join(destination, "release.json"), JSON.stringify(report, null, 2) + "\n");
