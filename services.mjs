import defaults from './host/registry.mjs';
import {text,fail} from './host/_shared/value.mjs';
export {text,fail} from './host/_shared/value.mjs';
export function openServices({env,ctx,regexpMatch,routeMatch,backends=defaults}={}){
 return {
  env,ctx,
  forRequest(request,bodyParams={}){
   const context={env,ctx,request,bodyParams,regexpMatch,routeMatch};
   return {
    result:()=>context.finish?.()??null,
    call(operation,url,...values){
     operation=text(operation);url=text(url);
     if(operation!=='read'&&operation!=='write'&&operation!=='delete')throw fail(501,'host operation not implemented: '+operation);
     const backend=Object.hasOwn(backends,url)?backends[url]:null;
     const handler=backend&&Object.hasOwn(backend,operation)?backend[operation]:null;
     if(typeof handler!=='function')throw fail(501,'host resource not '+({read:'readable',write:'writable',delete:'deletable'}[operation])+': '+url);
     return handler(context,...values);
    }
   };
  }
 };
}
