import wasm from "./build/static/release/app.wasm";
import {instantiate} from "./build/static/release/app.mjs";
import {createWorker} from "./worker-runtime.mjs";

// Link before fetch without retaining a database or an Access identity.
await instantiate(wasm);

export default createWorker(wasm, instantiate);
