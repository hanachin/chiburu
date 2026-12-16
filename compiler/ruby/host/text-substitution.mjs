// The table and its replacements are immutable compiler data.
export function substituteAscii(id, entry, ptr, table, decode, add) {
  const text = entry.text;
  const parts = [], replacements = [];
  let copied = 0, offset = 0, last = -1, delta = 0, replacementBytes = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code < 128) {
      const rule = table.getUint8(code);
      if (rule) {
        const record = 256 + 8 * rule;
        const width = table.getUint32(record + 4, true);
        replacementBytes += width;
        if (replacementBytes > 67108856) throw Error('guest text size');
        // The compiler emits the ASCII replacement table as literal data.
        const replacement = replacements[rule] ??= decode(-(ptr + table.getUint32(record, true)), width);
        if (replacement === null) throw Error('invalid substitution text');
        parts.push(text.slice(copied, i), replacement);
        copied = i + 1;
        last = offset;
        delta += width - 1;
      }
      offset++;
    } else if (code < 2048) {
      offset += 2;
    } else if (code >= 0xd800 && code <= 0xdbff) {
      // All stored strings are well-formed. Skip the low surrogate.
      i++;
      offset += 4;
    } else {
      offset += 3;
    }
  }
  if (last < 0) return [id, last, entry.bytes];
  const size = entry.bytes + delta;
  if (size > 67108856) throw Error('guest text size');
  parts.push(text.slice(copied));
  const count = entry.characters === undefined ? undefined : entry.characters + delta;
  return [add(parts.join(''), size, count), last, size];
}
