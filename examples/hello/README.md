[日本語](README.ja.md)

# Deploy Hello to Cloudflare Workers

This example compiles a Rack app to Wasm and calls it from a Worker. It responds with `Hello, Chiburu!`.

## Build

Run from the repository root.

```sh
nix develop
pnpm install --frozen-lockfile
cargo build --release --locked --bin chiburu-analysis
APP="$PWD/examples/hello/app.rb" BUILD_DIR="$PWD/examples/hello/build" rake static:release
```

The Worker loads `app.wasm` and `app.mjs` from `examples/hello/build/static/release/`.

## Run locally

```sh
cd examples/hello
cf dev
```

Open `http://127.0.0.1:8787/`. Outside Nix, use `pnpm exec cf` in place of `cf`.

## Deploy to Cloudflare

Run from `examples/hello`. Set the Worker name in `cloudflare.config.ts`.

```sh
cf deploy --dry-run
cf auth login
cf deploy
```

After deployment, `cf deploy` prints the URL.
