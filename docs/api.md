[日本語](api.ja.md)

# API

Chiburu keeps its public boundary small. Ruby runs as a Rack-style application, and Host resources are connected through `Host.read` and `Host.write`.

## Chiburu.focus

```ruby
Chiburu.focus
```

Marks the end of application initialization. It takes no arguments and returns `nil` during ordinary execution.
The build uses this boundary to specialize the Ruby that runs afterward.

## Chiburu.run

```ruby
Chiburu.run(app)
```

Runs `app.call(env)` and sends its return value to the Host as a Rack response.

Return value from `call`:

```ruby
[status, headers, body]
```

- `status`: Integer in 200..599
- `headers`: Hash with lowercase HTTP header names
- `body`: object that enumerates String chunks

An Array body is sent as one complete response. Other bodies are written in `each` order. If the body has `close`, Chiburu calls it after execution.

## Rack environment

The current environment contains:

- `REQUEST_METHOD`
- `SCRIPT_NAME`
- `PATH_INFO`
- `QUERY_STRING`
- `SERVER_NAME`
- `SERVER_PORT`
- `SERVER_PROTOCOL`
- `rack.url_scheme`
- `CONTENT_TYPE`
- `CONTENT_LENGTH`
- `HTTP_*`

`CONTENT_TYPE` and `CONTENT_LENGTH` do not use the `HTTP_` prefix.

## Rack response

The Host validates the response before creating `Response`:

- status is 200..599
- header names are lowercase
- body chunks are Strings
- 204 and 304 have no body
- `Content-Length`, when present, matches the body size
- total response body size is at most 8 MiB
- HEAD returns no body

## Host resources

VM primitives:

```ruby
Host.read(resource)
Host.write(resource, value)
Host.delete(resource, value)
```

The former `Cloud` constant is not registered. `Host` names the execution environment without limiting it to a cloud runtime.

Resources used by the current Rack runtime:

| Resource | Direction | Value |
|---|---|---|
| `rack://env` | read | Rack environment Hash |
| `rack://response` | write | `[status, headers, body]` |
| `rack://response/status` | write | status |
| `rack://response/headers` | write | headers |
| `rack://response/body` | write | body chunk |

Composite values cross in one Host call through a typed frame instead of JSON text.

## Ruby surface

Chiburu uses mruby 4.0 as its comparison baseline and includes the Ruby features selected for the application.
See [compatibility](whole-coverage.md) for detailed class and method measurements.
