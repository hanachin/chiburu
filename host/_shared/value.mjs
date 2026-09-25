const utf8=new TextDecoder('utf-8',{fatal:true});
export const fail=(status,message)=>Object.assign(Error(message),{status});
export function text(value){
 if(typeof value==='string')return value;
 const data=value instanceof Uint8Array?value:value instanceof ArrayBuffer?new Uint8Array(value):ArrayBuffer.isView(value)?new Uint8Array(value.buffer,value.byteOffset,value.byteLength):null;
 if(data){try{return utf8.decode(data);}catch{throw fail(400,'invalid UTF-8');}}
 throw fail(400,'expected String');
}
export function one(values){if(values.length!==1)throw fail(400,'resource expects one value');return values[0];}
