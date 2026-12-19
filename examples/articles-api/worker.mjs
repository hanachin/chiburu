import wasm from "./build/static/release/app.wasm";
import {instantiate} from "./build/static/release/app.mjs";

// Link the shared instance now. Each fetch supplies its own D1 binding.
await instantiate(wasm);

const articlesPath = "/api/articles";
const jsonType = "application/json";
const bodyLimit = 32 * 1024;

async function readBody(stream) {
  if (!stream) return new Uint8Array();
  const reader = stream.getReader();
  const bytes = new Uint8Array(bodyLimit);
  let size = 0;
  try {
    while (true) {
      const {done, value} = await reader.read();
      if (done) return bytes.subarray(0, size);
      if (size + value.byteLength > bodyLimit) {
        await reader.cancel();
        return null;
      }
      bytes.set(value, size);
      size += value.byteLength;
    }
  } finally {
    reader.releaseLock();
  }
}

export default {
  async fetch(request, env) {
    let path = new URL(request.url).pathname;
    const prefix = articlesPath + "/";
    if (path.startsWith(prefix)) {
      try {
        path = prefix + decodeURIComponent(path.slice(prefix.length));
      } catch (error) {
        if (!(error instanceof URIError)) throw error;
        return new Response(request.method === "HEAD" ? null : '{"error":"not_found"}',
          {status: 404, headers: {"content-type": "application/json"}});
      }
    }

    let body = new Uint8Array();
    if (path === articlesPath && request.method === "POST") {
      const type = request.headers.get("content-type")?.split(";", 1)[0].trim().toLowerCase();
      if (type !== jsonType) {
        return Response.json({error: "expected_application_json"}, {status: 415});
      }
      body = await readBody(request.body);
      if (body === null) return Response.json({error: "payload_too_large"}, {status: 413});
    }

    try {
      const app = await instantiate(wasm, {databases: {DB: env.DB}});
      // Rack receives a JSON-only body stream, empty outside the create route.
      return await app.fetch(request, {fields: {PATH_INFO: path, CONTENT_TYPE: jsonType}, body});
    } catch (error) {
      console.error(error);
      return new Response(request.method === "HEAD" ? null : '{"error":"internal_error"}',
        {status: 500, headers: {"content-type": "application/json"}});
    }
  },
};
