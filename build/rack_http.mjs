// Construct the same CGI field names the compiled Rack entry admitted.
function rackRequestFields(request, accepted, overrides) {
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
  for (const [name, value] of request.headers) {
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

// Buffer an unconsumed Fetch body under the WIT frame ceiling.
async function rackRequestBody(stream) {
  if (!stream) return new Uint8Array();
  const reader = stream.getReader();
  const chunks = [];
  let size = 0;
  try {
    for (;;) {
      const {value, done} = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 1048576) {
        await reader.cancel();
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  if (chunks.length === 1) return chunks[0];
  const body = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return body;
}
