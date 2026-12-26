import assert from "node:assert/strict";
import {mkdtemp, rm} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {startArticlesAPI} from "./local.mjs";

const collection = "/api/articles";
const persistencePath = await mkdtemp(join(tmpdir(), "chiburu-articles-"));
const serverOptions = {persistencePath, releaseDirectory: process.argv[2]};
let server;
let passed = 0;
const post = (value) => ({method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(value)});

async function check(path, status, expected, options = {}, headers = {}) {
  const reply = await fetch(new URL(path, server.url), options);
  const label = `${options.method ?? "GET"} ${path}`;
  assert.equal(reply.status, status, label);
  assert.match(reply.headers.get("content-type"), /^application\/json(?:;|$)/i, label);
  // The body limit is enforced by the Worker before Sinatra can finish.
  if (status !== 413) assert.equal(reply.headers.get("x-content-type-options"), "nosniff", label);
  assert.equal(reply.headers.get("x-frame-options"), null, label);
  assert.equal(reply.headers.get("x-xss-protection"), null, label);
  for (const [name, value] of Object.entries(headers)) assert.equal(reply.headers.get(name), value, label);
  if (options.method === "HEAD") assert.equal(await reply.text(), "", label);
  else assert.deepEqual(await reply.json(), expected, label);
  passed++;
}

const older = {slug: "hello-chiburu", title: "Hello, Chiburu!"};
const newer = {slug: "island-notes", title: "Island notes"};
const article = {slug: "spring-notes", title: '沖縄の"春"', body: "桜が咲きました。\n🍓"};
const summary = {slug: article.slug, title: article.title};
const detail = `${collection}/${article.slug}`;

try {
  server = await startArticlesAPI(serverOptions);
  await check(collection, 200, [newer, older]);
  const {origin, protocol, hostname, host} = new URL(server.url);
  const foreign = "https://other.example";
  const forbidden = {error: "forbidden"};
  await check(collection, 200, [newer, older], {
    headers: {origin, referer: origin + "/page", "sec-fetch-site": "same-origin"},
  });
  // With no Origin, the open request environment exercises URI.parse in Ruby.
  await check(collection, 200, [newer, older], {headers: {referer: origin + "/page?q=%26#section"}});
  await check(collection, 200, [newer, older], {headers: {"sec-fetch-site": "none"}});
  for (const headers of [
    {origin: foreign}, {origin: "null"}, {origin: foreign, referer: origin},
    {referer: foreign + "/page"}, {referer: origin + "@other.example/"},
    {referer: `${protocol}//user@${host}`}, {referer: `${protocol}//${hostname}`},
    {referer: `${protocol === "http:" ? "https:" : "http:"}//${host}`},
    {referer: "https://["}, {origin, referer: foreign},
    {"sec-fetch-site": "same-site"}, {"sec-fetch-site": "cross-site", "x-requested-with": "XMLHttpRequest"},
  ]) {
    await check(collection, 403, forbidden, {headers}, {"cache-control": "no-store"});
  }
  await check(collection, 403, null, {method: "HEAD", headers: {origin: foreign}});
  const rejected = post(article);
  rejected.headers.origin = foreign;
  await check(collection, 403, forbidden, rejected);
  await check(detail, 404, {error: "not_found"});
  await check(collection, 403, forbidden, {...rejected, body: "x".repeat(32769)});
  await check("/%61pi/articles", 200, [newer, older]);
  await check("/api/articl%65s/%69sland-notes", 200, {...newer, body: "A short note from Okinawa."});
  await check(`${collection}/island-notes`, 200, {...newer, body: "A short note from Okinawa."});
  await check(`${collection}/%69sland-notes`, 200, {...newer, body: "A short note from Okinawa."});
  await check(`${collection}/unknown`, 404, {error: "not_found"});
  await check(`${collection}/bad%2Fslug`, 404, {error: "not_found"});
  await check(`${collection}/%FF`, 404, {error: "not_found"});
  await check(`${collection}/%ZZ`, 404, {error: "not_found"});
  await check(`${collection}/%FF`, 404, null, {method: "HEAD"});
  await check(`${collection}/%2569sland-notes`, 404, {error: "not_found"});
  await check("/unknown", 404, {error: "not_found"});

  const accepted = post(article);
  accepted.headers.origin = origin;
  await check(collection, 201, article, accepted, {location: detail});
  await check(detail, 200, article);
  await check(`${collection}/%73pring-notes`, 200, article);
  await check(collection, 200, [summary, newer, older]);
  await check(collection, 409, {error: "slug_already_exists"}, post({...article, body: "changed"}));
  await check(detail, 200, article);
  await check(collection, 200, null, {method: "HEAD"});
  await check(detail, 200, null, {method: "HEAD"});
  await check(`${collection}/unknown`, 404, null, {method: "HEAD"});

  await check(collection, 405, {error: "method_not_allowed"}, {method: "DELETE"}, {allow: "GET, HEAD, POST"});
  await check(`${collection}/%73pring-notes`, 405, {error: "method_not_allowed"}, {method: "DELETE"}, {allow: "GET, HEAD"});
  await check(`${collection}/%FF`, 404, {error: "not_found"}, {method: "DELETE"});
  await check(`${collection}/bad%ZZ`, 404, {error: "not_found"}, {method: "DELETE"});
  await check(`${collection}/%2573pring-notes`, 404, {error: "not_found"}, {method: "DELETE"});
  await check(detail, 405, {error: "method_not_allowed"}, post(article), {allow: "GET, HEAD"});
  await check(collection, 415, {error: "expected_application_json"}, {method: "POST", body: "{}"});
  await check(collection, 415, {error: "expected_application_json"}, {
    ...post(article), headers: {"Content-Type": "application/x-www-form-urlencoded"},
  });
  await check(collection, 415, {error: "expected_application_json"}, {
    method: "POST", headers: {"content-type": "application/jsonx"}, body: " ".repeat(32769),
  });
  await check(collection, 415, {error: "expected_application_json"}, {
    ...post(article), headers: {"content-type": "application/json, text/plain"},
  });
  await check(collection, 400, {error: "invalid_json"}, {...post(article), body: " ".repeat(32768)});
  await check(collection, 413, {error: "payload_too_large"}, {...post(article), body: " ".repeat(32769)});
  await check(collection, 400, {error: "invalid_json"}, {...post(article), body: "{"});
  await check(collection, 400, {error: "invalid_json"}, {...post(article), body: new Uint8Array([123, 255])});
  const unicode = {slug: "unicode", title: "\uFEFF題", body: "\uFEFF本文\u0000&a=1+2%ZZ"};
  await check(collection, 201, unicode, {
    method: "POST", headers: {"Content-Type": "Application/JSON; charset=UTF-8"},
    body: "\uFEFF" + JSON.stringify(unicode),
  });
  await check(`${collection}/unicode`, 200, unicode);
  const reordered = {...article, slug: "reverse-order", body: " " + "沖縄".repeat(1333) + " "};
  await check(collection, 201, reordered, post({body: reordered.body, title: reordered.title, slug: reordered.slug}),
    {location: `${collection}/${reordered.slug}`});
  await check(`${collection}/${reordered.slug}`, 200, reordered);

  for (const bad of [null, [], "article", {...article, extra: "x"}, {...article, slug: "Upper"},
    {...article, title: 12}, {...article, body: {text: article.body}},
    {...article, body: " ".repeat(8000)}, {...article, body: " \t\n"}, {...article, title: "題".repeat(67)}, {...article, body: "x".repeat(8001)},
    {title: article.title, body: article.body}]) {
    await check(collection, 422, {error: "expected_article_fields"}, post(bad));
  }

  const concurrent = {slug: "same-slug", title: "同時投稿", body: "本文"};
  const replies = await Promise.all(Array.from({length: 2}, () => fetch(new URL(collection, server.url), post(concurrent))));
  assert.deepEqual(replies.map(reply => reply.status).sort(), [201, 409]);
  await Promise.all(replies.map(reply => reply.json()));
  passed++;
  await check(`${collection}/${concurrent.slug}`, 200, concurrent);

  await server.close();
  server = await startArticlesAPI(serverOptions);
  await check(detail, 200, article);
  await check(collection, 200, [
    {slug: concurrent.slug, title: concurrent.title}, {slug: reordered.slug, title: reordered.title},
    {slug: unicode.slug, title: unicode.title}, summary, newer, older,
  ]);
  console.log(`${passed} HTTP checks passed (workerd + D1, including restart)`);
} finally {
  await server?.close();
  await rm(persistencePath, {recursive: true, force: true});
}
