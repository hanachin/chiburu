import caller from './caller.wasm';
import full from './full.wasm';
import plan from './plan.json';
import contract from './application.json';
import tests from './cases.json';
import {verify} from './verify.mjs';
export default { async test() { console.log(JSON.stringify(await verify(caller,full,plan,contract,tests))); } };
