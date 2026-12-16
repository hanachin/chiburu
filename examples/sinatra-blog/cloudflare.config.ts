import { bindings, defineConfig } from "cf/config";

const localDatabaseId = "00000000-0000-4000-8000-000000000001";
const localAudience = "local-blog";

export default defineConfig(({ mode }) => {
  const localAccess = mode === "local-access";
  const audience = localAccess ? localAudience : process.env.ACCESS_AUD;
  const origin = localAccess ? "http://127.0.0.1:8787" : process.env.ADMIN_ORIGIN;
  const databaseId = localAccess ? localDatabaseId : process.env.CHIBURU_D1_DATABASE_ID || localDatabaseId;

  return {
    worker: {
      name: "chiburu-sinatra-blog",
      entrypoint: "worker.mjs",
      compatibilityDate: "2026-10-30",
      compatibilityFlags: ["wasm_esm_integration_builtins"],
      env: {
        DB: bindings.d1({ name: "chiburu-blog", id: databaseId }),
        ACCESS_AUD: audience ? bindings.text(audience) : undefined,
        ADMIN_ORIGIN: origin ? bindings.text(origin) : undefined,
      },
      access: localAccess ? {
        dev: { aud: localAudience, identity: { email: "editor@example.com" } },
      } : undefined,
    },
  };
});
