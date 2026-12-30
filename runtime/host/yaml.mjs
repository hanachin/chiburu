import {parseEvents, eventsToAst, FAILSAFE_SCHEMA, SCALAR_STYLE} from "js-yaml";
import {encodeTree, maxDepth, maxItems} from "./json/value-tree.mjs";

// Resolve only plain scalars. In particular the YAML 1.2 core schema
// treats "yes" and "off" differently from Psych's default scanner.
function scalar({style, value}) {
  if (style !== SCALAR_STYLE.PLAIN) return value;
  if (/^(?:~|null)?$/i.test(value)) return null;
  if (/^(?:yes|true|on)$/i.test(value)) return true;
  if (/^(?:no|false|off)$/i.test(value)) return false;
  if (/^[-+]?(?:0|[1-9](?:[_,]?[0-9])*|0[_,]*[0-7][0-7_,]*|0b[_,]*[01][01_,]*|0x[_,]*[a-fA-F0-9][a-fA-F0-9_,]*)$/.test(value)) {
    let digits = value.replace(/^[-+]/, "").replace(/[_,]/g, "");
    if (digits.length > 64) throw Error("YAML integer range");
    if (/^0[0-7]/.test(digits)) digits = "0o" + digits;
    return BigInt(digits) * (value[0] === "-" ? -1n : 1n);
  }
  if (/^:./.test(value)) throw Error("class:Symbol");
  if (/^-?\d{4}-\d\d?-\d\d?[Tt\s]+\d\d?:\d\d:\d\d/.test(value)) throw Error("class:Time");
  if (/^\d{4}-\d\d?-\d\d?$/.test(value)) throw Error("class:Date");
  if (/^[-+]?[0-9][0-9_]*(?::[0-5]?[0-9]){1,2}$/.test(value)) {
    // Psych assigns hours to the leading part even with only two parts.
    const parts = value.replace(/[+_]/g, "").split(":");
    if (parts[0].length > 64) throw Error("YAML integer range");
    return BigInt(parts[0]) * 3600n + BigInt(parts[1]) * 60n + BigInt(parts[2] ?? 0);
  }
  if (/^[-+]?(?:\.(?:inf|nan)|[0-9][0-9_]*(?::[0-5]?[0-9]){1,2}\.[0-9_]*|[0-9][0-9_,]*\.\d*(?:e[+-]\d+)?|\.\d+(?:e[+-]\d+)?)$/i.test(value)) {
    throw Error("YAML float");
  }
  return value;
}

// Never construct native objects from tags or follow alias pointers.
// Use the same bounded tree and UTF-8 storage as other structured replies.
function readValue(source) {
  const events = parseEvents(source, {maxDepth});
  if (events.length > maxItems * 2 + 2) throw Error("YAML item limit");
  const documents = eventsToAst(events, {source, schema: FAILSAFE_SCHEMA});
  if (!documents.length) return null;
  if (documents.length !== 1) throw Error("Expected a single YAML document");
  let count = 0;
  const read = node => {
    if (++count > maxItems) throw Error("YAML item limit");
    if (node.kind === "alias") throw Error("alias");
    if (node.tagged) {
      const type = /^!ruby\/object:([A-Za-z0-9_:]+)$/.exec(node.tag);
      if (type) throw Error("class:" + type[1]);
      if (node.tag === "!ruby/symbol") throw Error("class:Symbol");
      if (node.tag === "!!str" && node.kind === "scalar") return node.value;
      throw Error("Unsupported YAML tag");
    }
    if (node.kind === "scalar") return scalar(node);
    if (node.kind === "sequence") return node.items.map(read);
    if (node.kind !== "mapping") throw Error("Unknown YAML node");
    const result = new Map();
    for (const pair of node.items) {
      const key = read(pair.key);
      if (typeof key !== "string" || key === "<<") throw Error("Unsupported YAML key");
      result.set(key, read(pair.value));
    }
    return result;
  };
  return read(documents[0].contents);
}

export function createYAMLService() {
  const parse = text => ({ok: encodeTree(readValue(text))});
  parse.withTextStorage = (storage, text) => ({ok: encodeTree(readValue(text), storage)});
  return {"safe-load": parse};
}
