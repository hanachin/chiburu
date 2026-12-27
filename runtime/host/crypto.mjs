export function createCryptoService() {
  return {
    compare(left, right) {
      const equal = crypto.subtle.timingSafeEqual?.bind(crypto.subtle)
        ?? globalThis.process?.getBuiltinModule?.("crypto")?.timingSafeEqual;
      if (!equal) return {err: "constant-time comparison unavailable"};
      return {ok: equal(left, right)};
    },
    async "hmac-sha256"(key, data) {
      const secret = await crypto.subtle.importKey("raw", key,
        {name: "HMAC", hash: "SHA-256"}, false, ["sign"]);
      return {ok: new Uint8Array(await crypto.subtle.sign("HMAC", secret, data))};
    },
  };
}
