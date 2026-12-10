// Standard JS built-in path, with byte fallback for Ruby-compatible non-UTF8.
import {createURIService} from './uri-service.mjs';
const decoder=new TextDecoder('utf-8',{fatal:true,ignoreBOM:true}),encoder=new TextEncoder();
export function createURINativeService(){
  const fallback=createURIService()['decode-component'];
  return {'decode-component'(input,form){
    try{
      const text=decoder.decode(input);
      return {ok:{valid:true,output:encoder.encode(decodeURIComponent(form?text.replace(/\+/g,' '):text))}};
    }catch(error){
      if(error instanceof URIError||error instanceof TypeError)return fallback(input,form);
      throw error;
    }
  }};
}
