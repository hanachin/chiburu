import wasm from "./build/static/release/app.wasm";
import {instantiate} from "./build/static/release/app.mjs";

const app = await instantiate(wasm);

export default {
  async fetch(request, env) {
    try {
      return await app.fetch(request, {
        bindings: {databases: {DB: env.DB}},
        deferBody: true,
        bodyLimit: 32 * 1024,
        onBodyTooLarge: () => Response.json({error: "payload_too_large"}, {status: 413}),
      });
    } catch (error) {
      console.error(error);
      return new Response(request.method === "HEAD" ? null : '{"error":"internal_error"}',
        {status: 500, headers: {"content-type": "application/json"}});
    }
  },
};
