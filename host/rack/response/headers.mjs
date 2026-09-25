import {responseState} from '../../_shared/response.mjs';
import {fail} from '../../_shared/value.mjs';
export function write(context,...values){
 const state=responseState(context);state.partial();
 if(values.length!==1||state.headersSet)throw fail(500,'Rack response headers already written');
 state.headers=values[0];state.headersSet=true;return null;
}
