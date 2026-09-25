import {rackResponse} from '../../rack.mjs';
import {responseState} from '../_shared/response.mjs';
import {fail} from '../_shared/value.mjs';
export function write(context,...values){
 const state=responseState(context);
 if(state.dirty())throw fail(500,'Rack response already written');
 const response=values[0];
 if(values.length!==1||!Array.isArray(response)||response.length!==3)throw fail(500,'Rack response must be [status, headers, body]');
 const outgoing=rackResponse(response[0],response[1],context.request.method),source=response[2];
 if(!Array.isArray(source))throw fail(500,'whole Rack response body must be an Array');
 for(const part of source)outgoing.push(part);
 state.whole=outgoing.finish();return null;
}
