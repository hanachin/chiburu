// One non-extractable HMAC key per request. No caller-provided offset or
// identifier can select another portion of the deployment secret.
export function createBoundKeyService(secret) {
  const bytes = typeof secret === "string" && new TextEncoder().encode(secret);
  if (!bytes || bytes.length < 64) throw Error("sessionSecret must contain at least 64 bytes");
  let key;
  return {
    async "hmac-sha256"(data) {
      key ??= crypto.subtle.importKey("raw", bytes.subarray(0, 32),
        {name: "HMAC", hash: "SHA-256"}, false, ["sign"]);
      return {ok: new Uint8Array(await crypto.subtle.sign("HMAC", await key, data))};
    },
  };
}
