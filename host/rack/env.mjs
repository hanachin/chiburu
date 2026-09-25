import {rackEnvironment} from '../../rack.mjs';
import {queryParams} from '../../params-host.mjs';
export function read(context){
 if(!context.requestEnv){
  const {request,routeMatch,bodyParams}=context;
  context.requestEnv=Object.assign(rackEnvironment(request),routeMatch?.(request));
  context.requestEnv['chiburu.params']=Object.assign(Object.create(null),bodyParams,queryParams(request),context.requestEnv['chiburu.route_params']);
 }
 return context.requestEnv;
}
