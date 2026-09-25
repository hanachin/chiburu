// Built-in registry for source tests. Builds generate a selected registry.
import * as backend0 from './d1/sql.mjs';
import * as backend1 from './json/text.mjs';
import * as backend2 from './json/value.mjs';
import * as backend3 from './rack/env.mjs';
import * as backend4 from './rack/response/body.mjs';
import * as backend5 from './rack/response/headers.mjs';
import * as backend6 from './rack/response/status.mjs';
import * as backend7 from './rack/response.mjs';
import * as backend8 from './regexp/match/data.mjs';
import * as backend9 from './regexp/match.mjs';
import * as backend10 from './regexp/pattern.mjs';
export default {
  'd1://sql':backend0,
  'json://text':backend1,
  'json://value':backend2,
  'rack://env':backend3,
  'rack://response/body':backend4,
  'rack://response/headers':backend5,
  'rack://response/status':backend6,
  'rack://response':backend7,
  'regexp://match/data':backend8,
  'regexp://match':backend9,
  'regexp://pattern':backend10
};
