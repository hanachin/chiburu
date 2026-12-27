export function createSecureRandomService() {
  return {
    "random-bytes"(length) {
      if (length > 65536) return {err: "random byte count exceeds 65536"};
      return {ok: crypto.getRandomValues(new Uint8Array(length))};
    },
    "urlsafe-base64"(length, padding) {
      if (length > 65536) return {err: "random byte count exceeds 65536"};
      const bytes = crypto.getRandomValues(new Uint8Array(length));
      const text = btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_");
      return {ok: padding ? text : text.replace(/=+$/, "")};
    },
  };
}
