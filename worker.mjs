import appWasm from './app/app.wasm';
import appBytecode from './app/app.mrb';
import regexpMatch from './app/regexp.mjs';
import routeMatch from './app/routes.mjs';
import backends from './host/registry.mjs';
import {createWorkerHandler} from './worker-runtime.mjs';
const fetch=createWorkerHandler(appWasm,appBytecode,{regexpMatch,routeMatch,backends});
export default {fetch};
