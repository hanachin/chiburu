// Bounded value tree shared by JSON and structured Host replies.
export const numeric = Symbol('numeric');
const integer = /^-?(?:0|[1-9][0-9]*)$/;
const utf8 = new TextEncoder();

const minimumInteger = -(1n << 60n);
const maximumInteger = (1n << 60n) - 1n;
export const maxItems = 4096;
export const maxDepth = 32;
const maxBytes = 1048572;

export function encodeTree(value) {
  let buffer = new Uint8Array(256);
  let view = new DataView(buffer.buffer);
  let offset = 0, items = 0;

  const reserve = size => {
    const required = offset + size;
    if (required > maxBytes) throw Error('JSON value exceeds the wire limit');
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
      if (!item.isWellFormed()) throw Error('WIT string');
      const bytes = utf8.encode(item);
      buffer[tag] = 5;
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
      const entries = Object.entries(item);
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
