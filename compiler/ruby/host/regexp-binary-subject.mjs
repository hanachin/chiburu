const ascii = bytes => bytes.every(byte => byte < 128);
const utf8 = new TextDecoder("utf-8", {fatal:true, ignoreBOM:true});
const UTF8 = 0n;
const BINARY = 4n;
const ASCII = 8n;

export function withBinaryRegexpSplit(service) {
  return {...service, split(source, options, input, limit, sourceMode, inputMode) {
    if (inputMode !== BINARY) return service.split(source, options, input, limit, sourceMode, inputMode);
    if (ascii(input)) return service.split(source, options, input, limit, sourceMode, ASCII);

    // For unfixed ASCII patterns in this subset, the private-use code points
    // preserve the distinction between an ASCII character and every high byte.
    if ((options & 16n) !== 0n || !ascii(source)) {
      throw Error("binary Regexp split requires an unfixed ASCII pattern");
    }
    const pattern = utf8.decode(source);
    if (pattern.includes("\\") || /\[[:.=]/.test(pattern)) {
      throw Error("binary Regexp split pattern requires byte-compatible syntax");
    }

    const encoded = new Uint8Array(3 * input.length);
    const offsets = new Uint32Array(input.length + 1);
    let used = 0;
    for (const [index, byte] of input.entries()) {
      offsets[index] = used;
      if (byte < 128) {
        encoded[used++] = byte;
      } else {
        encoded[used++] = 0xee;
        encoded[used++] = 0x80 | (byte >> 6);
        encoded[used++] = 0x80 | (byte & 63);
      }
    }
    offsets[input.length] = used;

    function restorePosition(position) {
      const target = Number(position);
      let lo = 0, hi = offsets.length;
      while (lo < hi) {
        const mid = Math.floor((lo + hi) / 2);
        if (offsets[mid] < target) lo = mid + 1; else hi = mid;
      }
      if (offsets[lo] !== target) throw Error("invalid binary Regexp match offset");
      return BigInt(lo);
    }
    function restoreBytes(value) {
      const text = utf8.decode(value);
      return Uint8Array.from(text, char => {
        const point = char.codePointAt(0);
        if (point < 128) return point;
        if (point < 0xe080 || point > 0xe0ff) throw Error("invalid binary Regexp split output");
        return point - 0xe000;
      });
    }
    const result = service.split(source, options, encoded.subarray(0, used), limit, sourceMode, UTF8);
    if (!result.ok) return result;
    const match = result.ok["last-match"]?.map(span => span === null ? null : ({
      start: restorePosition(span.start),
      end: restorePosition(span.end)
    })) ?? null;
    return {ok: {fields: result.ok.fields.map(restoreBytes), "last-match": match}};
  }};
}
