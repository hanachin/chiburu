import wasm from "./build/static/release/app.wasm";
import {instantiate} from "./build/static/release/app.mjs";
import {blogServices, createWorker} from "./worker-runtime.mjs";

// Link before fetch without retaining a database or an Access identity.
export default createWorker(await instantiate(wasm, {services: blogServices()}));
