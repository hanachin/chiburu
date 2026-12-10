import main from "./app.wasm";
import {instantiate} from "./app.mjs";
import {verify} from "./check.mjs";

// workerd supplies a compiled module. The provider instance belongs to the request.
async function loadFullVM() { return (await import("./full.wasm")).default; }

export default {
  async test() {
    const full = await loadFullVM();
    const {instantiate: instantiateFull} = await import("./vm/PROVIDER_RUNTIME.mjs");
    console.log(JSON.stringify(await verify(main, full, instantiate, instantiateFull)));
  },
  async fetch(request) {
    const selector = new URL(request.url).searchParams.get("op") ?? "reverse";
    let loads = 0;
    const writes = [];
    const app = await instantiate(main, {
      loadFullVM:() => { loads++; return loadFullVM(); },
      services:{stdio:{write(b) { writes.push(new TextDecoder().decode(b)); return {ok:b.length}; }}},
    });
    const reply = await app.call({PATH_INFO:"/abc", HTTP_X_FIRST:selector, HTTP_X_SECOND:selector});
    return new Response(reply.body, {status:reply.status, headers:{
      "x-provider-loads":String(loads), "x-host-writes":writes.join(","),
    }});
  },
};
