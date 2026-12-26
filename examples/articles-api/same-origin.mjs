// The browser client for this API lives on the same origin. Check the
// original Fetch metadata before Sinatra dispatches a route or reads D1.
function accepts(request) {
  const site = request.headers.get("sec-fetch-site");
  if (site !== null && site !== "same-origin" && site !== "none") return false;
  const origin = request.headers.get("origin");
  const referer = request.headers.get("referer");
  if (origin === null && referer === null) return true;

  const target = new URL(request.url).origin;
  if (origin !== null && origin !== target) return false;
  if (referer === null) return true;
  try {
    const source = new URL(referer);
    return (source.protocol === "http:" || source.protocol === "https:") &&
      !source.username && !source.password && source.origin === target;
  } catch {
    return false;
  }
}

// Reject before dispatch. An application middleware may inspect the response
// after the route has already committed a write.
export function sameOrigin(handler) {
  return async function fetch(request, env, ctx) {
    if (!accepts(request)) {
      return new Response(request.method === "HEAD" ? null : '{"error":"forbidden"}', {
        status: 403,
        headers: {"content-type": "application/json", "x-content-type-options": "nosniff", "cache-control": "no-store"},
      });
    }
    return handler(request, env, ctx);
  };
}
