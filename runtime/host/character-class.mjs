// Byte strings use the ASCII POSIX classes. Unicode strings iterate over
// scalar values, but the guest's MatchData always needs original byte offsets.
const decoder = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});
const encoder = new TextEncoder();
function member(category, code, binary) {
  switch (category) {
    case "ascii": return code <= 127;
    case "cntrl": return code < 32 || code === 127 || !binary && code >= 128 && code <= 159;
    case "print": return binary ? code >= 32 && code < 127 :
      !/[\p{Cc}\p{Cn}\p{Zl}\p{Zp}]/u.test(String.fromCodePoint(code));
    default: throw Error("unknown character class");
  }
}

export function createCharacterClassService() {
  return {
    // Ruby ^ starts at byte zero and after LF. Neither CR nor Unicode
    // line separators introduce an additional start position.
    "replace-line-prefix"(input, pattern, replacement) {
      if (!pattern.length) return {err: "empty prefix"};
      const offsets = [];
      let length = input.length;
      for (let i = 0; i + pattern.length <= input.length;) {
        if (pattern.every((byte, j) => input[i + j] === byte)) {
          offsets.push(i);
          length += replacement.length - pattern.length;
          if (length > 1048576) return {err: "substitution exceeds Host buffer"};
          i += pattern.length;
        }
        const newline = input.indexOf(10, i);
        if (newline === -1) break;
        i = newline + 1;
      }
      if (!offsets.length) return {ok: {output: input, first: -1n, last: -1n}};
      const output = new Uint8Array(length);
      let from = 0, at = 0;
      for (const i of offsets) {
        output.set(input.subarray(from, i), at);
        at += i - from;
        output.set(replacement, at);
        at += replacement.length;
        from = i + pattern.length;
      }
      output.set(input.subarray(from), at);
      const first = offsets.at(-1);
      return {ok: {output, first: BigInt(first), last: BigInt(first + pattern.length)}};
    },
    "format-ordinals"(input, binary, category, negate, prefix, suffix, upper, width) {
      const subject = binary ? input : decoder.decode(input);
      let position = 0, first = -1, last = -1, length = 0;
      const parts = [];
      for (const ch of subject) {
        const code = binary ? ch : ch.codePointAt(0);
        const start = position;
        position += binary || code < 128 ? 1 : code < 2048 ? 2 : code < 65536 ? 3 : 4;
        if (member(category, code, binary) === negate) continue;
        let digits = code.toString(16).padStart(width, "0");
        if (upper) digits = digits.toUpperCase();
        const replacement = encoder.encode(prefix + digits + suffix);
        const gap = input.subarray(last < 0 ? 0 : last, start);
        length += gap.length + replacement.length;
        if (length > 1048576) return {err: "substitution exceeds Host buffer"};
        parts.push(gap, replacement);
        first = start;
        last = position;
      }
      const tail = input.subarray(last < 0 ? 0 : last);
      const output = new Uint8Array(length + tail.length);
      let at = 0;
      for (const part of parts) { output.set(part, at); at += part.length; }
      output.set(tail, at);
      return {ok: {output, first: BigInt(first), last: BigInt(last)}};
    },
  };
}
