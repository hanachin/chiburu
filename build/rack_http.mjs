// Construct the same CGI field names the compiled Rack entry admitted.
function requestHeaderName(key) {
  if (!/^HTTP_[A-Z0-9_]+$/.test(key) ||
      ["HTTP_HOST", "HTTP_PROXY", "HTTP_CONTENT_TYPE", "HTTP_CONTENT_LENGTH"].includes(key)) return null;
  return key.slice(5).replaceAll("_", "-");
}

function rackRequestFields(request, accepted, overrides, http) {
  const fields = Object.create(null);
  function put(name, value) {
    if (value != null && (!accepted || accepted.has(name))) fields[name] = value;
  }
  const url = new URL(request.url);
  put("REQUEST_METHOD", request.method);
  put("SCRIPT_NAME", "");
  put("PATH_INFO", url.pathname);
  put("QUERY_STRING", url.search.slice(1));
  put("SERVER_NAME", url.hostname);
  put("SERVER_PORT", url.port || (url.protocol === "https:" ? "443" : "80"));
  put("HTTP_HOST", url.host);
  put("CHIBURU_URL_SCHEME", url.protocol.slice(0, -1));
  put("CONTENT_TYPE", request.headers.get("content-type"));
  put("CONTENT_LENGTH", request.headers.get("content-length"));
  if (eagerHeaders) {
    // Snapshot before a body read or another JSPI suspension. Only the fields
    // with validation obligations need values in the initial WIT frame.
    const headers = new Headers(request.headers);
    const shadowed = new Set(Object.keys(overrides));
    for (const key of eagerHeaders) {
      const name = requestHeaderName(key);
      if (name) put(key, headers.get(name));
    }
    http.header = (key, probe) => {
      if (shadowed.has(key)) return null;
      const name = requestHeaderName(key);
      if (!name) return null;
      if (probe) return headers.has(name) ? "" : null;
      return headers.get(name);
    };
  } else for (const [name, value] of request.headers) {
    if (["host", "proxy", "content-type", "content-length"].includes(name) || !/^[a-z0-9-]+$/i.test(name)) continue;
    put("HTTP_" + name.toUpperCase().replaceAll("-", "_"), value);
  }
  for (const [key, value] of Object.entries(overrides)) {
    const name = key === "rack.url_scheme" ? "CHIBURU_URL_SCHEME" : key;
    if (value == null) delete fields[name];
    else fields[name] = value;
  }
  return fields;
}

const bodyTooLarge = Symbol();
const headerDecoder = new TextDecoder();

// Copy each chunk before the next read. A custom stream can reuse its
// backing buffer and the snapshot may outlive a JSPI suspension.
async function rackRequestBody(stream, limit) {
  const reader = stream.getReader();
  let bytes = new Uint8Array(), size = 0;
  try {
    for (;;) {
      const {value, done} = await reader.read();
      if (done) return bytes.subarray(0, size);
      if (value.byteLength > limit - size) {
        await reader.cancel();
        throw bodyTooLarge;
      }
      const next = size + value.byteLength;
      if (next > bytes.length) {
        const grown = new Uint8Array(Math.min(limit, Math.max(next, 256, 2 * bytes.length)));
        grown.set(bytes);
        bytes = grown;
      }
      bytes.set(value, size);
      size = next;
    }
  } finally {
    reader.releaseLock();
  }
}

async function rackFetch(callRack, request, {
  fields = {}, bindings, body, bodyLimit = 1048576, deferBody = false, measuredLength = false,
  onBodyTooLarge = () => new Response(null, {status: 413}),
} = {}) {
  if (!Number.isSafeInteger(bodyLimit) || bodyLimit < 0 || bodyLimit > 1048576) throw RangeError("bodyLimit");
  if (deferBody && (measuredLength || body !== undefined)) throw Error("cannot defer body");
  const http = {};
  const env = rackRequestFields(request, acceptedFields, fields, http);
  let response;
  try {
    if (body === undefined) {
      const stream = request.body;
      if (stream && deferBody && canDeferBody) {
        http.stream = stream;
        http.limit = bodyLimit;
        body = new Uint8Array();
      } else {
        body = stream ? await rackRequestBody(stream, bodyLimit) : new Uint8Array();
        http.owned = true;
      }
    } else if (body !== null && !(body instanceof Uint8Array)) {
      body = new TextEncoder().encode(String(body));
    }
    if (!body || body.length > bodyLimit) throw bodyTooLarge;
    if (measuredLength && (!acceptedFields || acceptedFields.has("CONTENT_LENGTH"))) {
      env.CONTENT_LENGTH = String(body.length);
    }
    response = await callRack(env, body, http, bindings);
  } catch (error) {
    if (error === bodyTooLarge) return onBodyTooLarge();
    throw error;
  }
  const headers = new Headers();
  for (const {name, value} of response.headers) headers.append(name, headerDecoder.decode(value));
  const result = new Response(request.method === "HEAD" || [204, 205, 304].includes(response.status) ? null : response.body,
    {status: response.status, headers});
  // Fetch supplies a default Content-Type for a string. Rack owns the headers.
  if (typeof response.body === "string" && !headers.has("content-type")) result.headers.delete("content-type");
  return result;
}
