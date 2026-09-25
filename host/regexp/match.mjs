import {matcher,matchArgs} from '../_shared/regexp.mjs';
export function read(context,...values){return matcher(context).test(...matchArgs(values));}
