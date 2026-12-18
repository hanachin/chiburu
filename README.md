[日本語](README.ja.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/chiburu-logo-transparent-white.svg">
  <img src="docs/images/chiburu-logo-transparent-black.svg" alt="Chiburu" width="180">
</picture>

# Chiburu

**Focus on the edge, and let Ruby shine.**

Chiburu compiles Ruby Rack apps to WebAssembly (Wasm) for Cloudflare Workers. It initializes your app at build time and generates the code needed to handle requests, to make Ruby shine at the edge.

Chiburu takes its name from *chiburuu*, the Okinawan word for “head.”

> Chiburu is under development. Supported Ruby features and build commands may change.

## What you can build

- Small web apps with Rack.
- JSON APIs and pages rendered with ERB in Sinatra.
- Apps that store data in Cloudflare D1 and read Cloudflare Access identity data from Ruby.

## Your first Rack app

Use Nix with flakes enabled on Linux or Apple Silicon macOS. Start at the repository root. Each example writes its build output to its own `build/` directory.

Build only trusted apps and dependencies. [Initialization](docs/mruby.md) runs their Ruby code on the build machine, with access to files and the network.

```sh
nix develop
pnpm install --frozen-lockfile
cargo build --release --locked --bin chiburu-analysis

app_dir="$PWD/examples/hello"
APP="$app_dir/app.rb" BUILD_DIR="$app_dir/build" rake static:release
```

The build produces `app.wasm` and `app.mjs` in `examples/hello/build/static/release/`. Standalone static AOT apps [share a WasmGC instance](docs/development.md#wasmgc-instance-sharing) by default. Each call has its own state, so you can reuse the app across requests.

Call the app from Node.js.

```sh
node --input-type=module - <<'JS'
import { readFile } from "node:fs/promises";
import { instantiate } from "./examples/hello/build/static/release/app.mjs";

const wasm = await readFile("./examples/hello/build/static/release/app.wasm");
const app = await instantiate(wasm);
const response = await app.call({ REQUEST_METHOD: "GET", PATH_INFO: "/" });
console.log(response.status, new TextDecoder().decode(response.body).trim());
JS
```

You should see `200 Hello, Chiburu!`. The entry point is in the [Hello Ruby source](examples/hello/app.rb).

`instantiate(wasm)` enables WebAssembly JavaScript String Builtins when needed. If you pass a precompiled module, use the [host string compilation options](docs/development.md#host-strings).

To run this sample on Cloudflare Workers, follow the [Hello deployment guide](examples/hello/README.md).

## More guides

| Goal | Guide |
| --- | --- |
| Build your own Rack app | [Web applications](docs/app.md) |
| Accept JSON in Sinatra and store data in D1 | [Articles API](examples/articles-api/README.md) |
| Render ERB pages and protect publishing with Access | [Sinatra blog](examples/sinatra-blog/README.md) |
| Connect a Worker to D1 | [Cloudflare D1](docs/cloudflare-d1.md) |
| Check Ruby and gem support | [Ruby compatibility](docs/ruby-compatibility.md) |
| Understand builds and request handling | [Architecture](docs/architecture.md) |
| Understand how type analysis determines what stays in Wasm | [Type analysis for request handling](docs/type-analysis.md) |
| See why a larger Wasm file can execute fewer instructions | [Optimization trade-offs](docs/optimization-models.md) |
| Follow a Ruby String between Wasm and JavaScript | [Ruby string architecture](docs/strings.md) |
| Check license terms and notices | [Licenses and third-party software](docs/notices.md) |
| Develop and validate the compiler | [Development and validation](docs/development.md) |
