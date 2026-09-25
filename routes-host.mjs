// URLPattern objects are compiled once per application, never per request.
export function routeHost(manifest){
 if(manifest?.version!==1||!Array.isArray(manifest.routes))throw Error('invalid route manifest');
 const rows=manifest.routes.map(({method,pattern})=>{
  if(!['GET','POST','PUT','PATCH','DELETE','HEAD','OPTIONS'].includes(method)||typeof pattern!=='string'||!pattern.startsWith('/'))throw Error('invalid route entry');
  return {method,pattern,url:new URLPattern({pathname:pattern})};
 });
 return request=>{
  for(const row of rows){
   if(row.method!==request.method)continue;
   const match=row.url.exec(request.url);
   if(match){
    const params=Object.create(null);
    for(const [key,value] of Object.entries(match.pathname.groups))params[key]=value===undefined?null:decodeURIComponent(value);
    return {'chiburu.route_pattern':row.pattern,'chiburu.route_params':params};
   }
  }
  return null;
 };
}
