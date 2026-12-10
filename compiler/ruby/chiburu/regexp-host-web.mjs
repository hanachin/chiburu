// Bundle this ESM adapter for Workers/browser environments; it has no Node API.
import {toRegExpDetails} from 'oniguruma-to-es';
import {parse} from 'oniguruma-parser/parser';
import {createRegexpReader as createReader} from './regexp-host-core.mjs';
export const createRegexpReader=()=>createReader(()=>toRegExpDetails,()=>({parse}));
