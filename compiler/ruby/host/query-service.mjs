import {createURIService} from "./uri-service.mjs";

const text = new TextEncoder();
const utf8 = new TextDecoder("utf-8", {fatal: true});
const invalidPercent = text.encode("invalid %-encoding (");

function invalidEncoding(input, encoding) {
  if (encoding === 8 && input.some(byte => byte > 127)) return "US-ASCII";
  if (encoding === 0) {
    try {
      utf8.decode(input);
    } catch {
      return "UTF-8";
    }
  }
}

function percentError(input) {
  const message = new Uint8Array(invalidPercent.length + input.length + 1);
  message.set(invalidPercent);
  message.set(input, invalidPercent.length);
  message[message.length - 1] = 41;
  return message;
}

export function createQueryService() {
  const decode = createURIService()["decode-component"];
  return {parse(input, encoding, bytesizeLimit, paramsLimit) {
    const pairs = [];
    if (input.length === 0) return {ok: {pairs, invalid: null}};
    if (input.length > bytesizeLimit) {
      return {err: `total query size exceeds limit (${bytesizeLimit})`};
    }
    const badEncoding = invalidEncoding(input, encoding);
    if (badEncoding) {
      return {ok: {pairs, invalid: text.encode(`invalid byte sequence in ${badEncoding}`)}};
    }

    // Rack checks the total before decoding any field. Include empty
    // fields and count even a body of only '&' in a single linear pass.
    let count = 1;
    for (let i = 0; i < input.length; i++) {
      if (input[i] === 38) count++;
    }
    if (count > paramsLimit) {
      return {err: `total number of query parameters (${count}) exceeds limit (${paramsLimit})`};
    }

    let start = 0;
    while (start < input.length) {
      let end = input.indexOf(38, start);
      if (end < 0) end = input.length;
      while (start < end && input[start] === 32) start++;
      if (start === end) {
        start = end + 1;
        continue;
      }
      const field = input.subarray(start, end);
      const equals = field.indexOf(61);
      const key = equals < 0 ? field : field.subarray(0, equals);
      const decodedKey = decode(key, true).ok;
      if (!decodedKey.valid) return {ok: {pairs, invalid: percentError(key)}};

      let value = null;
      if (equals >= 0) {
        const component = field.subarray(equals + 1);
        const decodedValue = decode(component, true).ok;
        if (!decodedValue.valid) return {ok: {pairs, invalid: percentError(component)}};
        value = decodedValue.output;
      }
      pairs.push([decodedKey.output, value]);
      start = end + 1;
    }
    return {ok: {pairs, invalid: null}};
  }};
}
