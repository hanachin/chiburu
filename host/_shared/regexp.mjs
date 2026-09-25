import {fail,one} from './value.mjs';
export function matcher(context){
 if(!context.matcher){const value=context.regexpMatch;context.matcher=value?.forRequest?value.forRequest():value;}
 if(!context.matcher)throw fail(501,'static Regexp is not configured');
 return context.matcher;
}
export function matchArgs(values){const value=one(values);if(!Array.isArray(value)||value.length!==3)throw fail(400,'Regexp match expects [id, subject, offset]');return value;}
