// Rack::Session::Encryptor::V2, serialize_json: true. The key belongs to
// the deployment, never the compiler snapshot or the generated Wasm.
export function createSessionService(secret) {
  const utf8 = new TextEncoder();
  const bytes = typeof secret === "string" && utf8.encode(secret);
  if (!bytes || bytes.length < 64) {
    const missing = () => ({err: "sessionSecret must contain at least 64 bytes"});
    return {open: missing, seal: missing};
  }

  const join = (...parts) => {
    const out = new Uint8Array(parts.reduce((sum, p) => sum + p.length, 0));
    let at = 0;
    for (const part of parts) {
      out.set(part, at);
      at += part.length;
    }
    return out;
  };
  const subtle = crypto.subtle;
  async function key(salt, usage) {
    const hmac = await subtle.importKey("raw", bytes.subarray(0, 32),
      {name: "HMAC", hash: "SHA-256"}, false, ["sign"]);
    const derived = await subtle.sign("HMAC", hmac, salt);
    return subtle.importKey("raw", derived, "AES-GCM", false, [usage]);
  }
  function params(header, iv, purpose) {
    return {name: "AES-GCM", iv, additionalData: join(header, utf8.encode(purpose)), tagLength: 128};
  }
  const random = n => crypto.getRandomValues(new Uint8Array(n));
  const empty = {ok: "{}"};
  return {
    async open(cookie, purpose) {
      if (!cookie || cookie.length > 4096 || cookie.length % 4 || /[^a-zA-Z0-9+/=]/.test(cookie)) return empty;
      let data;
      try {
        data = Uint8Array.from(atob(cookie), c => c.charCodeAt(0));
      } catch {
        return empty;
      }
      if (data.length <= 61 || data[0] !== 2) return empty;
      const decryptKey = await key(data.subarray(1, 33), "decrypt");
      let plain;
      try {
        plain = new Uint8Array(await subtle.decrypt(
          params(data.subarray(0, 33), data.subarray(33, 45), purpose),
          decryptKey, join(data.subarray(61), data.subarray(45, 61))));
      } catch (error) {
        if (error.name === "OperationError") return empty;
        throw error;
      }
      const start = 2 + plain[0] + 256 * plain[1];
      if (start >= plain.length) return empty;
      try {
        const text = new TextDecoder("utf-8", {fatal: true}).decode(plain.subarray(start));
        const value = JSON.parse(text);
        return value && typeof value === "object" && !Array.isArray(value) ? {ok: text} : empty;
      } catch {
        return empty;
      }
    },
    async seal(data, purpose) {
      const text = utf8.encode(data);
      if (text.length > 4096) return {err: "session exceeds cookie size limit"};
      const pad = 32 - (text.length + 2) % 32;
      const salt = random(32), iv = random(12);
      const header = join(Uint8Array.of(2), salt);
      const encrypted = new Uint8Array(await subtle.encrypt(params(header, iv, purpose),
        await key(salt, "encrypt"), join(Uint8Array.of(pad, 0), random(pad), text)));
      // Web Crypto appends the authentication tag. Rack puts it before the ciphertext.
      const out = join(header, iv, encrypted.subarray(-16), encrypted.subarray(0, -16));
      const wire = btoa(String.fromCharCode(...out));
      const length = (purpose || "rack.session").length + 1 + encodeURIComponent(wire).length;
      return length <= 4096 ? {ok: wire} : {err: "session exceeds cookie size limit"};
    },
  };
}
