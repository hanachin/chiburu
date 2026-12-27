export function createSecureRandomService() {
  return {
    "urlsafe-base64"(length, padding) {
      if (length > 65536) return {err: "random byte count exceeds 65536"};
      const bytes = crypto.getRandomValues(new Uint8Array(length));
      const text = btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_");
      return {ok: padding ? text : text.replace(/=+$/, "")};
    },
  };
}
