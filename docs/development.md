[日本語](development.ja.md)

# Development

Chiburu builds a Worker Wasm or Linux/macOS CLI from Ruby. The build analyzes the application and includes only the required VM features and Host handlers.

## Tools

Chiburu builds with:

- Ruby 4.0.7
- Bundler 4.0.21
- Rake
- mrbc 4.0
- Rust with `wasm32-unknown-unknown`
- Binaryen 108 `wasm-opt`
- libm 0.2.16
- Node.js 24 and pnpm

`flake.nix` defines the development environment.

```sh
nix flake lock
nix develop
pnpm install --frozen-lockfile
rake doctor
```

## Build

The final `app/app.wasm` is produced by applying Binaryen 108 `wasm-opt` to the focused `.build/app-final.wasm`. The configuration uses `-Oz --converge`, declares the WebAssembly features used by Chiburu, and removes debug and producer metadata. Set `WASM_OPT` to select the executable. `results/build.json` records the input and output sizes and the exact options.

```sh
rake build
```

Main outputs:

| File | Purpose |
|---|---|
| `app/app.mrb` | RITE deployed with the application |
| `app/app.wasm` | Application-shaped VM |
| `results/build.json` | Size, focus result, and build input information |

If `app.rb` is absent, the first build creates it from `app/template.rb`. An existing `app.rb` is never overwritten.

## Run locally

Node.js adapter:

```sh
rake build
rake dev
```

Cloudflare Workers:

```sh
rake build
pnpm exec wrangler dev
```

## Deploy

```sh
rake build
pnpm exec wrangler deploy
```

`worker.mjs` loads `app/app.wasm` as a `WebAssembly.Module` and `app/app.mrb` as a Data module.

`flake.nix` selects Node.js and pnpm. `package.json` and `pnpm-lock.yaml` pin pnpm, Wrangler, and `oniguruma-to-es`. Generate `flake.lock` locally when using Nix. Use `pnpm exec wrangler dev` and `pnpm exec wrangler deploy` locally too. The project does not fetch an unpinned CLI through `npx`.

After changing `Gemfile`, regenerate the Ruby inputs with Bundler 4.0.21:

```sh
bundle lock --add-checksums
bundix --lock
```

Chiburu uses the Nixpkgs mruby 4.0.0 package for `mrbc`. The reference `mruby`
is a UTF-8-string-enabled variant of that package. It does not need a separate
mruby `gemset.nix`. Nixpkgs marks the package broken on macOS, so the flake
disables its tests there.

## Focus settings

| Setting | Purpose |
|---|---|
| `CHIBURU_FOCUS=auto` | Specialize applications that contain a focus boundary |
| `CHIBURU_FOCUS=off` | Build the ordinary runtime |
| `CHIBURU_FOCUS=required` | Require specialization to succeed |

Example:

```sh
CHIBURU_FOCUS=required rake build
```

## Test

```sh
rake test
```

Useful focused checks:

```sh
rake test:integration
rake test:focus
rake test:vm
rake test:wasm_size
```

## Rebuild generated files

```sh
rake rebuild
```

Rake tracks source and configuration inputs and regenerates only the outputs that need an update.
