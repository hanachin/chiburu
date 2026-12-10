import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import {pathToFileURL} from "node:url";

const release = path.resolve(process.argv[2], "static/reference");
const {instantiate} = await import(pathToFileURL(path.join(release, "app.mjs")));
const app = await instantiate(await readFile(path.join(release, "app.wasm")), {
  services: {stdio: {
    read() { throw Error("unexpected read"); },
    write() { throw Error("unexpected write"); },
  }},
});
for (const name of ["first", "second", "block", "first"]) {
  const reply = await app.call({PATH_INFO: "/" + name});
  assert.equal(reply.status, 500);
  const frames = new TextDecoder().decode(reply.body).split("\n");
  const label = name === "block" ? "<block>" : name;
  assert.match(frames[0], /backtrace\.rb:\d+:in '/);
  assert.ok(frames[0].endsWith(`'${label}'`), frames[0]);
  assert.match(frames.at(-1), /backtrace\.rb:\d+:in 'call'$/);
}
console.log(JSON.stringify({methodDescriptors: true, anonymousBlock: true, rackFrames: true}));
