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
- Ruby functions that transform strings in a browser or Node.js.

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

## Call Ruby from a browser

`Chiburu.export` gives a Ruby block a name and makes it available as a synchronous JavaScript function. The [WANI example](examples/wani/app.rb) exports an HTML escaping function.

```ruby
require 'wani/core/safe_html'

Chiburu.export(:escape) do |text|
  Wani::Core::SafeHTML.escape(text)
end
```

In the development shell above, point the checker at the `lib` directory of a trusted [WANI checkout](https://github.com/ledsun/wani/tree/c91e657e67dd8b269a1033b0577ff88ccef42bc8). It also builds a [Rack app](examples/wani/rack.rb) that calls the same method and checks both outputs against CRuby.

```sh
ruby examples/wani/check.rb /path/to/wani/lib
```

The [slide splitting check](examples/wani/check_slides.rb) removes a leading BOM, normalizes CRLF and calls WANI’s `front_matter` and `split_slides` in order. It compares the configuration, slide text, warning counts and exceptions with CRuby. JSON numbers and intermediate integer results, including `time_limit * 60_000`, must fit the signed 61-bit integer range. The check stops before Markdown rendering. Supply the `lib` directories for WANI and its dependencies. Pass `--bench` to time splitting and JSON generation for 1, 10 and 50 slides after warmup.

```sh
ruby examples/wani/check_slides.rb /path/to/wani/lib /path/to/kramdown/lib /path/to/kramdown-parser-gfm/lib /path/to/rexml/lib /path/to/rouge/lib
```

The [code block check](examples/wani/check_codeblock.rb) uses documents consisting of one indented code block. The Wasm entry calls Kramdown’s `parse_codeblock` and WANI’s `SafeHTML#render`. It compares the HTML with the output of WANI’s full document parser on CRuby.

```sh
ruby examples/wani/check_codeblock.rb /path/to/wani/lib /path/to/kramdown/lib /path/to/kramdown-parser-gfm/lib /path/to/rexml/lib /path/to/rouge/lib
```

The [list item check](examples/wani/check_list_line.rb) calls Kramdown’s `parse_first_list_line`. It compares the text, indentation and matches of the three generated regular expressions with CRuby. It checks individual lines and does not parse nested lists.

The [attribute list check](examples/wani/check_attributes.rb) calls Kramdown’s `parse_attribute_list` on both CRuby and Wasm. It compares IDs, classes, titles and references, including repeated attributes and escaped quotes.

The [option check](examples/wani/check_options.rb) compares Kramdown’s `Options.parse` with CRuby on valid and invalid inputs. It covers YAML for `typographic_symbols`, `syntax_highlighter_opts` and `link_defs` (including the implicit nil title for a single URL), integer notation for `footnote_nr`, mixed entity names and code points for `smart_quotes`, and duplicate levels and ranges for `toc_levels`. Adding the GFM library path also checks the conversion of comma-separated `gfm_quirks` entries to Symbols.

```sh
ruby examples/wani/check_list_line.rb /path/to/kramdown/lib /path/to/rexml/lib
ruby examples/wani/check_attributes.rb /path/to/kramdown/lib /path/to/rexml/lib
ruby examples/wani/check_options.rb /path/to/kramdown/lib /path/to/rexml/lib /path/to/kramdown-parser-gfm/lib
```

The [recursive block check](examples/wani/check_blockquotes.rb) runs Kramdown’s blank line, blockquote and indented code block parsers on both CRuby and Wasm. It compares the block trees by default. With `--html` it compares the HTML that WANI’s `SafeHTML#render` produces from those trees. Both checks skip inline parsing.

The [definition check](examples/wani/check_definitions.rb) combines footnotes, links, abbreviations and paragraphs. It compares block types, values and children before inline parsing, including definitions nested inside footnotes.

The [element conversion check](examples/wani/check_element_converter.rb) sends empty HTML elements to Kramdown’s converter. It checks the types and order of elements after conversion against CRuby, including aliases, repeated tags and names without a conversion method. For `<code>` elements with text, it also compares the decoded content. For links with multiple text children, it checks the child types and their order after character references expand.

The [character reference check](examples/wani/check_entities.rb) compares every named Kramdown entity and a sample of numeric references with CRuby. It checks the code point, the decoded character and whether a lookup by that number returns the same object.

```sh
ruby examples/wani/check_blockquotes.rb --html /path/to/wani/lib /path/to/kramdown/lib /path/to/kramdown-parser-gfm/lib /path/to/rexml/lib /path/to/rouge/lib
ruby examples/wani/check_definitions.rb /path/to/kramdown/lib /path/to/rexml/lib
ruby examples/wani/check_element_converter.rb /path/to/kramdown/lib /path/to/rexml/lib
ruby examples/wani/check_entities.rb /path/to/kramdown/lib /path/to/rexml/lib
```

Serve `app.mjs` and `app.wasm` from `examples/wani/build/app/static/release/` together. Call the function from a browser ES module.

```js
import {instantiate} from "./app.mjs";

const bytes = await (await fetch(new URL("./app.wasm", import.meta.url))).arrayBuffer();
const app = await instantiate(bytes);
console.log(app.escape("<猫>")); // &lt;猫&gt;
```

- Choose one entry per build, either `Chiburu.run` or `Chiburu.export`. Export names use ASCII letters, digits and underscores, with no leading digit. The name `then` is reserved.
- The runtime requires WasmGC and JavaScript String Builtins. Each call starts with fresh Ruby state from the build snapshot and reuses the Wasm instance. No HTTP request or environment is needed.
- Pass one JavaScript string of up to 1 MiB in UTF-8. Unpaired surrogates and invalid UTF-8 results raise `TypeError`. Oversized inputs raise `RangeError`. Uncaught Ruby exceptions raise a JavaScript `Error`.
- Static AOT must establish that the block returns a Ruby `String` on every normal return. Asynchronous host operations are unsupported.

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
