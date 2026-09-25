import {test} from 'node:test';
import assert from 'node:assert/strict';
import compiler from '../tools/regexp-compile.cjs';
import {regexpHost} from '../regexp-host.mjs';
const matcher=(source,flags='')=>regexpHost(compiler.compile([{source,flags}]));
test('UTF-8 spans, astral characters, absent capture and empty capture',()=>{
 assert.deepEqual(matcher('(😀)(x)?()')(0,'あ😀z'),[[3,7],[3,7],null,[7,7]]);
});
test('byte start, repeated calls and zero-length matches',()=>{
 const match=matcher('あ');
 assert.deepEqual(match(0,'ああ',3),[[3,6]]);
 assert.deepEqual(match(0,'ああ',0),[[0,3]]);
 assert.equal(match(0,'ああ',6),null);
 assert.throws(()=>match(0,'あ',1),/inside/);
 assert.deepEqual(matcher('$')(0,'😀',4),[[4,4]]);
});
test('boolean matching avoids match data',()=>{
 const match=matcher('(あ)');
 assert.equal(match.test(0,'前あ後'),true);
 assert.equal(match.test(0,'前後'),false);
 assert.equal(match.test(0,'😀あ',1),true);
 assert.equal(match.test(0,'😀あ',2),false);
 assert.equal(match.test(0,'😀あ',-1),true);
 assert.equal(match.test(0,'😀あ',-3),false);
});
test('ASCII shorthand and Unicode POSIX remain distinct',()=>{
 assert.equal(matcher('\\w+')(0,'αα'),null);
 assert.deepEqual(matcher('[[:digit:]]+')(0,'１２'),[[0,6]]);
 assert.equal(matcher('\\d+')(0,'１２'),null);
 assert.deepEqual(matcher('[\\w]+')(0,'αab'),[[2,4]]);
});
test('Ruby multiline and anchors',()=>{
 assert.deepEqual(matcher('a.b','m')(0,'a\nb'),[[0,3]]);
 assert.deepEqual(matcher('^b$')(0,'a\nb\nc'),[[2,3]]);
});
test('build errors are explicit',()=>{
 assert.throws(()=>matcher('(a)?(?(1)b|c)'));
 assert.throws(()=>matcher('\\bword'));
 assert.throws(()=>matcher('a','n'));
});
test('invalid UTF-8 is rejected',()=>assert.throws(()=>matcher('.')(0,Uint8Array.of(255))));
