[日本語](cloudflare-d1.ja.md)

# Use Cloudflare D1 from Chiburu

The [Sinatra blog](../examples/sinatra-blog/README.md) shows the full setup, including the app build and D1 migrations.

In `config.ru`, require `chiburu/cloudflare` and register D1 binding names with the `Cloudflare::Rack` middleware. The bindings are available in each request's `env["cloudflare.env"]`. To build the example on its own, include `rack` in its Gemfile.

```ruby
# config.ru
require "chiburu/cloudflare"

class Notes
  def call(env)
    db = env["cloudflare.env"].DB
    sql = "SELECT title FROM notes WHERE id = ?"
    note = db.prepare(sql).bind(env["QUERY_STRING"].to_s).first
    if note
      [200, {"content-type" => "text/plain"}, [note["title"].to_s]]
    else
      [404, {}, ["not found"]]
    end
  end
end

use Cloudflare::Rack, d1: ["DB"]
run Notes.new
```

Use `env["cloudflare.env"]["DB"]` to look up a binding by string or symbol.

| Ruby API | Behavior or result |
| --- | --- |
| `db.prepare(sql)` | Creates a statement without executing it. |
| `stmt.bind(*values)` | Returns a statement with bound values. You can reuse the original statement. |
| `stmt.first` | Returns the first row as a hash with string keys, or `nil`. |
| `stmt.run`, `stmt.all` | Return a `Cloudflare::D1::Result` with `rows`, `changes`, and `last_row_id`. |

Ruby builds the statement in `prepare` and `bind`. Each execution call crosses into JavaScript once. The host prepares, binds, and executes the D1 statement. SQL, arguments, and results pass through a typed WIT interface, and JSPI handles the asynchronous result.

## Connect the Worker

Add `bindings.d1(...)` to `worker.env` in `cloudflare.config.ts` under the name you registered in Ruby. Pass the compiled Wasm module and the request's D1 binding to the generated JavaScript.

```js
import wasm from "./build/static/release/app.wasm";
import { instantiate } from "./build/static/release/app.mjs";

const app = await instantiate(wasm);

export default {
  fetch(request, env) {
    return app.fetch(request, { bindings: { databases: { DB: env.DB } } });
  },
};
```

With [WasmGC instance sharing](development.md#wasmgc-instance-sharing), the module-level `await instantiate(wasm)` creates the shared instance before the first `fetch`. This step requires no D1 binding and allocates no RubyState.

Keep the shared `app` free of caller data. Pass the current `env.DB` and any `accessIdentity` together in the `bindings` option of `fetch`. Only calls that omit `bindings` use the `databases` and `accessIdentity` supplied to `instantiate`.

Each call to `app.fetch` creates a fresh [RubyState](architecture.md#ruby-execution-state-and-host-bindings). While one request waits for D1, another can run on the same instance. When D1 returns, the suspended call resumes with its original RubyState and database binding.

The [service declaration](../runtime/host/services.json) maps D1 rows to Hashes. The `kind` tag selects `nil`, an integer, text, bytes or a boolean. D1 uses the [shared rules for external services](architecture.md#linking-external-services) to reuse column layouts and store Hash fields.

D1 strings can stay in JavaScript for the request when Wasm requests references. Other typed responses use UTF-8. BLOBs are passed as bytes. See [Host strings](development.md#host-strings).

## Use SELECT result types during analysis

Set `d1_migrations` in `CHIBURU_BUILD_OPTIONS` to map each binding to a migration directory. Relative paths start at the repository root.

```json
{"d1_migrations":{"DB":"examples/sinatra-blog/migrations"}}
```

The [build helper](../build/d1_columns.mjs) applies the trusted application’s `*.sql` files in filename order to a separate in-memory SQLite database for each binding. It prepares SQL literals to inspect column origins and nullability without connecting to remote D1.

For example, given `SELECT slug, title FROM posts` on a [STRICT table](https://www.sqlite.org/stricttables.html) with `title TEXT NOT NULL`, the analyzer knows that `post["title"]` is a UTF-8 String. BLOB yields an ASCII-8BIT String, and INTEGER and INT yield an Integer. Nullable columns also allow `nil`. A missing row still makes `first` return `nil`.

This applies to direct column selections from one table, including aliases and bound parameters. Dynamic SQL, computed columns, joins and non-strict tables use general rows. If a selected row escapes or is mutated and the compiler cannot prove read-only use, it rebuilds the application with general rows for all queries. Wasm rejects a reply with the wrong column count, order, names, types or nullability before Ruby can observe it. Apply the same migrations to the deployment database.

## Supported values and behavior

- Arguments include `nil`, strings, JavaScript-safe integers, finite floating-point numbers, booleans, and `Cloudflare::D1::Blob`. Static AOT restricts which argument types and counts the generated Wasm can use.
- Rows can contain `nil`, strings, safe integers, booleans, and binary strings. Floating-point results raise an error. D1 failures raise `RuntimeError` in Ruby.
- Literal SQL and its arguments are sent to the host at execution time. Statement caching and moving literal SQL into generated JavaScript are potential optimizations.
- Local checks use Node.js with JSPI and a SQLite adapter. A deployed D1 database requires separate verification with live bindings.

Run `rake check:cloudflare` to check D1 and Access through the standard `static:release` build. See the [build setup](../README.md#your-first-rack-app).
