import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';

const [directory, mode] = process.argv.slice(2);
const {instantiate} = await import(pathToFileURL(resolve(directory, 'app.mjs')));
const wasm = await readFile(resolve(directory, 'app.wasm'));
const stdio = {read: () => ({ok: new Uint8Array()}), write: bytes => ({ok: bytes.length})};
const app = await instantiate(wasm, {services: {stdio}});
const cases = [
  {method: 'GET', query: 'q=from+query&post[body]=%E6%B2%96%E7%B8%84&items[][name]=a&items[][name]=b',
    expected: 'from query|沖縄|b'},
  {method: 'POST', query: 'q=query', body: 'q=form&post[body]=%3D%26+%E6%B2%96%E7%B8%84&items[][name]=Tom&items[][name]=Ruby',
    expected: 'form|=& 沖縄|Ruby'},
  {method: 'GET', query: 'q=first& +q=ignored&q=last&post[body]=a%2Bb&items[][name]=a&items[][name]=b',
    expected: 'last|a+b|b'},
  {method: 'POST', query: 'q=search&post[body]=query&items[][name]=ignored',
    body: 'q=title&post[body]=%E6%9C%AC%E6%96%87%0A2&items[][name]=a&items[][meta][x]=1&items[][meta][y]=2&items[][meta][x]=3&items[][name]=b',
    expected: 'title|本文\n2|b'},
];
if (mode === '--errors') {
  cases.push(
    {method: 'GET', query: 'q=%ZZ', status: 400, expected: 'Invalid parameters'},
    {method: 'GET', query: 'q=scalar&q[]=array', status: 400, expected: 'Invalid parameters'},
    {method: 'POST', query: '', body: 'q=%ZZ', status: 400, expected: 'Invalid parameters'},
    {method: 'POST', query: '', body: 'q=scalar&q[]=array', status: 400, expected: 'Invalid parameters'},
  );
}
for (const {method, query, body = '', status = 200, expected} of cases) {
  const bytes = new TextEncoder().encode(body);
  const env = {REQUEST_METHOD: method, PATH_INFO: '/', QUERY_STRING: query};
  if (method === 'POST') {
    env.CONTENT_TYPE = 'application/x-www-form-urlencoded';
    env.CONTENT_LENGTH = String(bytes.length);
  }
  const response = await app.call(env, {body: bytes});
  assert.equal(response.status, status);
  assert.equal(new TextDecoder().decode(response.body), expected);
  console.log(method, response.status, expected);
}

if (mode === '--errors') {
  const proof = JSON.parse(await readFile(resolve(directory, '../compiled/manifest.json'), 'utf8'));
  assert.equal(proof.optional_request_fields.CONTENT_TYPE, 'application/x-www-form-urlencoded');
  const wat = await readFile(resolve(directory, '../compiled/application.wat'), 'utf8');
  assert.doesNotMatch(wat, /\$scanner_run\b/);
  for (const type of ['', 'multipart/form-data; boundary=x', 'application/x-www-form-urlencodeD']) {
    await assert.rejects(() => app.call({REQUEST_METHOD: 'POST', CONTENT_TYPE: type}), /typed entry/);
  }
}
