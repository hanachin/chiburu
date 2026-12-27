export function createCryptoService() {
  const subtle = crypto.subtle;
  async function gcm(operation, key, iv, aad, data) {
    if (![16, 24, 32].includes(key.length) || iv.length !== 12) {
      return {err: "invalid AES-GCM key or IV length"};
    }
    const cipher = await subtle.importKey("raw", key, "AES-GCM", false, [operation]);
    const params = {name: "AES-GCM", iv, additionalData: aad, tagLength: 128};
    try {
      return {ok: new Uint8Array(await subtle[operation](params, cipher, data))};
    } catch (error) {
      if (operation === "decrypt" && error.name === "OperationError") {
        return {err: "authentication failed"};
      }
      throw error;
    }
  }
  return {
    compare(left, right) {
      const equal = subtle.timingSafeEqual?.bind(subtle)
        ?? globalThis.process?.getBuiltinModule?.("crypto")?.timingSafeEqual;
      if (!equal) return {err: "constant-time comparison unavailable"};
      return {ok: equal(left, right)};
    },
    async "hmac-sha256"(key, data) {
      const secret = await subtle.importKey("raw", key,
        {name: "HMAC", hash: "SHA-256"}, false, ["sign"]);
      return {ok: new Uint8Array(await subtle.sign("HMAC", secret, data))};
    },
    "aes-gcm-encrypt"(key, iv, aad, data) {
      return gcm("encrypt", key, iv, aad, data);
    },
    "aes-gcm-decrypt"(key, iv, aad, data) {
      return gcm("decrypt", key, iv, aad, data);
    },
  };
}
