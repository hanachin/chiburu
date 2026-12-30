// Bounded value tree shared by JSON and structured Host replies.
export const numeric = Symbol('numeric');
const integer = /^-?(?:0|[1-9][0-9]*)$/;
const utf8 = new TextEncoder();

const minimumInteger = -(1n << 60n);
const maximumInteger = (1n << 60n) - 1n;
export const maxItems = 4096;
export const maxDepth = 32;
const maxBytes = 1048572;

export function encodeTree(value, storage) {
  let buffer = new Uint8Array(256);
  let view = new DataView(buffer.buffer);
  let offset = 0, items = 0, referencedBytes = 0;

  const reserve = size => {
    const required = offset + size;
    if (required + referencedBytes > maxBytes) throw Error('JSON value exceeds the wire limit');
    if (required > buffer.length) {
      const next = new Uint8Array(Math.min(maxBytes, Math.max(required, buffer.length * 2)));
      next.set(buffer);
      buffer = next;
      view = new DataView(buffer.buffer);
    }
    const start = offset;
    offset += size;
    return start;
  };
  const writeLength = length => {
    const start = reserve(4);
    view.setUint32(start, length, true);
  };
  const write = (item, depth) => {
    if (depth > maxDepth || ++items > maxItems) throw Error('JSON value exceeds the nesting or item limit');
    const tag = reserve(1);
    if (item === null) return;
    if (item === false || item === true) {
      buffer[tag] = item ? 2 : 1;
    } else if (typeof item === 'string') {
      buffer[tag] = 5;
      if (storage) {
        // Match WIT strings. Charge the full UTF-8 width to the frame
        // limit, and place the text at its field in the enclosing list<u8>.
        const id = storage.keep(item);
        referencedBytes += storage.lookup(id).bytes;
        writeLength(0x80000000 + (storage.place ? storage.place(4 + offset, id) : id));
        return;
      }
      if (!item.isWellFormed()) throw Error('WIT string');
      const bytes = utf8.encode(item);
      writeLength(bytes.length);
      const start = reserve(bytes.length);
      buffer.set(bytes, start);
    } else if (typeof item === 'number' || typeof item === 'bigint' ||
               (typeof item === 'object' && Object.hasOwn(item, numeric))) {
      const lexeme = typeof item === 'object' ? item[numeric] : String(item);
      if (!integer.test(lexeme)) throw Error('JSON floating-point values are not supported by static AOT');
      if (lexeme.length > 20) throw Error('JSON integer range');
      const value = BigInt(lexeme);
      if (value < minimumInteger || value > maximumInteger) throw Error('JSON integer range');
      buffer[tag] = 3;
      const start = reserve(8);
      view.setBigInt64(start, value, true);
    } else if (Array.isArray(item)) {
      buffer[tag] = 6;
      writeLength(item.length);
      for (const child of item) write(child, depth + 1);
    } else {
      if (typeof item !== 'object') throw Error('unsupported Host value');
      const entries = item instanceof Map ? [...item] : Object.entries(item);
      buffer[tag] = 7;
      writeLength(entries.length);
      for (const [key, child] of entries) {
        write(key, depth);
        write(child, depth + 1);
      }
    }
  };
  write(value, 0);
  return buffer.subarray(0, offset);
}

// Custom providers receive the public tree, with every string inline.
// Linear frames already have room. For packed frames collect the insertions
// while validating the tree and allocate the expanded result just once.
export function inlineTree(bytes, storage) {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let p = 0, size = bytes.length, insertions;
  while (p < bytes.length) {
    const tag = bytes[p++];
    if (tag === 3) p += 8;
    else if (tag === 6 || tag === 7) p += 4;
    else if (tag === 5) {
      let n = view.getUint32(p, true);
      if (n >= 0x80000000) {
        const entry = storage.lookup(n - 0x80000000, 4 + p);
        n = entry.bytes;
        view.setUint32(p, n, true);
        if (storage.packed) {
          if ((size += n) > maxBytes) throw Error('JSON value exceeds the wire limit');
          (insertions ??= []).push({at: p + 4, ...entry});
          n = 0;
        } else {
          bytes.set(utf8.encode(entry.text), p + 4);
        }
      }
      p += 4 + n;
    } else if (tag > 2) throw Error('JSON value tag');
    if (p > bytes.length) throw Error('JSON value is truncated');
  }
  if (!insertions) return bytes;
  const result = new Uint8Array(size);
  let from = 0, added = 0;
  for (const {at, text, bytes: n} of insertions) {
    result.set(bytes.subarray(from, at), from + added);
    const {read, written} = utf8.encodeInto(text, result.subarray(at + added, at + added + n));
    if (read !== text.length || written !== n) throw Error('JSON string width');
    added += n;
    from = at;
  }
  result.set(bytes.subarray(from), from + added);
  return result;
}
