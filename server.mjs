import http from 'node:http';
import {pathToFileURL} from 'node:url';
import {loadApp} from './bridge.mjs';
import {fail} from './services.mjs';
import {MAX_BODY_BYTES} from './params-host.mjs';

async function requestFromNode(req){
 let size=0;const chunks=[];
 for await(const chunk of req){size+=chunk.length;if(size>MAX_BODY_BYTES)throw fail(413,`body exceeds ${MAX_BODY_BYTES} bytes`);chunks.push(chunk);}
 const scheme=req.socket.encrypted?'https':'http',host=req.headers.host??'localhost',url=new URL(req.url,`${scheme}://${host}`);
 const headers=new Headers();for(let i=0;i<req.rawHeaders.length;i+=2)headers.append(req.rawHeaders[i],req.rawHeaders[i+1]);
 const body=chunks.length?Buffer.concat(chunks):undefined;
 const request=new Request(url,{method:req.method,headers,...(body&&req.method!=='GET'&&req.method!=='HEAD'?{body,duplex:'half'}:{})});
 Object.defineProperty(request,'cf',{value:{httpProtocol:'HTTP/'+req.httpVersion},configurable:true});
 return request;
}
async function writeNodeResponse(res,response){
 const headers=Object.create(null);for(const [name,value] of response.headers)headers[name]=value;
 res.writeHead(response.status,headers);res.end(Buffer.from(await response.arrayBuffer()));
}
export async function createServer(options={}){
 const fetch=await loadApp(options.wasmPath,options.bytecodePath,{log:options.log});
 let active=0;const server=http.createServer(async(req,res)=>{
  if(active>=8){res.writeHead(503);res.end('Busy\n');return;}active++;
  try{const response=await fetch(await requestFromNode(req));await writeNodeResponse(res,response);}
  catch(error){if(!res.headersSent){res.writeHead(Number(error.status)||500,{'content-type':'text/plain'});res.end((Number(error.status)?error.message:'Application failed')+'\n');}else res.destroy();if(!error.status)(options.log??console.error)(error.stack);}
  finally{active--;}
 });
 server.requestTimeout=10000;
 return {server,async close(){await new Promise(resolve=>server.close(resolve));}};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 const app=await createServer({wasmPath:process.env.WASM_PATH,bytecodePath:process.env.BYTECODE_PATH});
 app.server.listen(Number(process.env.PORT??3000),'127.0.0.1',()=>console.log(JSON.stringify({listening:app.server.address().port})));
 for(const signal of ['SIGINT','SIGTERM'])process.once(signal,async()=>{await app.close();process.exit(0);});
}
