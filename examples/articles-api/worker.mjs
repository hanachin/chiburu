import {sameOrigin} from "./same-origin.mjs";
import wasm from "./build/static/release/app.wasm";
import {instantiate} from "./build/static/release/app.mjs";

const decoder = new TextDecoder();
const stdio = {write(bytes) {
  console.error(decoder.decode(bytes));
  return {ok: bytes.length};
}};
const app = await instantiate(wasm, {services: {stdio}});

async function serve(request, env) {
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
}

export default {fetch: sameOrigin(serve)};
