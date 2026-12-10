import wasm from "./build/static/release/app.wasm";
import { instantiate } from "./build/static/release/app.mjs";

export default {
  async fetch(request) {
    const app = await instantiate(wasm);
    return app.fetch(request);
  },
};
