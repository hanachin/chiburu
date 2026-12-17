import wasm from "./build/static/release/app.wasm";
import { instantiate } from "./build/static/release/app.mjs";

const app = await instantiate(wasm);

export default {
  fetch(request) {
    return app.fetch(request);
  },
};
