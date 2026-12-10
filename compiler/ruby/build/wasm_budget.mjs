// Historical API name; all byte thresholds were removed in checkpoint343.
import fs from 'node:fs';
import {pathToFileURL} from 'node:url';
import {measureWasm} from './wasm_measure.mjs';
export {measureWasm, measureWasm as inspectStaticWasm};
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [wasm,report]=process.argv.slice(2);
  if (!wasm || !report) throw Error('usage: wasm_budget.mjs WASM REPORT (no size limit)');
  const result=measureWasm(fs.readFileSync(wasm));
  fs.writeFileSync(report,JSON.stringify(result,null,2)+'\n');
  console.log(JSON.stringify(result));
}
