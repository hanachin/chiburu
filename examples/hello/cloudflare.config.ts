import { defineConfig } from "cf/config";

export default defineConfig({
  worker: {
    name: "chiburu-hello",
    entrypoint: "worker.mjs",
    compatibilityDate: "2026-10-30",
    compatibilityFlags: ["wasm_esm_integration_builtins"],
  },
});
