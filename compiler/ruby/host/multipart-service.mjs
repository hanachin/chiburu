const utf8 = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});
const token = "[!#$%&'*+.^_\x60|~0-9A-Za-z-]+";
const parameter = new RegExp("[ \\t]*;[ \\t]*(?:(" + token + ")=(?:(" + token +
  ")|\"((?:[^\"\\\\\\r\\n]|\\\\[^\\r\\n])*)\"))?", "y");
const mediaType = new RegExp("^multipart/" + token, "i");

function boundaryOf(header) {
  if (!/^multipart\//i.test(header)) return null;
  const media = mediaType.exec(header);
  if (!media) return null;
  let boundary = null;
  let seen = false;
  parameter.lastIndex = media[0].length;
  while (parameter.lastIndex < header.length) {
    if (/^[ \t]*$/.test(header.slice(parameter.lastIndex))) break;
    const match = parameter.exec(header);
    if (!match) throw Error("invalid parameters in multipart content type");
    const [, rawName, unquoted, quoted] = match;
    if (!rawName) continue;
    const name = rawName.toLowerCase();
    if (name !== "boundary" && !name.startsWith("boundary*")) continue;
    if (seen) throw Error("multiple boundary parameters found in multipart content type");
    seen = true;
    if (name !== "boundary") continue;
    boundary = unquoted ?? quoted.replace(/\\(.)/g, "$1");
    if (boundary.length === 0) throw Error("empty boundary in multipart content type");
    if (boundary.length > 70) throw Error("multipart boundary size too large");
    if (!/^[\x20-\x7e]+$/.test(boundary)) throw Error("invalid multipart boundary");
  }
  return boundary;
}

// A deferred String#to_i can carry its original bytes over WIT. Consume
// the same ASCII prefix as Ruby, including underscores between digits.
function decimal(bytes) {
  let i = 0;
  while (bytes[i] === 32 || bytes[i] >= 9 && bytes[i] <= 13) i++;
  const negative = bytes[i] === 45;
  if (negative || bytes[i] === 43) i++;
  let value = 0;
  while (bytes[i] >= 48 && bytes[i] <= 57) {
    value = value * 10 + bytes[i++] - 48;
    if (bytes[i] === 95) i++;
  }
  return negative ? -value : value;
}

export function createMultipartService() {
  return {
    async parse(contentType, contentLength, input, start) {
      try {
        const declared = contentLength === null ? null : decimal(contentLength);
        if (declared === 0) return {ok: {position: start, pairs: null}};
        const boundary = boundaryOf(utf8.decode(contentType));
        if (boundary === null) return {ok: {position: start, pairs: null}};
        const remaining = input.subarray(start);
        if (declared !== null && declared < 0) {
          return {err: "incomplete multipart body"};
        }

        const body = declared === null ? remaining : remaining.subarray(0, declared);
        // The WIT text fields use UTF-8. Reject invalid bytes before the Web
        // parser can replace them with U+FFFD.
        utf8.decode(body);
        const quoted = boundary.replace(/[\\"]/g, "\\$&");
        const request = new Request("https://multipart.invalid/", {
          method: "POST",
          headers: {"content-type": 'multipart/form-data; boundary="' + quoted + '"'},
          body,
        });
        const form = await request.formData();
        const pairs = [];
        for (const [name, value] of form) {
          if (typeof value !== "string") return {err: "multipart file parts require a Rack tempfile adapter"};
          if (pairs.length + 1 >= 4096) return {err: "maximum multipart parts in content reached"};
          pairs.push([name, value]);
        }
        return {ok: {position: start + body.length, pairs}};
      } catch (error) {
        return {err: error.message};
      }
    },
  };
}
