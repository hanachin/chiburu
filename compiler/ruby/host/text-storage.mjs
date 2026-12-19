import {substituteAscii} from './text-substitution.mjs';
import {trimText} from './text-trim.mjs';
import {textCodec} from './text-codec.mjs';
// A binding serves one request. IDs never cross instances or escape via Rack.
// These codecs never stream. Only the handle table belongs to a request.
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true});
export function textStorage(memory, base = 0, literals) {
  const values = [null];
  // text/v2 handles carry a fact about immutable bytes, independent of
  // Ruby encoding. For well-formed text only ASCII has equal UTF-8 and
  // UTF-16 lengths. Bit 31 is reserved for references in private frames.
  const ASCII = 0x40000000;
  function add(text, bytes, characters) {
    const slot = values.length;
    if (slot >= ASCII) throw Error('guest text reference limit');
    const id = slot | (bytes === text.length ? ASCII : 0);
    values[slot] = {id, text, bytes, characters};
    return id;
  }
  function entryFor(id) {
    const entry = values[id & (ASCII - 1)];
    return entry && entry.id === id ? entry : null;
  }
  function lookup(id) {
    const entry = entryFor(id);
    if (!entry) throw Error('invalid guest text reference');
    return entry;
  }
  const {store, keep, offer, responseBody, enableResponse, measured} = textCodec(add);
  function decode(ptr, size) {
    // Negative operands are emitted only for immutable module data.
    // Bound retained text even for applications with large literal tables.
    const cached = ptr < 0 && literals && size >= 0 && size < 256;
    const key = -ptr * 256 + size;
    if (cached) {
      const hit = literals.get(key);
      if (hit !== undefined) return hit;
    }
    const bytes = new Uint8Array(memory().buffer, base + Math.abs(ptr), size);
    let text;
    try { text = decoder.decode(bytes); }
    catch (error) { if (error instanceof TypeError) return null; throw error; }
    if (cached && literals.size < 256) literals.set(key, text);
    return text;
  }
  function lengthOf(entry) {
    if (entry.characters !== undefined) return entry.characters;
    let n = entry.text.length;
    if (entry.bytes !== n) {
      // Every entry is already well-formed. Only pairs affect this count.
      for (let i = 0; i < entry.text.length; i++) {
        if (entry.text.codePointAt(i) > 0xffff) { i++; n--; }
      }
    }
    return entry.characters = n;
  }
  const imports = {
    'response-body'(id, cursor) {
      const {text, bytes} = lookup(id);
      return offer(text, bytes, cursor);
    },
    // The fatal decoder validates the bytes. Their length is already
    // known, and only the host argument needs this reference.
    decode(ptr, size) {
      const text = decode(ptr, size);
      if (text === null) return 0;
      // The argument normally goes straight to a service. Count Unicode
      // code points only if the guest actually asks for that information.
      return add(text, size, text.length === size ? size : undefined);
    },
    size: id => entryFor(id)?.bytes ?? -1,
    characters: id => lengthOf(lookup(id)),
    // The builtins take a borrowed string. Only a result that enters
    // a Ruby object or a frame needs a slot in the request table.
    'decode-ref': decode,
    'trim-ref': trimText,
    'borrow-ref': id => lookup(id).text,
    'spill-ref': (text, bytes) => bytes === -1 ? store(text) : add(text, bytes),
    'response-ref': (text, bytes) => offer(text, bytes, 0),
    'substitute-ascii'(id, ptr) {
      const entry = lookup(id);
      const table = new DataView(memory().buffer, base + (ptr >>> 0));
      return substituteAscii(id, entry, ptr, table, decode, add);
    },
    write(id, ptr, size) {
      const entry = lookup(id);
      if (size !== entry.bytes) throw Error('guest text size');
      const out = new Uint8Array(memory().buffer, base + (ptr >>> 0), size);
      const {read, written} = encoder.encodeInto(entry.text, out);
      if (read !== entry.text.length || written !== size) throw Error('guest text write');
    },
  };
  return {imports, keep, lookup, responseBody, enableResponse, measured};
}
