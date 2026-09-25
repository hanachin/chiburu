[日本語](cli.ja.md)

# Build a standalone CLI

The CLI target compiles the same Rust VM to a Linux x86-64 or macOS executable and embeds its RITE bytecode.
It needs no Ruby, Node.js, Wasm engine, or separate `.mrb` at runtime. Linux uses system libraries such as glibc and libgcc_s; macOS uses its standard system libraries. It is not a fully static executable.

```sh
CHIBURU_APP=examples/cli/echo.rb bundle exec rake build:cli
printf 'hello\n猫\n' | ./dist/cli/app
```

The default input is `app.rb`. The build never rewrites it. The output is `dist/cli/app`.
Existing `rake build` remains the Cloudflare build; `rake build:cloudflare` is an alias. Neither target overwrites the other's output. Worker rebuilding preserves `dist/cli/`, so measuring all of `dist` after both builds includes both targets.

## Build tools

Use Ruby/Rake, mrbc, Rust with std for the host, libm source, a C linker, and `strip`.
CLI-only builds do not require wasm-opt or Wasm std. `NATIVE_RUSTC` selects the compiler, falling back to `RUSTC`, then `rustc`.
`NATIVE_RUST_SYSROOT` selects a separate native sysroot. `CHIBURU_NATIVE_RUSTFLAGS` supplies additional rustc arguments, parsed without shell evaluation. `STRIP` selects the strip executable. Failed builds preserve the previous published executable.

The same `rake build:cli` command builds `dist/cli/app` for the host CPU on macOS. Build on the same OS and CPU as the target because focus capture executes a temporary target binary. `CHIBURU_CLI_TARGET`, `CHIBURU_CLI_OUTPUT`, and `CHIBURU_CLI_REPORT` override the target and paths.
## Application

```ruby
class Echo
  def call(argv)
    while (s = gets)
      puts s
    end
  end
end

app = Echo.new
Chiburu.focus
Chiburu.run(app)
```

`argv` contains Ruby-ARGV-style arguments, excluding the executable name. Empty arguments, spaces, Unicode, and option-like strings retain their order. No option parsing is performed. No `ARGV` constant is installed; use `call(argv)` or `Host.read("argv://")`.

`gets` returns one line including its newline, or nil at EOF. It returns an unterminated final line too. `puts` adds LF only if absent and flushes before stdin closes. It accepts multiple arguments, arrays, and nil; Ruby-compatible cyclic-array output is outside this version's scope. Input and arguments must be UTF-8. Invalid UTF-8 is an error.
The sample uses a regular while statement because `puts s while (s = gets)` can parse `s` as a method call.

## Host ABI

| Operation | URL | Arguments | Result |
|---|---|---|---|
| read | `stdin://` | none | String line or nil |
| read | `argv://` | none | Array[String] |
| write | `stdout://` | one String | nil |

Host.write adds no newline. Ruby gets/puts use these URLs. The VM Value and typed-frame ABI is shared with Workers; a Rust adapter replaces JS for CLI I/O.
Unsupported resources or arguments and I/O errors raise RuntimeError. Unhandled errors print diagnostics to stderr and exit 1. Normal completion exits 0; the application's return value is not an exit code.

## Focus

Native CLI builds execute initialization up to `Chiburu.focus` at build time.
Supported objects, constants, instance variables, Strings and Arrays are restored
when the executable starts, and execution resumes after the boundary. Initialization
calls are removed from residual RITE; shared reachability and type analysis select
the runtime features again. This is not direct RITE-to-Rust code generation.

- `CHIBURU_FOCUS=auto` (default): specialize supported state, otherwise retain ordinary startup and report the fallback reason.
- `CHIBURU_FOCUS=required`: fail on a missing boundary or unsupported state; preserve the previously published executable.
- `CHIBURU_FOCUS=off`: run initialization at process start.

Capture itself is native Rust and needs neither Node nor Wasm. Host calls before
focus (including stdin, stdout and argv) are rejected without performing the I/O.
This preserves observable output and avoids consuming input or capturing build-time
arguments. Capture has a five-second timeout. Unsupported state such as Hashes and
closures follows the existing focus restrictions. Compiler failures are not hidden
by fallback. Runtime changes still disable method pruning until its safety contract
is reviewed; focus reports whether the methods were pruned or retained.

```sh
CHIBURU_FOCUS=required CHIBURU_APP=examples/cli/echo.rb bundle exec rake build:cli
bundle exec ruby test/integration/test-cli-focus.rb
```

## Scope

- RITE selects the native VM features. There is no Wasm-to-C conversion.
- Only stdin, stdout, and argv Host resources are supported. HTTP, JSON/Regexp JS backends, and the Time Host adapter are excluded.
- There is no GC. Old VM allocations remain until execution ends. This is not an unbounded long-running server.
- Additional native VM allocations have a default 32MiB limit. This is not a process RSS limit: fixed tables, stacks, and temporary Host buffers are separate. Existing String/Array and other capacity limits still apply.

`results/cli-build.json` records unstripped, stripped, and gzip sizes, compiler version, build settings, `focus.status`, fallback reasons and residualization details.
After building the echo example, run `bundle exec ruby test/integration/test-cli.rb` to check echo, arguments, EOF, interactive output, errors, and standalone execution.
