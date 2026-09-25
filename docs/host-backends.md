[日本語](host-backends.ja.md)

# Host URL backends

Chiburu separates external operations behind a small Host API. A distribution contains only the URLs used by the application, so the VM can focus on Ruby control flow and data processing.

## Built-in resources

| Feature | Ruby API | Operation |
|---|---|---|
| Rack | `Host.read("rack://env")` | Read an HTTP request |
| Rack | `Host.write("rack://response", response)` | Write an HTTP response |
| JSON parse | `Host.read("json://value", text)` | Convert JSON to Ruby values |
| JSON encode | `Host.read("json://text", value)` | Convert Ruby values to JSON |
| D1 | `Host.read("d1://sql", query)` | Read SELECT results |
| D1 | `Host.write("d1://sql", query)` | Run INSERT or UPDATE |
| D1 | `Host.delete("d1://sql", query)` | Run DELETE |
| Regexp | `/pattern/`, `Regexp.new` | Match UTF-8 text in the Host |

Regexp literals are converted for JavaScript at build time. Dynamic `Regexp.new` registers a pattern for one request. Chiburu includes Regexp Ruby code and Host handlers only when the application needs them.

`Time` connects to the Web-standard clock and calendar operations. Applications that do not use time omit this connection.

Put synchronous resource handlers in `host/<scheme>/<resource>.mjs`.
For example, `host/json/value.mjs` serves `json://value`.
Export `read(context, ...values)` and/or `write(context, ...values)`.
The context belongs to one request and includes `request`, `env`, and `ctx`.
Ruby Strings arrive as Uint8Array. Use `text` from `host/_shared/value.mjs`
when text is needed. Read handlers can return nested JSON-compatible values;
Handlers may return strings, typed values, or Promises. Artifacts containing an
asynchronous backend use JSPI to suspend and resume the VM. Synchronous-only
artifacts keep the normal Wasm import path.

```ruby
value = Host.read("json://value", '{"name":"Ruby","score":1.5}')
text = Host.read("json://text", value)
```

Both JSON resources use read. They support nil, booleans, numbers, UTF-8
Strings, Arrays, and Hashes with String keys. Cycles, non-finite numbers,
invalid JSON, malformed Unicode and unsupported values are errors.
Integers are limited to JavaScript's safe range, ±(2^53−1); parsing larger
integers fails instead of silently rounding. Decimals use IEEE 754 doubles.
This is not a full implementation of the Ruby JSON gem.

Directories and filenames starting with `_` are helpers, not resources.
Use explicit-extension relative imports for helpers. A new backend requires
no central registration or VM change. `host/registry.mjs` lists built-ins for
source tests; every distribution build replaces it with a generated registry.

`bundle exec rake build` (or `rake dist`) inspects Host calls in the final
RITE and stages selected backends and their relative dependencies in `dist/`.
WASM, RITE, Worker entry, and required common modules are staged there too.
`dist/host-resources.json` records selection and unresolved calls. Old generated
files are removed on rebuild; do not edit dist by hand.

Only fresh literal URL arguments are used for pruning. Mutable variables,
dynamic URLs and unresolved reflective calls retain all available backends,
with `mode: conservative`. Missing literal resources fail the build.
Use static relative imports/re-exports or literal import()/require(). Computed
module paths cannot be staged. Install npm dependencies in the project;
Wrangler resolves and bundles them later.

Wrangler's main is `dist/worker.mjs`, and its custom build runs Rake.
Use `pnpm exec wrangler deploy --dry-run --outdir dist/bundle` to bundle without
publishing. Rake selects resources; Wrangler bundles JavaScript. Rake itself
does not require Wrangler. The Node adapter also reads dist by default.

Place Host calls after focus. Capture before focus still supports only its
existing Regexp operations; arbitrary backends are not executed at build time.
