import wasm from "./build/static/release/app.wasm";
import {instantiate} from "./build/static/release/app.mjs";
import {createWorker} from "./worker-runtime.mjs";

export default createWorker(wasm, instantiate);
