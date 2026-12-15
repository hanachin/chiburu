[日本語](mruby.ja.md)

# How Chiburu uses mruby

Chiburu uses mruby 4.0's compiler, `mrbc`, to turn Ruby source into bytecode. During the build, Chiburu transpiles linked bytecode to Ruby and initializes the app inside CRuby’s `Ruby::Box`. The Rust compiler then analyzes request handling from the initialized state. See the [architecture overview](architecture.md).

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

Bundler resolves gems and load paths on the build machine. Chiburu uses them with the app source to find files referenced by `require` and `require_relative`. The diagram shows what each stage depends on. The Rake tasks may preprocess ERB or `config.ru` earlier.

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

Closures that capture the same variable share writes to it within a request. Wasm cannot evaluate new Ruby strings during a request.

## Pass initialized state from Ruby to Rust

The generated Ruby runs class definitions, inheritance and method calls on CRuby. Chiburu associates constant reads and object changes with the original instructions. It saves classes, methods, closures and object references in the IR. Sinatra route declarations run at this stage.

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
