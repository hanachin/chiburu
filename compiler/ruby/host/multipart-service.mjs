const utf8 = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});
const token = "[!#$%&'*+.^_\x60|~0-9A-Za-z-]+";
const mediaType = new RegExp("^multipart/" + token, "i");
const parameterName = new RegExp(token, "y");
// RFC 9110 quoted-string and quoted-pair. Both exclude control characters except HTAB.
const parameterValue = new RegExp(token + String.raw`|"(?:[^\x00-\x08\x0a-\x1f\x7f"\\]|\\[^\x00-\x08\x0a-\x1f\x7f])*"`, "y");

function failure(kind, message, consumed = 0) {
  return {err: {kind, message, consumed}};
}

function boundaryOf(header) {
  const media = mediaType.exec(header);
  if (!media) return {ok: null};
  let boundary = null;
  let seen = false;
  let i = media[0].length;
  while (i < header.length) {
    while (header[i] === " " || header[i] === "\t") i++;
    if (i === header.length) break;
    if (header[i++] !== ";") return failure("boundary", "invalid parameters in multipart content type");
    while (header[i] === " " || header[i] === "\t") i++;
    parameterName.lastIndex = i;
    const field = parameterName.exec(header);
    if (!field) continue;
    const name = field[0].toLowerCase();
    i = parameterName.lastIndex;
    if (header[i] !== "=") {
      if (name === "boundary" && /^\s+=/.test(header.slice(i))) {
        return failure("boundary", "whitespace between boundary parameter name and equal sign");
      }
      return failure("boundary", "invalid parameter in multipart content type");
    }
    parameterValue.lastIndex = i + 1;
    const match = parameterValue.exec(header);
    if (!match) return failure("boundary", "invalid parameter value in multipart content type");
    i = parameterValue.lastIndex;
    if (name !== "boundary" && !name.startsWith("boundary*")) continue;
    if (seen) return failure("boundary", "multiple boundary parameters found in multipart content type");
    seen = true;
    if (name !== "boundary") continue;
    const value = match[0];
    boundary = value[0] === '"' ? value.slice(1, -1).replace(/\\(.)/g, "$1") : value;
    if (boundary.length === 0) return failure("boundary", "empty boundary in multipart content type");
  }
  return {ok: boundary};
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
    async parse(contentType, contentLength, input, start, byteLimit, partLimit) {
      const declared = contentLength === null ? null : decimal(contentLength);
      if (declared === 0) return {ok: {position: start, pairs: null}};
      let header;
      try {
        header = utf8.decode(contentType);
      } catch {
        return failure("boundary", "invalid multipart content type");
      }
      const parsed = boundaryOf(header);
      if (parsed.err) return parsed;
      const boundary = parsed.ok;
      if (boundary === null) return {ok: {position: start, pairs: null}};
      if (byteLimit > 0 && declared > byteLimit) {
        return failure("size", "multipart Content-Length " + declared + " exceeds limit of " + byteLimit + " bytes");
      }
      if (boundary.length > 70) {
        return failure("boundary", "multipart boundary size too large (" + boundary.length + " characters)");
      }
      if (!/^[\x20-\x7e]+$/.test(boundary)) return failure("boundary", "invalid multipart boundary");
      if (declared < 0) return failure("truncated", "");

      const remaining = input.subarray(start);
      const body = declared === null ? remaining : remaining.subarray(0, declared);
      if (declared === null && byteLimit > 0 && body.length > byteLimit) {
        return failure("size", "multipart upload exceeds limit of " + byteLimit + " bytes", body.length);
      }
      // The WIT text fields use UTF-8. Reject invalid bytes before the Web
      // parser can replace them with U+FFFD.
      try {
        utf8.decode(body);
      } catch {
        return failure("unsupported", "invalid UTF-8 in multipart body", body.length);
      }
      const quoted = boundary.replace(/[\\"]/g, "\\$&");
      const request = new Request("https://multipart.invalid/", {
        method: "POST",
        headers: {"content-type": 'multipart/form-data; boundary="' + quoted + '"'},
        body,
      });
      let form;
      try {
        form = await request.formData();
      } catch (error) {
        if (!(error instanceof TypeError)) throw error;
        // Rack stops looking for an opening delimiter after a failed scan
        // of more than 16 KiB. Only rescan when FormData rejects the body.
        if (body.length > 16 * 1024) {
          const opening = "--" + boundary + "\r\n";
          const source = utf8.decode(body);
          if (!source.startsWith(opening) && !source.includes("\r\n" + opening)) {
            return failure("boundary", "multipart boundary not found within limit", body.length);
          }
        }
        // A bounded reader only reports a length mismatch when the parser
        // asks for another chunk before reaching the declared length.
        if (declared > body.length) return failure("length", "bad content body", body.length);
        return failure("truncated", "", body.length);
      }
      const pairs = [];
      for (const [name, value] of form) {
        if (typeof value !== "string") {
          return failure("unsupported", "multipart file parts require a Rack tempfile adapter", body.length);
        }
        if (partLimit > 0 && pairs.length + 1 >= partLimit) {
          return failure("parts", "Maximum total multiparts in content reached", body.length);
        }
        pairs.push([name, value]);
      }
      return {ok: {position: start + body.length, pairs}};
    },
  };
}
