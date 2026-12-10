import caller from './shared-caller.wasm';
import layout from './layout.json';
import plan from './plan.json';
import contract from './application.json';
import tests from './cases.json';
import {verifyShared} from './shared-verify.mjs';

export default { async test() {
  console.log(JSON.stringify(await verifyShared(caller,async ()=>(await import('./shared-vm.wasm')).default,
    layout,plan,contract,tests)));
} };
