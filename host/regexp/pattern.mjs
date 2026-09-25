import {matcher} from '../_shared/regexp.mjs';
import {one,fail} from '../_shared/value.mjs';
export function read(context,...values){
 const value=one(values),match=matcher(context);
 if(!match.pattern)throw fail(501,'dynamic Regexp is not configured');
 if(!Array.isArray(value)||value.length!==2)throw fail(400,'Regexp pattern expects [source, options]');
 return match.pattern(...value);
}
