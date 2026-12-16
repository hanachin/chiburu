import {encodeTree, numeric, maxItems, maxDepth} from './value-tree.mjs';
import {tokenOperations} from './tokens.mjs';

function parseNumbers(text) {
  if (text.startsWith('\uFEFF')) text = text.slice(1);
  return JSON.parse(text, (_key, value, context) =>
    typeof value === 'number' ? {[numeric]: context.source} : value);
}

function stringifyTree(bytes, storage) {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let offset = 0, items = 0, extraBytes = 0;
  // JSON syntax and escapes for well-formed strings are ASCII. Quoting
  // preserves the difference between UTF-8 bytes and UTF-16 code units.
  const quote = (text, width) => {
    extraBytes += width - text.length;
    return JSON.stringify(text);
  };
  const take = size => {
    if (size > bytes.length - offset) throw Error('JSON value is truncated');
    const start = offset;
    offset += size;
    return start;
  };
  const length = () => view.getUint32(take(4), true);
  const read = (depth, key = false) => {
    if (depth > maxDepth || ++items > maxItems) throw Error('JSON value exceeds the nesting or item limit');
    const tag = bytes[take(1)];
    if (key && tag !== 5) throw Error('JSON object key');
    if (tag === 0) return 'null';
    if (tag === 1) return 'false';
    if (tag === 2) return 'true';
    if (tag === 3) return view.getBigInt64(take(8), true).toString();
    if (tag === 5) {
      const size = length();
      if (storage && size >= 0x80000000) {
        // The outer list<u8> length adds four bytes, and length()
        // already advanced offset past this field's four-byte marker.
        const entry = storage.lookup(size - 0x80000000, offset);
        // Outgoing guest frames reserve the canonical payload width.
        take(entry.bytes);
        return quote(entry.text, entry.bytes);
      }
      const start = take(size);
      return quote(decodeTreeText.decode(bytes.subarray(start, offset)), size);
    }
    if (tag !== 6 && tag !== 7) throw Error('JSON value tag');
    const n = length();
    if (n > maxItems) throw Error('JSON value exceeds the item limit');
    const entries = [];
    for (let i = 0; i < n; i++) {
      const keyPrefix = tag === 7 ? read(depth, true) + ':' : '';
      entries.push(keyPrefix + read(depth + 1));
    }
    return tag === 7 ? '{' + entries.join(',') + '}' : '[' + entries.join(',') + ']';
  };
  const result = read(0);
  if (offset !== bytes.length) throw Error('JSON trailing bytes');
  return storage ? storage.measured(result, result.length + extraBytes) : result;
}

const decodeTreeText = new TextDecoder('utf-8', {fatal:true, ignoreBOM:true});

export function createJSONService(){
  const parseValue = text=>({ok:encodeTree(parseNumbers(text))});
  const generateValue = bytes=>({ok:stringifyTree(bytes)});
  parseValue.withTextStorage = (storage, text)=>({ok:encodeTree(parseNumbers(text), storage)});
  generateValue.withTextStorage = (storage, bytes)=>({ok:stringifyTree(bytes, storage)});
  return {
    'parse-value':parseValue,
    'parse-symbolized-value':parseValue,
    'generate-value':generateValue,
    ...tokenOperations(parseNumbers),
  };
}
