import {numeric} from './value-tree.mjs';

const integer=/^-?(?:0|[1-9][0-9]*)$/;
const number=/^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$/;
const utf8=new TextEncoder();
const decodeUTF8=new TextDecoder('utf-8',{fatal:true});

function visitTokens(root,emit){
  let count=0;
  const add=(kind,text='')=>{
    if(count++>=4096)throw Error('JSON token limit');
    emit(kind,text);
  };
  const walk=(value,depth)=>{
    if(depth>32)throw Error('JSON nesting');
    if(value===null)return add(0);
    if(typeof value==='boolean')return add(value?2:1);
    if(typeof value==='string')return add(5,value);
    if(typeof value==='number')return add(4); // Projection validation only: one token per number.
    if(Object.hasOwn(value,numeric)&&number.test(value[numeric]))return add(integer.test(value[numeric])?3:4,value[numeric]);
    if(Array.isArray(value)){add(6);for(const v of value)walk(v,depth+1);add(8);return;}
    add(7);for(const [k,v] of Object.entries(value)){add(5,k);walk(v,depth+1);}add(8);
  };
  walk(root,0);
}

function requireUnicode(text){
  if(!text.isWellFormed())throw Error('WIT string');
}

export function tokenOperations(parseNumbers) {
  return {
    'parse-tokens':text=>{
      // Retain integer source text instead of rounding through JS Number.
      const value=parseNumbers(text);
      const tokens=[];
      visitTokens(value,(kind,text)=>tokens.push({kind,text}));
      return {ok:tokens};
    },
    'project-string-pair':(bytes,valueKey,lengthKey)=>{
      const input=JSON.parse(decodeUTF8.decode(bytes));
      if(valueKey!==lengthKey && input!==null && typeof input==='object' && !Array.isArray(input) &&
          Object.keys(input).length===2 && Object.hasOwn(input,valueKey) && Object.hasOwn(input,lengthKey)){
        const value=input[valueKey], body=input[lengthKey];
        if(typeof value==='string' && typeof body==='string'){
          requireUnicode(value);
          requireUnicode(body);
          return {ok:{value,'byte-length':utf8.encode(body).length}};
        }
      }
      // Keep the general codec's limits and UTF-8 errors even for a shape mismatch.
      visitTokens(input,(kind,text)=>{if(kind===5)requireUnicode(text);});
      return {ok:null};
    },
    'generate-tokens':tokens=>{
      let at=0;
      const read=depth=>{
        if(depth>32)throw Error('JSON nesting');
        const t=tokens[at++];if(!t)throw Error('JSON token underflow');
        if(t.kind===0)return 'null';if(t.kind===1)return 'false';if(t.kind===2)return 'true';
        if(t.kind===3||t.kind===4){if(!(t.kind===3?integer:number).test(t.text))throw Error('JSON numeric token');return t.text;}
        if(t.kind===5)return JSON.stringify(t.text);
        if(t.kind!==6&&t.kind!==7)throw Error('JSON container token');
        const parts=[];const keys=new Set();
        while(tokens[at]?.kind!==8){
          if(at>=tokens.length)throw Error('JSON unterminated container');
          if(t.kind===7){const key=tokens[at++];if(key.kind!==5||keys.has(key.text))throw Error('JSON object key');keys.add(key.text);parts.push(JSON.stringify(key.text)+':'+read(depth+1));}
          else parts.push(read(depth+1));
        }
        at++;return (t.kind===6?'[':'{')+parts.join(',')+(t.kind===6?']':'}');
      };
      const result=read(0);if(at!==tokens.length)throw Error('JSON trailing tokens');return {ok:result};
    }
  };
}
