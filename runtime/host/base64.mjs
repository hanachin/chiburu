export function createBase64Service() {
  return {
    "decode-url"(bytes) {
      const bad = {err: "invalid base64"};
      let text = "";
      for (let i = 0; i < bytes.length; i += 4096) {
        text += String.fromCharCode(...bytes.subarray(i, i + 4096));
      }
      if (/[^A-Za-z0-9+/_=-]/.test(text)) return bad;
      text = text.replaceAll("-", "+").replaceAll("_", "/");
      if (!text.endsWith("=")) text += "=".repeat((4 - text.length % 4) % 4);
      try {
        const raw = atob(text);
        return btoa(raw) === text ? {ok: Uint8Array.from(raw, c => c.charCodeAt(0))} : bad;
      } catch {
        return bad;
      }
    },
  };
}
