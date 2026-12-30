// Resolve only final Wasm imports. The adapter's code is shared, but its
// factory receives a binding for one Rack call and runs inside that call.
import fs from "node:fs";
import path from "node:path";
import {createRequire} from "node:module";

// Use the browser distribution inside the service closure. No eval,
// runtime npm resolution or global registration in the generated app.
function yamlParser() {
  const resolve = createRequire(import.meta.url).resolve;
  const source = fs.readFileSync(resolve("js-yaml/browser"), "utf8").replace(/^\/\/# sourceMappingURL=.*$/m, "");
  const license = fs.readFileSync(path.join(path.dirname(resolve("js-yaml/package.json")), "LICENSE"), "utf8");
  return `/*! js-yaml\n${license}*/\nconst chiburuYamlParser=(()=>{const exports={},module={exports};
${source}
return module.exports})();\n`;
}

export function externalOperations(compiled) {
  const builtins = JSON.parse(fs.readFileSync(new URL("../src/contracts/external_services.json", import.meta.url)));
  const file = path.join(compiled, "external-operations.json");
  return fs.existsSync(file) ? builtins.operations.concat(JSON.parse(fs.readFileSync(file))) : builtins.operations;
}

// The list can be the success value itself or one field of a record.
export function mappedList(result) {
  const value = result.args?.[0];
  return value?.row_map ? value : Object.values(value?.fields ?? {}).find(t => t.row_map);
}

// Compute the inactive widths once at build time. Only the selected
// field names and the charges belong in the packaged writer.
export function rowPlan({entries, key, tag, payloads, variants}, defaults) {
  const widths = payloads.map(p => p.kind === "s64" ? 8 : p.kind === "bool" ? 1 : 4);
  const full = widths.reduce((sum, n) => sum + n, 0);
  const arms = variants.map(value => Number.isInteger(value) ? payloads[value].name : null);
  const skipped = variants.map(value => full - (Number.isInteger(value) ? widths[value] : 0));
  return {entries, key, tag, arms, skipped: defaults ? skipped : null,
    names: defaults ? null : payloads.map(p => p.name)};
}

export function linkExternal(contracts, imports, requestGC, isolate) {
  const groups = new Map();
  for (const op of contracts) {
    if (!imports.some(imp => imp.module === op.module && imp.name === op.name)) continue;
    if (!groups.has(op.interface)) groups.set(op.interface, []);
    groups.get(op.interface).push(op);
  }

  let source = "", setup = "", asyncTest = "", needsValues = false;
  const flags = [], writers = [];
  let precompiled = "";
  for (const [index, operations] of [...groups.values()].entries()) {
    const {adapter, factory, binding, interface: name, codec, async} = operations[0];
    const file = path.isAbsolute(adapter) ? adapter : new URL("../runtime/host/" + adapter, import.meta.url);
    const body = fs.readFileSync(file, "utf8");
    const tree = codec === "optional-object" || codec === "value-tree";
    if (!tree && /^\s*import\b/m.test(body)) throw Error("Host adapter must be self-contained: " + adapter);
    if (!new RegExp(`^export (?:function|const) ${factory}\\b`, "m").test(body)) {
      throw Error("missing Host factory " + factory + " in " + adapter);
    }
    needsValues ||= tree;
    const key = JSON.stringify(name), provider = "provider" + index;
    let dependencies = tree ? "const {encodeTree,maxDepth,maxItems}=values;" : "";
    if (adapter === "yaml.mjs") {
      // Keep pre-minified third-party code out of the lexical renamer.
      precompiled += yamlParser();
      dependencies += "const {parseEvents,eventsToAst,FAILSAFE_SCHEMA,SCALAR_STYLE}=chiburuYamlParser;";
    }
    source += `const ${provider}=${isolate(body, factory, dependencies)}.${factory};\n`;
    const target = `services[${key}]`;
    const useDefault = "useDefault" + index;
    const missing = operations.map(op => {
      const absent = `!Object.hasOwn(${target},${JSON.stringify(op.name)})`;
      const layout = requestGC && mappedList(op.result)?.row_map;
      if (!layout?.flag) return absent;
      const test = operations.length === 1 ? useDefault : "pack" + layout.flag;
      if (test !== useDefault) setup += `
    const ${test}=!${target}||${absent};`;
      flags.push(`(${test}?${layout.flag}:0)`);
      const slot = imports.findIndex(imp => imp.module === op.module && imp.name === op.name);
      const plan = rowPlan(layout, !path.isAbsolute(adapter));
      writers.push(`operations[${slot}].writeRows=rowWriter(${JSON.stringify(plan)});`);
      return test === useDefault ? absent : test;
    }).join("||");
    const create = `${provider}(bindings[${JSON.stringify(binding)}])`;
    // Compute per-operation flags before filling gaps in a partial override.
    // A complete override must never read the binding.
    const install = operations.length === 1 ? create : `{...${create},...${target}}`;
    setup += `
    const ${useDefault}=!${target}||${missing};
    if(${useDefault})${target}=${install};`;
    if (async) asyncTest += `${useDefault}||`;
  }
  if (writers.length) {
    const body = fs.readFileSync(new URL("./request_rows.mjs", import.meta.url), "utf8");
    source += `const {rowWriter}=${isolate(body, "rowWriter")};
${writers.join("\n")}
`;
  }
  const rows = flags.length ? "," + flags.join("|") : "";
  return {source, setup, asyncTest, rows, needsValues, precompiled};
}
