import optionalFields from "./worker-fields.json" with {type: "json"};

const formLimit = 32 * 1024;

function reject(status, message) {
  return new Response(message, {status, headers: {"cache-control": "no-store"}});
}

// Sinatra writes exception diagnostics to rack.errors in production.
export function blogServices(log = console.error) {
  const decoder = new TextDecoder();
  return {stdio: {write(bytes) {
    log(decoder.decode(bytes));
    return {ok: bytes.length};
  }}};
}

export function createWorker(app) {
  return {
    async fetch(request, env, ctx) {
      const url = new URL(request.url);
      const admin = url.pathname === "/admin" || url.pathname.startsWith("/admin/");
      // The admin gate validates and bounds form bodies before exposing their metadata.
      const fields = {CONTENT_TYPE: null, CONTENT_LENGTH: null};
      let input = {body: new Uint8Array()};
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
          input = {
            bodyLimit: formLimit, measuredLength: true,
            onBodyTooLarge: () => reject(413, "Form too large"),
          };
          fields.CONTENT_TYPE = multipart ? header : contentType;
        }
      }

      const bindings = {databases: {DB: env.DB}, accessIdentity};
      const response = await app.fetch(request, {fields, bindings, ...input});
      if (admin) response.headers.set("cache-control", "no-store");
      return response;
    },
  };
}
