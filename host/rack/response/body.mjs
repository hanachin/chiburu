import {responseState} from '../../_shared/response.mjs';
import {fail} from '../../_shared/value.mjs';
export function write(context,...values){
 const state=responseState(context);state.partial();
 if(values.length!==1)throw fail(500,'Rack response body write expects one value');
 state.body.push(values[0]);return null;
}
