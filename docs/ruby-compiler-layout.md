[日本語](ruby-compiler-layout.ja.md)

# Ruby compiler layout

The pnpm workspace includes the WIT host, JavaScript formatter, Hello, Articles API, and Sinatra blog. `pnpm install --frozen-lockfile` with pnpm 12.28.0 installs dependencies for all five packages using the root `pnpm-lock.yaml`. Outside Nix, you can select the pinned version with `corepack pnpm install --frozen-lockfile`.

## Build sources

| Directory | Role | Used by |
| --- | --- | --- |
| `compiler/ruby/capture/` | Run initialization, save core and application state, and prepare Ruby IR | `rake prepare` and source-based `rake static:release` |
| `compiler/ruby/host/` | Rack entry points, WIT contracts, and host implementations for features such as regular expressions and URIs | Initialization, Rust compilation, release JavaScript, and the reference VM |
| `compiler/ruby/emission/` | Generate and validate Wasm on the Ruby side | Ruby-side `rake build`, `rake static:reference`, and VM providers |
| `compiler/ruby/chiburu/source-loader/` | Analyze call types and exceptions and use standard RBS return contracts | Ruby-side reachability analysis |

Host checks and their fixtures live in `compiler/ruby/host/tests/` and `compiler/ruby/host/fixtures/`. The reference VM and optional VM providers have dedicated build paths and regression checks.
