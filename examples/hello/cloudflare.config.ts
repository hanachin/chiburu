import { defineConfig } from "cf/config";

export default defineConfig({
  worker: {
    name: "chiburu-hello",
    entrypoint: "worker.mjs",
    compatibilityDate: "2026-10-30",
  },
});
