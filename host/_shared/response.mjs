import {rackResponse} from '../../rack.mjs';
import {fail} from './value.mjs';
export function responseState(context){
 if(context.responseState)return context.responseState;
 const state={whole:null,statusSet:false,status:null,headersSet:false,headers:null,body:[]};
 state.dirty=()=>state.whole!==null||state.statusSet||state.headersSet||state.body.length>0;
 state.partial=()=>{if(state.whole!==null)throw fail(500,'whole Rack response already written');};
 context.finish=()=>{
  if(state.whole!==null)return state.whole;
  if(!state.dirty())return null;
  if(!state.statusSet||!state.headersSet)throw fail(500,'incomplete Rack response');
  const outgoing=rackResponse(state.status,state.headers,context.request.method);
  for(const value of state.body){if(Array.isArray(value)){for(const part of value)outgoing.push(part);}else outgoing.push(value);}
  return outgoing.finish();
 };
 context.responseState=state;return state;
}
