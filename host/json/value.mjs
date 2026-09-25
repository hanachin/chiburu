import {text,one,fail} from '../_shared/value.mjs';
export function read(context,...values){
 try{return JSON.parse(text(one(values)),(key,value)=>{
  if(typeof value==='number'&&(!Number.isFinite(value)||(Number.isInteger(value)&&!Number.isSafeInteger(value))))throw fail(400,'JSON number exceeds host precision');
  if(typeof value==='string'&&!value.isWellFormed())throw fail(400,'invalid Unicode in JSON String');
  if(!key.isWellFormed())throw fail(400,'invalid Unicode in JSON key');
  return value;
 });}
 catch(error){if(error.status)throw error;throw fail(400,'invalid JSON: '+error.message);}
}
