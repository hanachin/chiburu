[日本語](mruby.ja.md)

# How Chiburu uses mruby

Chiburu uses mruby 4.1.1's compiler, `mrbc`, to turn Ruby source into bytecode. During the build, Chiburu transpiles linked bytecode to Ruby and initializes the app inside CRuby’s `Ruby::Box`. The Rust compiler then analyzes request handling from the initialized state. See the [architecture overview](architecture.md).

The Nix development shell builds `mrbc` and `mruby` from the [mruby 4.1.1 release archive](https://github.com/mruby/mruby/releases/tag/4.1.1), which includes Prism. In `nix develop .#validation`, `MRUBY_REFERENCE` selects a second build with UTF-8 and `mruby-encoding` enabled.

Both builds include [mruby’s hash pattern fix](https://github.com/mruby/mruby/commit/0e6bac0e5a7eeb3acda7c189da1dde871e1d1109) so that `in {title: String => title}` tests `String === value`. Outside Nix, apply the [same patch](../toolchain/mruby-hash-pattern.patch) to 4.1.1 before building and set `MRBC` to the resulting compiler.

Look for both `RITE0400` and `Parser: Prism-…` in `mrbc --version`. Versions 4.0 and 4.1 share the RITE format but can emit different instructions. The build records the SHA-256 of the executable so replacing the compiler invalidates cached bytecode.

## Build the app and its Gemfile dependencies together

```mermaid
flowchart TD
    Gemfile["Gemfile and Gemfile.lock"]
    App["config.ru and application source"]
    Bundler["Resolve gems with Bundler"]
    Loader["Find sources to load"]
    Prep["Preprocess Ruby"]
    Mrbc["Compile each file with mrbc"]
    Bundle["RITE bytecode and file lookup table"]
    Init["Generate Ruby and initialize"]
    Prepared["prepared.json"]
    Rust["Analyze requests and generate Wasm in Rust"]

    Gemfile --> Bundler -->|"Gem source paths"| Loader
    App --> Loader
    Loader -->|"App and dependency source"| Prep
    Prep --> Mrbc --> Bundle
    Bundle --> Init --> Prepared --> Rust
```

Bundler resolves gems and load paths on the build machine. Chiburu uses them with the app source to find files referenced by `require` and `require_relative`. The diagram shows what each stage depends on. Rake prepares the `config.ru` wrapper before the loader follows its dependencies.

`mrbc` compiles each Ruby file into RITE bytecode. Chiburu bundles the bytecode and maps each source path to its entry instructions. A `require` during initialization uses that table to find and execute the file and records that the file has been loaded. Gem support depends on the Ruby features and libraries your app uses.

## Transformation examples

### Turn config.ru into a Rack app registration

Write `config.ru` as usual.

```ruby
require_relative "app"
run App.new
```

Chiburu prepares Ruby code equivalent to the following before it runs `mrbc`.

```ruby
::Chiburu.run(::Rack::Builder.new do
  require_relative "app"
  run App.new
end.to_app)
```

The Rack DSL runs at initialization. Chiburu registers the app returned by `to_app` as the request entry point and builds any middleware chain at the same time. `require_relative` resolves paths from the original `config.ru`.

### Compile a method to bytecode

```ruby
def greet(name)
  "Hello, " + name
end
```

Here are the main instructions for the method body from `mrbc --no-optimize -v -o greet.mrb greet.rb`.

```text
STRING  R3  L[0]
MOVE    R4  R1
SEND    R3  :+  n=1
RETURN  R3
```

The instructions load the string literal, move the argument `name`, call `+`, and return its result. mruby handles the rules for compiling Ruby syntax. Chiburu determines the target of `SEND` from the receiver information available at initialization or runtime.

## Generate methods during initialization

In this example, `class_eval` defines `message` at build time. The value of `prefix` is known during initialization. A request can supply `name` later.

```ruby
class Greeting
  prefix = "Hello"
  class_eval('define_method(:message) { |name| "#{prefix}, #{name}!" }')
end
```

The generated Ruby synchronizes the caller’s local variables with a CRuby `Binding` when it runs `eval`. Chiburu extracts the bodies of methods defined in strings, compiles them with `mrbc`, and links them into the IR with the variables they capture. Methods that capture the same variable can observe each other’s changes within a request.

Chiburu also saves procs and lambdas created during initialization. Here, `label0` and `label1` each capture the `n` from their own iteration. Both methods refer to the same outer variable `prefix`, so both see its final value.

```ruby
class Labels
  prefix = "item"
  class_eval('2.times { |n| define_method("label#{n}") { prefix + n.to_s } }')
  prefix = "row"
end

Labels.new.label0 # => "row0"
Labels.new.label1 # => "row1"
```

Closures that capture the same variable share writes to it within a request.

A method retained as an `UnboundMethod` can outlive its definition in a method table. Chiburu records its body and lexical constant scope even when the generator calls `remove_method`. String paths passed to `File.read` or `File.binread` during initialization become build dependencies.

## Partial evaluation of generators

The [blog](../examples/sinatra-blog/app.rb) calls `erb :post, locals: {title: post["title"], post: post}`. The compiler knows the file name, scope class and keys before it knows the post. Sinatra locates the file and Tilt generates Ruby code. The application does not declare the same information a second time.

1. The [analyzer](../src/staged_call.rs) looks for a file-reading method on self whose result is used once, immediately, with self, a hash with known keys and an optional block. Register copies may intervene. No live alias of the intermediate object may escape.
2. The [build helper](../compiler/ruby/capture/staged_call.rb) forks a copy of the initialized Ruby::Box. It passes known arguments and only the keys of the request hash. The [recorder](../compiler/ruby/capture/staged_runtime.rb) stops at a generated `UnboundMethod#bind_call` that forwards the scope, hash and block unchanged. It records file dependencies, checks receiver fields and reports supported field writes and hash deletions. A memo table populated here must remain unobserved by request code.
3. `mrbc` compiles the generated method and its blocks. The analyzer links the result with its lexical scope and reuses it across passes. Wasm runs the method with the actual hash and block, including nested calls, `yield` and `ensure`.

With [`run Blog`](../examples/sinatra-blog/config.ru), Sinatra constructs the middleware stack and prototype on the first call. The receiver of `erb` is a request-local copy. For saved receivers the analyzer supplies the exact object reference. For request-local receivers it supplies the class, then answers field reads as the generator encounters them. The build helper allocates objects without running constructors and reconnects the known fields, preserving aliases and cycles. An empty, ordinary hash can serve as a private memo table. Reading or changing that table from request code after generation is unsupported.

The [generator subprocess](../compiler/ruby/capture/staged_call.rb) sets `Encoding.default_external` to UTF-8 and `Encoding.default_internal` to `nil`. With no explicit encoding, `File.read` reads UTF-8 and `File.binread` returns ASCII-8BIT. The parent process keeps its own settings. [String analysis](strings.md) also considers the values concatenated at request time when inferring the encoding of the generated method’s result.

Use the application build with a trusted source tree and a host that supports `fork`. A prepared snapshot alone does not contain a live Box. The copy isolates Ruby state and is not a security sandbox. The generator must use files under the application directory and depend only on values that analysis can establish before the request. Arbitrary I/O and general request-time evaluation of Ruby are outside this subset.

## Define a method during a request

Static AOT can handle a string passed to `class_eval` or `module_eval` when analysis can determine its contents.

```ruby
template = Class.new
template.class_eval("def title(text); yield(text); end")
template.new.title(env["QUERY_STRING"]) { |text| "[" + text + "]" }
```

The [generated source compiler](../compiler/ruby/capture/generated_source.rb) checks the syntax and runs `mrbc`. The [analyzer](../src/generated_code.rs) reuses the instructions for the same source and lexical constant scope. Installing the method and invoking `method_added` take effect when Ruby reaches the definition.

This form takes a single UTF-8 string containing only instance method definitions. Source locations, magic comments and `defined?` require additional preprocessing and have restrictions. Request-supplied code, arbitrary expressions that need the caller’s `Binding` and unsupported APIs are outside this scope.

## Pass initialized state from Ruby to Rust

The generated Ruby runs class definitions, inheritance and method calls on CRuby. Chiburu associates constant reads and object changes with the original instructions. It saves classes, methods, closures and object references in the IR. Sinatra route declarations run at this stage.

During initialization, [source mapping](../compiler/ruby/capture/native_source.rb) uses the line table from `mrbc -g` to translate generated Ruby frames when code calls `caller` or `caller_locations`. This lets an inheritance hook discover the file that defines a subclass, even across source files. The mapping also covers files linked by a later autoload. For transpiled methods and blocks, `Method#source_location`, `UnboundMethod#source_location` and `Proc#source_location` report where the referenced body was defined. A `Method` obtained before a redefinition keeps its original location. Native frames and code created by `eval` can differ from a direct CRuby backtrace.

When the arguments are known UTF-8 strings, the build can evaluate `File.dirname`, `File.join` and `File.expand_path` without reading the filesystem. Expansion requires an absolute path or absolute base directory and cannot depend on the build user's home directory. The resulting path can guide a template lookup at build time.

At request time, `File.join` can combine dynamic strings, including a flat array of path components. For example, Sinatra builds an absolute redirect from a request host and an article path. Wasm joins the bytes, preserves the separators Ruby would keep and checks for NUL bytes and incompatible encodings in argument order.

For a known absolute UTF-8 path under the entry file’s directory, Chiburu can also evaluate `File.exist?`, `File.file?` and `File.directory?` at build time. The path must be normalized and cannot traverse a symlink below that directory. Chiburu checks these answers again before reusing a build. The deployed Worker uses the answers from the build and has no access to the build filesystem.

C extensions loaded during initialization stay on the build machine. For example, a build-time call to `OpenSSL::Digest::SHA256.hexdigest` can leave a string in the saved state. If request handling calls the same method, Rust selects a compatible Wasm implementation. Support for native state and methods depends on the extension. Only build trusted code because `Ruby::Box` allows filesystem and network access.

Rust takes the initialized state and instructions in `prepared.json`. It uses values already known at build time, such as the route table, while retaining the operations needed for runtime inputs such as URLs and request bodies. On the static AOT path, Workers handle requests with the generated Wasm.

Chiburu also runs `mruby` as the reference for compatibility tests. That executable checks behavior, while `mrbc` generates bytecode. See [Ruby compatibility](ruby-compatibility.md).

## Implementation

- [Find Ruby source dependencies](../compiler/ruby/chiburu/lib/source_loader_plan.rb)
- [Compile files and initialize the app](../compiler/ruby/capture/project_capture.rb)
- [Generate Ruby file bodies](../compiler/ruby/capture/native_rite.rb)
- [Record calls and local variables during initialization](../compiler/ruby/capture/native_rite_runtime.rb)
- [Generate the shared core](../compiler/ruby/capture/native_core.rb)
- [Convert the initialized state to IR](../compiler/ruby/capture/native_release.rb)
- [Build task that calls the Rust compiler](../build/native_static_pipeline.rb)
