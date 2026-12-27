export function createBase64Service() {
  function binary(bytes) {
    let text = "";
    for (let i = 0; i < bytes.length; i += 4096) {
      text += String.fromCharCode(...bytes.subarray(i, i + 4096));
    }
    return text;
  }
  function decode(text) {
    // atob also accepts omitted padding, whitespace and nonzero pad bits.
    const bad = {err: "invalid base64"};
    if (text.length % 4 || /[^A-Za-z0-9+/=]/.test(text)) return bad;
    try {
      const raw = atob(text);
      return btoa(raw) === text ? {ok: Uint8Array.from(raw, c => c.charCodeAt(0))} : bad;
    } catch {
      return bad;
    }
  }
  return {
    "strict-encode"(bytes) {
      return {ok: btoa(binary(bytes))};
    },
    "strict-decode"(bytes) {
      return decode(binary(bytes));
    },
    "decode-url"(bytes) {
      let text = binary(bytes).replaceAll("-", "+").replaceAll("_", "/");
      if (!text.endsWith("=")) text += "=".repeat((4 - text.length % 4) % 4);
      return decode(text);
    },
  };
}
