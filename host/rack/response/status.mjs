import {responseState} from '../../_shared/response.mjs';
import {fail} from '../../_shared/value.mjs';
export function write(context,...values){
 const state=responseState(context);state.partial();
 if(values.length!==1||state.statusSet)throw fail(500,'Rack response status already written');
 state.status=values[0];state.statusSet=true;return null;
}
