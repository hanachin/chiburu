[日本語](app.ja.md) · [README](../README.md)

# Using Chiburu::App

`Chiburu::App` is a Rack-style application with HTTP method route declarations.
The JavaScript Host matches URLs and parses request parameters. Ruby handlers produce responses.

## Your first application

Save this as `app.rb`. See [Development](development.md) to set up the build environment.

```ruby
class App < Chiburu::App
  get "/hello/:name" do
    render "Hello, #{request.params["name"]}!\n",
      content_type: "text/plain; charset=utf-8"
  end
end

Chiburu.run(App.new)
```

```sh
rake build
rake dev
curl http://127.0.0.1:3000/hello/Ada
```

The response is 200 with `Hello, Ada!` and a newline. An undefined `/missing` returns 404.
Rebuild after changing routes. Deploy the manifest and RITE/Wasm from the same build.

## From route declaration to handler

1. During the build, Chiburu runs application setup and writes the registered methods and
   patterns to `app/routes.json`. It also generates `app/routes.mjs` for Workers.
   Handler bodies remain in Ruby/RITE.
2. The Host creates URLPattern objects from the manifest and matches the request method and pathname.
3. The Host adds the matched pattern, route captures, and merged parameters to the Rack env.
4. Ruby's `call(env)` selects a handler and runs it with the application instance as `self`.
   The Host converts its Rack response into an HTTP response.

The Host does not need to know Ruby class names or handler bodies.
Node and Worker adapters use the same manifest and Ruby API.
The Host environment must provide URLPattern and the standard Request/Response/FormData APIs.

## Declaring routes

`get`, `post`, `put`, `patch`, `delete`, `head`, and `options` are class methods.
Declare them directly inside the class, as in `get "/path" do ... end`.
Blocks take no arguments. They can use `request`, `render`, and your instance helper methods.

Patterns use **URLPattern pathname syntax**, not Ruby Regexp syntax.

| Pattern | Matching pathname | Route captures |
| --- | --- | --- |
| `/hello/:name` | `/hello/Ada` | `"name" => "Ada"` |
| `/files/*` | `/files/a/b.txt` | `"0" => "a/b.txt"` |
| `/about` | `/about` | Empty Hash |

See the [URL Pattern API](https://developer.mozilla.org/en-US/docs/Web/API/URL_Pattern_API)
for groups and wildcards. The Host URL-decodes captures: `/hello/%E7%8C%AB` produces `"猫"`.
An unmatched optional capture becomes nil.

- Routes for the same method are checked in declaration order; the first match wins.
  Declare `/users/new` before `/users/:id` if it should take precedence.
- The query string is not a matching condition. `/hello/Ada?lang=ja` uses the same route.
- Methods are distinct. A GET declaration does not match HEAD or POST.
- Duplicate method/pattern pairs and invalid URLPattern syntax are build errors.
- Inheriting routes from a parent application and adding routes at request time are not currently supported.

## request.params

`request` is created lazily and cached within a request. Its currently supported accessor is
`request.params`: always a **Hash with String keys**, or `{}` when empty.
`request.body` and the complete Rack::Request interface are not provided.

The Host shallowly merges body, query, then route parameters. For duplicate keys,
**route > query > body**. For example, POST `/users/42?id=query&name=query` with JSON body
`{"id":"body","name":"body"}` produces `{"id"=>"42", "name"=>"query"}` for `/users/:id`.
Nested hashes are replaced, not recursively merged.

| Input | Values added to params |
| --- | --- |
| Query and URL-encoded forms | Strings; `user[name]` creates nesting and `tags[]` creates an Array |
| Multipart FormData | Text fields, using the same form rules |
| JSON and `application/*+json` | JSON Hashes, Arrays, numbers, booleans, nil, and strings |
| Non-object top-level JSON | Stored under the `"_json"` key |
| Other Content-Types | No parameters added from the body |

Repeated plain form keys use the last value; use `tags[]` for arrays.
Files are outside the tested scope; requests containing file parts currently return 415.
Arrays of objects such as `items[][name]`, invalid JSON, and conflicting form types return 400.
Rack response bodies are limited to 8 MiB in total. See [Memory](memory.md) for VM limits.

Parsed bodies are limited to 1 MiB including multipart framing (413 on overflow).
Forms and queries are limited to 1,024 entries and 16 levels. [VM capacity limits](vm-configuration.md) also apply.

The Host parses and passes params even when a handler does not use them.
Ruby needs no parameter parser or merge implementation. Check input values before using them:

```ruby
class App < Chiburu::App
  post "/hello" do
    name = request.params["name"]
    if name.is_a?(String)
      render "Hello, #{name}!", content_type: "text/plain; charset=utf-8"
    else
      render "name must be a String", status: 400,
        content_type: "text/plain; charset=utf-8"
    end
  end
end

Chiburu.run(App.new)
```

## render and Rack responses

```ruby
render(body, status: 200, content_type: "text/html; charset=utf-8", headers: {})
```

`body` must be a String. `render` returns a `[status, headers, [body]]` array.
It does not stop execution: use it as the handler's final expression.
There is no implicit template rendering or double-render detection. It does not escape HTML;
the examples use `text/plain` when displaying input directly.
Use lowercase header names. An explicit `"content-type"` in headers overrides content_type.

You can also return a Rack response directly, such as `[204, {}, []]`.
See [API](api.md) for response requirements.

## env and 404 responses

| env key | Value |
| --- | --- |
| `chiburu.params` | Merged Hash, present on every request |
| `chiburu.route_params` | Only the matched route's captures |
| `chiburu.route_pattern` | The original declared pattern string |

On a miss, the Host omits the last two keys. The default `Chiburu::App#call` returns
`[404, {"content-type" => "text/plain"}, ["Not Found"]]`.
Ruby decides the 404 response. You can override `call(env)` to customize it, although that
currently makes the application ineligible for static route focus optimization.
The Rack key for the HTTP method is `REQUEST_METHOD`.

## Building and focus

Setup must work in both the build Ruby and mruby. Keep registration deterministic;
do not base it on time, randomness, or request data. Add external setup files to Rake's dependencies.

Create the application before the explicit focus boundary. Route handlers and their closure
environments are included in the snapshot.

```ruby
app = App.new
Chiburu.focus
Chiburu.run(app)
```

```sh
CHIBURU_FOCUS=required rake build # Fail if specialization is unsupported
CHIBURU_FOCUS=off rake build      # Run the ordinary DSL implementation
```

Auto mode falls back to ordinary execution for unsupported specialization. Inspect
`focus_build` in `results/build.json` for the result. See [Focus](focus.md) for details.
