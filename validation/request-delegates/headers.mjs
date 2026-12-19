import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {join} from "node:path";
import {pathToFileURL} from "node:url";

const dir = process.argv[2];
const {instantiate} = await import(pathToFileURL(join(dir, "app.mjs")));
const app = await instantiate(await readFile(join(dir, "app.wasm")));
for (const [original, forwarded, expected] of [
  [undefined, undefined, "-/-"],
  ['host="a,b";HOST=c', "host=x;proto=https,proto=http", "a,b|c/https|http"],
  ["host=kept;unsupported=y", "for=client", "-/-"],
  ["proto=http", "proto=https;bad=x", "-/-"],
  ["host=first;host=second", 'PROTO="https"', "first|second/https"],
  ["host=a", "proto=wss", "a/wss"],
  ["host=沖縄,host=🌊", 'proto="a\\🌊b"', "沖縄|🌊/a🌊b"],
  ['host="a;\\\"b";proto=https', 'host="a;\\\"b";proto=https', 'a;"b/https'],
  [";\n HOST = a ;host=b", "proto=http\nproto=https", "a|b/http|https"],
  ["for=x;".repeat(1023) + "host=a", "for=x;".repeat(1024) + "proto=b", "a/-"],
  ['host="' + "\\a".repeat(1024) + '"', 'proto="' + "\\b".repeat(1025) + '"', "a".repeat(1024) + "/-"],
]) {
  const env = {REQUEST_METHOD: "GET", PATH_INFO: "/"};
  if (original !== undefined) env.HTTP_X_ORIGINAL = original;
  if (forwarded !== undefined) env.HTTP_FORWARDED = forwarded;
  const response = await app.call(env);
  assert.equal(response.status, 200);
  assert.equal(new TextDecoder().decode(response.body), expected, JSON.stringify(env));
}
console.log("Forwarded lookups through an overridden reader and an aliased decoder passed");
