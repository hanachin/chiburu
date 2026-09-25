[日本語](focus.ja.md)

# Chiburu.focus

`Chiburu.focus` marks the boundary between application initialization and execution.

```ruby
app = App.new
Chiburu.focus
Chiburu.run(app)
```

During ordinary Ruby execution it returns `nil`. During the build, Chiburu runs initialization up to this point and captures the state needed for specialization.

## What it optimizes

The second build phase uses:

- State at the focus boundary
- RITE that remains after the boundary
- Type information from TypeVM
- Reachability of internal Ruby code
- Types known from the Host and RBS

Chiburu uses this information to remove unused methods, IREPs, and runtime features.

## Where to place it

Place one focus boundary at top level.

```ruby
config = Config.new
routes = Routes.new
app = App.new(config, routes)

Chiburu.focus
Chiburu.run(app)
```

Put initialization, configuration, and class setup before the boundary. Put request-dependent execution after it.

## Build settings

| Setting | Behavior |
|---|---|
| `CHIBURU_FOCUS=auto` | Specialize when a focus boundary is present and publish a usable build |
| `CHIBURU_FOCUS=off` | Publish the ordinary build |
| `CHIBURU_FOCUS=required` | Make specialization a build requirement |

```sh
rake build
CHIBURU_FOCUS=required rake build
```

The result is recorded under `focus_build` in `results/build.json`.

Native CLI uses the same modes and snapshot/analysis pipeline via `rake build:cli`.
Its report is under `focus` in `results/cli-build.json`. Capture also runs natively,
and never performs Host I/O before the boundary. See [CLI focus](cli.md#focus).

Main statuses:

- `specialized`: the specialized build is used
- `ordinary`: the ordinary build is used
- `fallback`: auto mode uses the ordinary build

## Current boundary form

Build analysis recognizes a direct top-level `Chiburu.focus` or `Chiburu.focus()` call.
The captured state is limited to forms that can be restored into the small phase-two runtime.

A clear boundary lets Chiburu separate Ruby needed for initialization from Ruby needed for request execution, then cut both sides more precisely.
