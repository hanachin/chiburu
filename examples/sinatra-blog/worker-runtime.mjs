import optionalFields from "./worker-fields.json" with {type: "json"};

const formLimit = 32 * 1024;

function reject(status, message) {
  return new Response(message, {status, headers: {"cache-control": "no-store"}});
}

async function readForm(request) {
  if (!request.body) return new Uint8Array();

  const reader = request.body.getReader();
  const buffer = new Uint8Array(formLimit);
  let size = 0;
  try {
    while (true) {
      const {done, value} = await reader.read();
      if (done) return buffer.subarray(0, size);
      if (size + value.length > buffer.length) {
        await reader.cancel();
        return null;
      }
      buffer.set(value, size);
      size += value.length;
    }
  } finally {
    reader.releaseLock();
  }
}

export function createWorker(wasm, instantiate) {
  return {
    async fetch(request, env, ctx) {
      const url = new URL(request.url);
      const admin = url.pathname === "/admin" || url.pathname.startsWith("/admin/");
      // The admin gate validates and bounds form bodies before exposing their metadata.
      const fields = {CONTENT_TYPE: null, CONTENT_LENGTH: null};
      let body = new Uint8Array();
      let accessIdentity;
      if (admin) {
        if (!env.ACCESS_AUD || ctx?.access?.aud !== env.ACCESS_AUD || url.origin !== env.ADMIN_ORIGIN) {
          return reject(403, "Access required");
        }
        if (request.method === "POST" && request.headers.get("origin") !== env.ADMIN_ORIGIN) {
          return reject(403, "Origin denied");
        }

        accessIdentity = await ctx.access.getIdentity();
        if (typeof accessIdentity?.email !== "string" || accessIdentity.email.trim() === "") {
          return reject(403, "Access identity required");
        }

        if (request.method === "POST") {
          const header = request.headers.get("content-type");
          const contentType = header?.split(";", 1)[0].trim().toLowerCase();
          const multipart = contentType === "multipart/form-data";
          if (!multipart && contentType !== optionalFields.CONTENT_TYPE) return reject(415, "Form required");
          body = await readForm(request);
          if (body === null) return reject(413, "Form too large");
          fields.CONTENT_TYPE = multipart ? header : contentType;
          fields.CONTENT_LENGTH = String(body.length);
        }
      }

      const app = await instantiate(wasm, {databases: {DB: env.DB}, accessIdentity});
      const response = await app.fetch(request, {fields, body});
      if (admin) response.headers.set("cache-control", "no-store");
      return response;
    },
  };
}
