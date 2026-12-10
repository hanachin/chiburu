[日本語](development.ja.md)

# Development and validation

This guide covers changes to Chiburu itself. For application builds, see [Web applications](app.md).

## Run regression checks

Run from the repository root.

```sh
nix develop .#validation
pnpm install --frozen-lockfile
rake check:regressions
```

The task checks Ruby language features, Rack input and output, JSON, Cloudflare D1, and Access. List individual tasks with `rake -T check`.

## Inspect build stages

See [Architecture](architecture.md#build-pipeline) for the inputs and outputs of each stage.

| Command | Output |
| --- | --- |
| `rake app:prepare` | `BUILD_DIR/app-prepare/manifest.json`, listing files produced by preprocessing such as ERB expansion. |
| `rake prepare` | `BUILD_DIR/prepared.json`, containing initialized state and analysis inputs. |
| `rake static:release` | `BUILD_DIR/static/release/`, containing the Wasm and JavaScript to deploy. |

Set `APP` and `BUILD_DIR` for these commands. See also the [Ruby compiler layout](ruby-compiler-layout.md).

## Host strings

Supported operations can refer to a request-local JavaScript string when passing strings between Ruby and JavaScript. Operations that need bytes convert the string. D1 BLOBs are passed as bytes.
