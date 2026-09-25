import {text,one,fail} from '../_shared/value.mjs';

function query(values){
 const input=one(values);
 if(!input||typeof input!=='object'||Array.isArray(input))throw fail(400,'D1 query must be an Object');
 const sql=text(input.sql);
 const params=input.params??[];
 if(!Array.isArray(params))throw fail(400,'D1 params must be an Array');
 return {sql,params:params.map(value=>{
  if(value===null||typeof value==='boolean'||typeof value==='number'){
   if(typeof value==='number'&&!Number.isFinite(value))throw fail(400,'D1 param must be finite');
   return value;
  }
  if(typeof value==='string'||value instanceof Uint8Array||value instanceof ArrayBuffer||ArrayBuffer.isView(value))return text(value);
  throw fail(400,'unsupported D1 param');
 })};
}

function statement(context,values){
 const db=context.env?.DB;
 if(!db||typeof db.prepare!=='function')throw fail(500,'D1 binding is not configured');
 const input=query(values);
 return db.prepare(input.sql).bind(...input.params);
}

function integer(value,name){
 if(!Number.isSafeInteger(value))throw fail(500,'D1 returned invalid '+name);
 return value;
}

function rowValue(value){
 if(value===null||typeof value==='string'||typeof value==='number')return value;
 throw fail(500,'D1 returned an unsupported value');
}

export async function read(context,...values){
 const result=await statement(context,values).run();
 if(!result?.success)throw fail(500,'D1 query failed');
 if(!Array.isArray(result.results))throw fail(500,'D1 returned invalid results');
 return result.results.map(row=>Object.fromEntries(Object.entries(row).map(([key,value])=>[key,rowValue(value)])));
}

export async function write(context,...values){
 const result=await statement(context,values).run();
 if(!result?.success)throw fail(500,'D1 write failed');
 return {changes:integer(result.meta?.changes,'changes'),last_row_id:integer(result.meta?.last_row_id,'last_row_id')};
}

export async function deleteResource(context,...values){
 const result=await statement(context,values).run();
 if(!result?.success)throw fail(500,'D1 delete failed');
 return {changes:integer(result.meta?.changes,'changes')};
}

export {deleteResource as delete};
