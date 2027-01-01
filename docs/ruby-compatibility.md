[日本語](ruby-compatibility.ja.md)

# Ruby compatibility

Chiburu supports basic features of mruby 4.1.1, including Array, Hash, String, blocks, and exceptions. Build your application to check the behavior of the gems and standard libraries it uses.

When the Rack application loads, each Ruby::Box starts with its own empty `ARGV`. The global `$*` refers to the same array. Reading or changing it leaves the builder’s command-line arguments untouched.

During initialization, `eval`, `Binding#eval`, `class_eval`, and `module_eval` can define methods and constants. Request handlers can call the saved methods, procs, and lambdas in Wasm. Static AOT can also compile a known string of instance method definitions passed to `class_eval` or `module_eval`. Wasm cannot compile request input as Ruby or run a loaded C extension directly. See [the example and limits of generating methods](mruby.md#generate-methods-during-initialization).

In a method defined during initialization, `defined?(foo)` can find a private method on `self`. The explicit form `defined?(self.foo)` returns `nil` for that private method. Neither form calls `foo`. A missing method with a dynamic response hook can still prevent compilation.

Known file inputs and local keys can also drive [partial evaluation of generators](mruby.md#partial-evaluation-of-generators). The generated method receives the actual request values in Wasm.

Request-time GC controls, C APIs, and backticks for external commands have limitations.

## mruby 4.1 and the Chiburu runtime

The [build](mruby.md) uses the Prism version of `mrbc` from mruby 4.1.1. Initialization runs in CRuby’s `Ruby::Box`. Chiburu analyzes request handlers and compiles them to Wasm. A program can pass the parser and still fail to build if its runtime values or call targets cannot be resolved.

| Area | Behavior covered |
|---|---|
| Syntax | Interpolation such as `"#$global #@ivar #@@cvar"`, string patterns and array rest patterns, numbered parameters and `break` with a value |
| Hash patterns | In a request handler, `in {title:, body:}` calls `key?` and `[]` on the hash returned by `deconstruct_keys`. The pattern supplies symbol keys. The hash implementation determines whether these also match string keys. |
| Dispatch | Protected calls check the caller’s `self`. Private `method_missing`, conversions such as `Kernel.Integer` and bare `nil?` in conditions work. |
| Comparison | Recursive containers continue comparing the remaining elements after revisiting the same pair. Large integers retain their precision during comparison and sorting. |
| Arrays | With no arguments, `intersection` copies the array including duplicates. With arguments, it returns elements common to every array. Calling `reverse!` on a frozen array raises `FrozenError` at any length. |
| Records | `Data#with` returns a frozen copy with only the specified members updated. Calling it without arguments returns the original object. |
| Symbols | `Symbol#[]` and `slice` return slices of the name as strings. The methods `=~`, `match` and `match?` also operate on the name. The expression `nil =~ pattern` returns `nil`. |
| Paths | `File.join` combines path components and nested arrays using `/` without accessing the filesystem. For example, `File.join(["/blog/", "/posts"])` returns `"/blog/posts"`. A NUL byte or recursive array raises `ArgumentError`. |
| Strings | UTF-8 rejects overlong forms, surrogates and values above U+10FFFF. `scrub` replaces each malformed subpart. For example, `"\xe3\x81".scrub('?')` returns `"?"` and `"\xc0\xaf".scrub('?')` returns `"??"`. Binary strings retain their bytes. |

For a runtime String, `lines` and the block forms of `lines` and `each_line` support a separator and `chomp:` value known at build time. The default separator keeps LF and CRLF unless chomped. An empty separator selects paragraph mode. The Wasm loop builds the records before yielding, so an early `break` still incurs the cost of splitting the entire input.

An encoding name known during analysis, such as `text.encode("UTF-8")`, selects the same conversion as the corresponding Encoding object. Encoding a UTF-8 String as UTF-8 returns an independent copy. On valid UTF-8, `gsub` and `gsub!` can match a finite set of nonempty ASCII strings with a fixed ASCII replacement. For example, `copy.gsub!(/\r\n?/, "\n")` normalizes both CRLF and lone CR without splitting multibyte characters.

Ranges created during initialization retain both endpoints and the end exclusion flag. In an index search such as `(1...rows.length).find { |i| rows[i].strip == "---" }`, Wasm stops at the first match when the lower bound is a known nonnegative integer and analysis proves the predicate has no observable effects or exceptions. The position after a match is a valid slice boundary for that same array version.

After initialization, `require` returns `false` for a statically known feature that resolves on the load path to a Ruby file already loaded during initialization. This also covers a file first loaded by `require_relative`. Wasm does not load files from the runtime filesystem.

`String#succ` and `next` propagate carries across Unicode letters and digits. For example, `"a-z".succ` returns `"b-a"`, `"９".succ` returns `"１０"`, and `"\xff\xff".b.succ.bytes` returns `[1, 0, 0]`. The block form of `scrub` works when analysis can isolate the invalid byte sequences. See the [string architecture](strings.md).

Prism accepts calls such as `f(value, &nil)` to pass no block. Declaring a parameter as in `def f(value, &nil)`, formerly accepted by mruby 4.0, is a syntax error. To reject blocks, take `&block` and check it explicitly.

Chiburu has no Ractor support and ignores the `shareable_constant_value` magic comment. Use `freeze` explicitly on values that need to be frozen.

Regular expressions use Chiburu’s `Regexp` and `MatchData` with CRuby as the reference. When `mrbc` compiles `$1` or `$&` to a method call on `$~`, the call reads Chiburu’s saved match. The Wasm module does not include mruby’s regexp engine or promise its full feature set.

A closure restored from initialization retains its captured local variables. The compiler can use `$~` and numbered captures after a supported match sets them in the restored scope. Reading match state carried across an unrepresented loop or a fresh restoration can be refused. A failed match explicitly sets `$~` to `nil`.

A block passed to `Hash#select` can read `$1` after a successful match in the same iteration. Even when `each` invokes the block indirectly, the match belongs to the scope where the block was defined. The compiler rejects a read if it cannot represent a match carried from a previous iteration or a result that depends on whether the loop ran.

`Regexp.escape` and `Regexp.quote` can quote runtime text. With a dynamic pattern and fixed flags, `Regexp.new` and `Regexp.compile` validate the pattern at construction, even when no match follows. Keep the generated `regexp.mjs` next to `app.mjs` when present. A call such as `Regexp.compile(pattern).match?(text)` can compile even when reading the pattern’s named captures would require metadata unavailable during analysis.

The development interpreter and the Edge runtime expose different APIs. Requests have no bindings to the build machine’s environment, processes or signals through `mruby-env`, `mruby-process` or `mruby-signal`. The runtime also excludes `IO.pipe`, `Task::Queue` and the optional `mruby-string-bitops` extension. The guest’s `RUBY_VERSION` describes the CRuby compatibility target. Use the toolchain to identify the compiler version.

Run `nix develop .#validation -c rake check:native_rite check:mruby41` to exercise initialization and request handling. The request tests compare Rack responses from generated Wasm with mruby 4.1.1 and CRuby. CRuby supplies the expected regexp results.

## Computed method names

When the method table of an initialized class or module is known, Chiburu can narrow the names for which `method_defined?` returns true.

```ruby
name = "render_#{tag}"
if self.class.method_defined?(name)
  send(name, value)
end
```

Here the candidates are visible public and protected methods starting with `render_`, including inherited methods. Private definitions and `undef` shadow ancestor entries. If the name is still the same at the call, `send`, `__send__` and `public_send` use ordinary lookup for each candidate on the actual receiver. This preserves aliases, overrides and the visibility check for `public_send`.

Each possible implementation must compile. A write to the name after the check can leave the selector unknown, in which case compilation stops.

## Object lifetime and GC

Static AOT [keeps objects from the initialization image alive for each RubyState](architecture.md#object-lifetime-in-rubystate). Mutations stay local to the request even when other requests share the Wasm instance.

| Operation | Behavior |
|---|---|
| `ObjectSpace::WeakMap#[]` | Returns the saved value when analysis proves the key is identical to a captured key. A distinct string with the same bytes does not match. Compilation rejects missing or unproven keys, insertions, updates and deletions at request time. |
| `GC.start` | Returns `nil`. WeakMap entries stay live. |
| `ObjectSpace.define_finalizer(obj, callable)` or the block form | Returns a frozen `[0, callable]`. Chiburu keeps no callback queue and runs no finalizers, even at program exit. |
| `ObjectSpace.undefine_finalizer(obj)` | Returns the target object. |

Code that relies on collection or finalization at exit can behave differently on CRuby. Use `ensure` for required cleanup.

## Request-time string operations

Static AOT uses JavaScript builtins and host helpers when they preserve Ruby string semantics in Chiburu. For example, `strip`, `lstrip`, `rstrip` and their bang variants can trim a [JS string reference](strings.md) without copying the entire string into Wasm. Wasm preserves the encoding, checks frozen state and applies mutations to the original object. Inputs without a JS string reference, including invalid UTF-8, use the original bytes.

Trimming recognizes ASCII space and the characters from `\t` through `\r` at both ends. It also removes trailing NULs. Ideographic spaces and byte order marks remain. For UTF-8, `strip` and `rstrip` use the byte count of the trimmed span as a character count. This can leave trailing spaces after multibyte characters. The bang variants trim at byte offsets.

| UTF-8 input `s` | Operation | Chiburu | CRuby 4.0.10 |
|---|---|---|---|
| `"\0a\0"` | `s.strip` | `"\0a"` | `"a"` |
| `"é" + " " * 3` | `s.rstrip` | `"é "` | `"é"` |
| `"é" + " " * 3` | `s.dup.strip!` | `"é"` | `"é"` |

The [compatibility checks](../validation/js-strings/check.mjs) pass the same inputs as JS strings and as byte sequences and compare the results.

Static AOT can compile interpolated regular expressions when the pattern and its options are known during analysis. For example, given `LOWER = /[a-z]+/`, the expression `/\A#{LOWER}\.test\z/i` matches `a.TEST` and rejects `A.test`. The nested pattern keeps its own case sensitivity. A pattern supplied by the request cannot be precompiled.

### Integer strings

`Integer(text)` and `Integer(text, base)` accept runtime strings when the base is known at compile time. The conversion checks the entire string, including any radix prefix, digit separators and surrounding ASCII whitespace. Invalid input raises `ArgumentError`. A valid number outside the signed 61-bit runtime range raises `RangeError`. Error messages may differ from CRuby.

`String#to_i(base)` and `String#hex` consume the numeric prefix after leading whitespace and a sign. The base must be a compile-time constant of 0 or 2 through 36. No digits gives zero. Overflow of the runtime integer range raises `RangeError`.

### Packing code points

When the array length is known during analysis, `[code_point].pack("U*")` accepts runtime integers. As in mruby, values outside 0 through 0x10FFFF raise `RangeError`. A surrogate code point produces a string tagged UTF-8 for which `valid_encoding?` returns false.

### HTML escaping

Ruby 4 ships Ruby implementations in `erb/util.rb` and `cgi/escape.rb` for environments without their optional C extensions. Chiburu raises `LoadError` at these two standard library import sites so it can compile the libraries' own Ruby implementations. Direct application requires and project files with the same feature names keep their usual resolution.

`rake check:erb_views` compares the output of `ERB::Util.html_escape`, `ERB::Util.h`, `CGI.escapeHTML` and `Rack::Utils.escape_html` with CRuby. ERB's `<%= ... %>` does not escape automatically. The [blog example](../examples/sinatra-blog/README.md#erb-views) validates URL path segments separately from escaping values for HTML.

## Request clocks

`Process.clock_gettime(Process::CLOCK_MONOTONIC)` reads the host's `performance.now()`.
`Process::CLOCK_REALTIME` reads `Date.now()`. Each call reads the clock at run time.
A block that closes a response body can retain the start time. A Worker clock may
stay constant between I/O events. Changing units cannot increase its resolution.

- The default unit is `:float_second`. Other units are `:float_millisecond`,
  `:float_microsecond`, `:second`, `:millisecond` and `:microsecond`. Use
  `:nanosecond` only for monotonic ticks within the runtime integer range.
  The clock ID and unit must be known during analysis.
- Floating-point times keep their binary64 representation across calls.
  Supported operations include arithmetic and comparisons with another
  reading or a numeric literal, conversion to integers, and fixed-point
  formatting such as `sprintf('%.4f', stop - start)`.
- `Process.pid` returns the virtual process ID `1` for logging. It cannot
  identify a request. Each request has an isolated RubyState with a single
  running fiber, so `Monitor.new.synchronize` executes the block in that state.

## Rack environment

`env[key]` and `env.key?(key)` accept string keys computed at run time. Assignments and deletions are visible through other expressions for the same key within the request. After `env.clear`, reads cannot recover the original input. Enumerating the whole environment with `env.each` is unsupported. The compiler rejects operations when it cannot establish key identity, including writes through a key whose contents may change. See [passing HTTP headers](app.md).

`env.fetch(key)` distinguishes a missing key from a stored `nil` or `false`. On a miss, the block receives the key. Without a block, Rack returns the supplied default or raises `KeyError`.

Static AOT supports `ENV["literal"]` for public settings supplied in `capture.environment`. Reads return frozen strings or `nil` for missing names. These settings enter the build snapshot. Worker secrets and process environment variables are never imported automatically.

### Sinatra Classic

Use `require 'sinatra'` and top-level route methods such as `get`, then
`run Sinatra::Application` in `config.ru`. Set `capture.environment` in
the [build options](app.md) to the following object.

```json
{"APP_ENV": "production", "RACK_ENV": "production"}
```

This runs Classic with Sinatra's production defaults. When the response
body closes, `Rack::CommonLogger` writes the access log to `rack.errors`.
It uses the monotonic clock described above to measure elapsed time.

Sinatra selects development when both variables are absent. Chiburu
does not change the environment or the allowed hosts automatically.
The default development stack and its source-level exception page
are outside the supported configuration.

## Reading YAML

`require 'chiburu/yaml'` enables the single-string form of `YAML.safe_load` in static AOT. The release embeds the js-yaml browser parser only when the Wasm imports this operation. The host reads the syntax tree without constructing tagged objects. Chiburu decodes the result into ordinary Ruby values owned by the current RubyState.

Use a single document with string keys, sequences, strings, booleans, nil and signed 61-bit integers. Plain `yes` and `off` become booleans. Quote them to keep them as strings. The value tree allows up to 32 nested containers and 4,096 items including keys. The encoded tree must fit within 1,048,572 bytes.

This is a subset of Psych. Aliases raise `Psych::AliasesNotEnabled`. Ruby object tags, symbols and date or time scalars are rejected. Floats, merge keys, multiple documents and unsupported tags are outside this subset. Parser errors use `Psych::SyntaxError` without source positions. The JS parser can accept different YAML syntax from libyaml. The adapter offers no keyword options, object loading or YAML writer.

## Web Crypto and OpenSSL

Use `require "chiburu/openssl"` during initialization to enable the [OpenSSL compatibility API](../lib/chiburu/openssl.rb) for requests. The Cookie store loads it automatically. The RubyState holds cipher settings and input. [Web Crypto](../runtime/host/crypto.mjs) performs encryption, decryption and HMAC.

- `OpenSSL::Cipher` supports AES-128/192/256-GCM with a 12-byte IV, a 16-byte tag and additional authenticated data. Each `update` buffers its input and returns an empty binary string. `final` returns the entire result and raises `OpenSSL::Cipher::CipherError` if authentication fails. This API cannot stream output.
- `OpenSSL::HMAC.digest` accepts `"SHA256"` or `OpenSSL::Digest.new("SHA256")`. `OpenSSL.fixed_length_secure_compare` compares two values of equal byte length.
- `SecureRandom.random_bytes` generates up to 65,536 bytes per call. `Base64` supports `strict_encode64`, `strict_decode64` and `urlsafe_decode64`.

## Cookie sessions

The [Cookie store](../lib/chiburu/rack/session_cookie.rb) compiles Rack Session 2.1's `Rack::Session::Encryptor::V2`. The gem's Ruby code handles message key derivation, padding, framing and validation. Its [constructor adapter](../lib/chiburu/rack/session_data.rb) selects JSON and supplies a [reference to a host HMAC key](../runtime/host/bound-key.mjs). Pass at least 64 bytes in the runtime `sessionSecret` binding. The host imports the first 32 bytes used by V2 as a non-extractable key. Wasm receives the derived key for each message. Secrets written into source code or build settings can end up in the artifact.

Sessions use the single-argument forms of `JSON.dump` and `JSON.load`, which behave like `JSON.generate` and `JSON.parse` respectively. The store interoperates with V2 cookies using `serialize_json: true` and the same cookie name and key. Use string keys and JSON values. V1, Marshal, custom coders, key rotation and `expire_after` are unsupported. The cookie name, equals sign and escaped encrypted value together must fit in 4096 bytes.

Each request gets a fresh RubyState. A missing or invalid cookie starts an empty session. `session.destroy` clears the data and replaces the session ID on the next save. Anyone who retains an older valid cookie can still replay it. Applications requiring immediate revocation need server-side state.

Both [Sinatra sessions and an explicit Rack store](app.md#cookie-sessions) use a separate session hash per request. The store opens the cookie at middleware entry and normally issues a new encrypted cookie with each response, even if the route leaves the session untouched.

Run `rake check:rack_sessions` to compare request handling with CRuby and test both directions of V2 cookie exchange, including an [application that uses the gem’s Encryptor directly](../validation/rack-session/encryptor.ru).

## Rack forms

With the default Rack 3.2 parser, URL-encoded forms use a [byte decoder](../compiler/ruby/host/query-service.mjs) and multipart text fields use [host FormData](../compiler/ruby/host/multipart-service.mjs). Both preserve order and duplicate keys. Rack expands nested names and merges query parameters. Multipart files and invalid UTF-8 in multipart bodies produce errors.

`Rack::Request#form_pairs` reads from the current position of `rack.input`. For URL-encoded forms, `env["rack.request.form_vars"]` holds the encoded string after Rack removes a trailing NUL. Successful multipart parsing leaves this key unset. In either case, `rewind` lets Ruby read the original body from the beginning.

After decoding text fields, `Rack::Multipart.parse_multipart` sets `env["rack.tempfiles"]` to a fresh empty array. For a zero length or missing boundary it leaves the input position unchanged and assigns Rack’s `Parser::EMPTY.tmp_files`. A decoder error preserves the previous entry. Host decoding requires the standard input, buffer size and tempfile factory with `Rack::Multipart::ParamList`.

On multipart failure, the [Ruby adapter](../compiler/ruby/host/multipart.rb) advances the input by the bytes already read before raising. For example, a duplicate boundary leaves the entire body available to a rescue handler. A truncated body leaves the cursor after the bytes that the parser consumed.

| Failure | Ruby exception |
|---|---|
| Invalid boundary parameter or body over the byte limit | `Rack::Multipart::Error` (an alias for `BoundaryTooLongError`) |
| Empty body or end of input during parsing | `Rack::Multipart::EmptyContentError` (a subclass of `EOFError`) |
| Another read is needed and the input ends before the declared length | `EOFError` with `bad content body` |
| Part count reaches `Rack::Utils.multipart_total_part_limit` | `Rack::Multipart::MultipartTotalPartLimitError` |

To configure the byte or part limit at Rack initialization, pass `RACK_MULTIPART_PARSER_BYTESIZE_LIMIT` or `RACK_MULTIPART_TOTAL_PART_LIMIT` as strings in `capture.environment` in `CHIBURU_BUILD_OPTIONS`. Chiburu does not automatically inherit shell environment variables.

Chiburu rejects file parts and invalid UTF-8 with `Rack::Multipart::Error`. For other malformed bodies the host’s `FormData` may provide too little information to identify the same cause as Rack.

[Rack form parsing](architecture.md#rack-form-parsing) and [input body transfers](strings.md#rack-input-bodies) trace the same example across the JS and Wasm boundary.

## Historical results for mruby 4.0.0

The following totals cover the 4.0.0 suite only. They exclude features added in 4.1.

As of November 26, 2026, static AOT matched mruby's expected results in 1,118 of 1,133 cases selected from mruby 4.0.0 core and 25 extensions. Two Range cases were checked separately against CRuby 4.0.0. **These results do not cover `ruby/spec`.**

## Test scope

| Suite | Cases | Match mruby | Match adopted CRuby behavior | Out of scope | Not run by reference build |
| --- | ---: | ---: | ---: | ---: | ---: |
| Standard core | 612 | 603 | 1 | 8 | 0 |
| 25 core extensions | 521 | 515 | 1 | 1 | 4 |
| **Total** | **1,133** | **1,118** | **2** | **9** | **4** |

Each case counts one upstream `assert` block, even when it contains several comparisons. The original Ruby ran in the reference mruby build and in the generated Wasm. Checks preserved the top-level receiver and source location where they affected results. The standard core had 604 accepted cases.

Core tests cover syntax, blocks, exceptions, arrays, hashes, strings, numbers, and classes and modules including Range, Enumerable, and Proc. The table counts only the selected cases. It does not measure unlisted extensions, the whole standard library, or the hybrid AOT and VM path.

## Core extensions

| Extension | Match mruby / selected | Remaining cases |
| --- | ---: | --- |
| `mruby-array-ext` | 44 / 44 | All match |
| `mruby-catch` | 8 / 8 | All match |
| `mruby-class-ext` | 8 / 8 | All match |
| `mruby-compar-ext` | 1 / 1 | All match |
| `mruby-data` | 11 / 11 | All match |
| `mruby-encoding` | 3 / 3 | All match |
| `mruby-enum-ext` | 29 / 29 | All match |
| `mruby-enumerator` | 51 / 52 | 1 GC case |
| `mruby-hash-ext` | 26 / 26 | All match |
| `mruby-kernel-ext` | 9 / 9 | All match |
| `mruby-metaprog` | 31 / 31 | All match |
| `mruby-method` | 30 / 30 | All match |
| `mruby-numeric-ext` | 13 / 13 | All match |
| `mruby-object-ext` | 8 / 9 | 1 C test helper |
| `mruby-pack` | 16 / 16 | All match |
| `mruby-proc-ext` | 10 / 12 | 2 C test helpers |
| `mruby-range-ext` | 8 / 9 | 1 match against CRuby |
| `mruby-set` | 40 / 40 | All match |
| `mruby-sprintf` | 8 / 8 | All match |
| `mruby-strftime` | 17 / 17 | All match |
| `mruby-string-ext` | 65 / 65 | All match |
| `mruby-struct` | 28 / 28 | All match |
| `mruby-symbol-ext` | 7 / 8 | 1 optional reference feature |
| `mruby-time` | 43 / 43 | All match |
| `mruby-toplevel-ext` | 1 / 1 | All match |

## Alternative expectations, exclusions, and skipped cases

Case IDs refer to the fourth validation report.

| Suite and case IDs | Subject | Outcome and reason |
| --- | --- | --- |
| Core #461 | `Range#last` | Follows CRuby. `(1..10).last` returns `10`, and `(1..).last` raises `RangeError`. mruby expects `nil` in the second case. |
| Extension #949 | `Range#cover?` | All 19 expressions with a Range argument matched CRuby. Three differed from mruby. For example, `("a".."c").cover?("b".."d")` returns `false` in Wasm and CRuby. |
| Core #222 and #253–257, extension #1048 | GC during rescue, GC controls, and Enumerator with GC | Seven exclusions. These cases rely on controlling GC or triggering actual collection during a request. |
| Core #160 | Call register allocation | Excluded because it tests the mruby VM register window. AOT lowers operations to Wasm instructions. |
| Core #611 | `mrb_vformat` | Excluded because it tests the mruby C API. The reference build ran the case with `TestVFormat`. |
| Extension #818 | Argument forwarding through `instance_exec` from C | Skipped because the reference build lacks the `instance_exec_from_c` helper. A separate case checks calls from Ruby. |
| Extension #845 and #846 | `mrb_proc_new_cfunc_with_env`, `mrb_cfunc_env_get` | Skipped because the reference build lacks the C test class `ProcExtTest`. |
| Extension #958 | `Symbol.all_symbols` | Skipped because the reference build disables `MRB_USE_ALL_SYMBOLS`. |

## What this means for applications

- **Runtime inputs.** The added support for `String#succ` and floating-point formatting covers values known during analysis. Separate checks exercised `String#dump` and trimming with runtime inputs containing NUL or invalid UTF-8.
- **Changes to existing classes.** AOT handles changes that can be determined at compile time. For `Integer#to_s`, checks covered creating an alias, removing and restoring the method, and invoking a Method obtained before the change.
- **Differences from CRuby.** Wasm and mruby express the UTF-8 bytes of a character in `String#dump`, while CRuby 4.0.0 can use a Unicode escape. For future checks, use the target CRuby version and `ruby/spec`, and record intentional mruby differences per case.

## Validation records

In the fourth validation report, `evidence/mruby-4.0.0/official-core-after.json` and `evidence/mruby-4.0.0/combined-extensions-after.json` record case IDs, upstream locations, and reference and AOT results. The files `range-last-cruby.json` and `range-cover-cruby.json` in the same directory record separate Range checks. Count each ID once when updating the report. Record the chosen implementation and reason when expectations differ.

The earlier public release runs RITE using a Rust VM and reports its own selected cases. Check both the execution mode and the cases before comparing counts. See the [earlier compatibility report](https://github.com/hanachin/chiburu/blob/7a42405a191e164747a5310eaa7d28652dda73dd/docs/whole-coverage.md).

## Frozen arrays created during initialization

An array can be frozen while its elements remain mutable. When a frozen array such as `%w[a a].freeze` escapes into a runtime collection, Chiburu can initialize it once per RubyState. All references to the array share the same header. Appending `"!"` to the first string gives `["a!", "a"]` through every reference. The next RubyState starts with the original two strings.

This representation accepts plain arrays of immediate values and plain mutable UTF-8 strings. Each string must belong to just one slot in the initialization graph. If another constant or slot also references the string, the compiler cannot use this representation to recreate that graph.

## Replacing elements during array iteration

`Array#map!` and `collect!` replace each element when the block returns a value. If the block exits with `break` or raises an exception, aliases of the array see the replacements already made. The current and subsequent slots retain their original references. Changes the block made to the objects themselves remain visible.

Static AOT can compile a block that appends to a separate array when it can prove that the write leaves the input array intact. For recursive calls, the compiler checks the possible write targets once analysis of the mutually recursive methods has converged.

The block can return a mix of original elements and newly allocated arrays. A subsequent `flatten!` can expand one level of nesting. If there are no arrays to expand, `flatten!` returns `nil`.

The compiler tracks element types across reads of an instance variable when it can prove that those reads refer to the same array. For example, after `list = row.children`, a call to `row.children.map!` can replace each child with an array. A subsequent `list.flatten!` expands those new elements. Assigning `row.children = []` in between leaves `list` pointing to the original array.

`delete_if` and `keep_if` move retained items toward the front as the block returns. If the block breaks or raises, the current item and the unvisited suffix follow the retained prefix.

When the element type changes, the compiler must be able to track the input array. It can reject a block that reads partially transformed elements through an alias or calls a method that may append to the input.

## Replacing a shared Hash

When a plain Hash is stored in a field and shared at runtime, `hash.replace(entries)` keeps the original Hash object. Other references see the old keys disappear and the new entries appear in insertion order. Chiburu can compile this operation when the source is a plain local Hash with known entries, both defaults are `nil`, and each write fits the shared storage. The values can depend on the input.

## Hashes with a default block

A mutable Hash created during initialization can retain its Ruby default block. Each RubyState starts with the original entries. A lookup reads the most recent write, then the initial entry. On a miss, the block runs with the Hash and key as arguments. The lookup returns the block result. Only an explicit write, such as `table[key] = value`, changes the table.

The initial table can be empty or contain Symbols or instances of a single Struct class keyed by Integers and frozen ASCII Strings. The compiler checks the original keys and their insertion hashes. Lookup, membership tests and assignment can mix Integer and String keys in the same Hash when the compiler knows the key type at each access. Integer `1` and String `"1"` are distinct. The default block receives the original key, including `nil` when present. All writes must have a common representation. Values can include scalars and fixed-length arrays of objects with the same fields when the array is unpacked by splat.

Chiburu can compile mutable Structs whose only references at initialization come from that table. If two keys point to the same Struct, a member update is visible through both keys. Replacing the value under one key leaves the other key pointing to the original object. Members holding Integers, booleans, Symbols and `nil` can be accessed within their inferred domains. Members holding references such as Strings or Arrays may be present if the program never accesses them.

## Regular expression replacement

For a UTF-8 subject, a known regular expression and a literal replacement without backslashes, `sub` and `sub!` can use a host search for the first match and splice the result in Wasm. After a successful match, `$1` and other captures refer to the original text.

The pattern can also be a `Regexp` selected at run time from a collection when the compiler can read its source as text and its options as an Integer. The host checks the option bits during the search. If the selected pattern is `nil`, the ordinary conversion raises `TypeError`.

The block forms of `sub` and `sub!` can run a Ruby block on the first match. The block receives the matched text and can read the original captures. The replacement must have the subject’s encoding or contain only ASCII bytes. With an ASCII-8BIT subject, the pattern must match byte by byte. A miss skips the block.

When another variable or object refers to the subject of `sub!`, the compiler can preserve that reference and update the contents on normal return from the block. A `break` or exception skips the replacement. Compilation fails if the block might change the contents of the subject itself. For example, edits confined to fresh captures from a `scan` inside the block leave the subject intact.

For a UTF-8 string, a known regular expression and a literal replacement, `gsub` and `gsub!` can expand numbered captures such as `'\1'`, the entire match (`'\&'`), and named captures such as `'\k<word>'` when the compiler can verify the name. A pattern assembled at run time can also use numbered captures when the options are known and the source is proven to be text. Named replacements require a known capture table. The host matches the original text and returns the replacement and the last match's byte ranges. Ruby code can read the captures after the call. On a private mutable string, `gsub!` updates local aliases and returns `nil` when there is no match. This path requires a pattern supported by the host and a result that fits the host transfer limit.

On an ASCII-8BIT subject, a known ASCII pattern can use the host for byte-oriented searches and substitutions with an ASCII replacement template. For example, `"猫".b.gsub(/(.)/, '<\1>')` wraps each of the three bytes separately. The host represents each high byte with one private-use character during the match and returns byte offsets. This path excludes case folding, Unicode properties, POSIX classes and non-ASCII pattern literals. For an interpolated replacement pattern, the host checks the source and options at run time. A pattern outside this subset fails before the host applies the replacement.

For a finite set of nonempty ASCII prefixes, a call such as `text.gsub!(/^ {0,2}(?:xx|x) ?/, '-')` can use the string’s runtime encoding. This requires a literal ASCII replacement and excludes captures, newlines and case folding. The substitution keeps the original encoding, match priority and last match.

When a search such as `scan` uses a fixed UTF-8 pattern on a binary string, ASCII input can match. A non-ASCII byte raises `Encoding::CompatibilityError`. General regular expression searches on binary strings are unsupported.

When the compiler can track encoding changes through aliases, `<<` can check compatibility at runtime even if a `StringScanner` holds the same string. For example, `"a".b << "猫"` produces a UTF-8 string. If the encodings are incompatible, the operation raises and leaves the original bytes and encoding intact.

With a known capturing pattern, `String#scan` can produce an array of rows for `each`. For example, `text.scan(/([a-z]+)([0-9]+)?/).each { |key, number| ... }` passes `nil` for an unmatched second group. The loop can accumulate results in an initially empty ordinary Hash when its key comparisons and the types of every stored value are known. A default block that can observe a missing key still needs its own analysis.

When interpolating a regular expression into another pattern, Chiburu can retain a literal `/` where CRuby writes `\/`. Both forms match a slash. Code that compares `Regexp#source` byte for byte can observe the difference.

## StringScanner in static AOT

After `require 'strscan'`, a `StringScanner` created during a request keeps the original string reference, byte position, and capture ranges in Wasm. `scan` and `skip` advance the position on a successful match. `check` and `match?` preserve it. All four update the last match. The implementation also supports `scan_until`, numbered captures via `[]`, `pos`, `pos=`, `peek`, `getch`, `get_byte`, `reset`, and `string=`. A subclass can call `super(text)` from `initialize` and keep its own Ruby instance variables alongside the scanner state.

In a recursive parser, a block can create a scanner, pass control to another method on the same receiver, and read the updated position and integer counters on return. A temporary node can collect children across iterations and transfer its child array to the parent when the two arrays have the same element layout. If the compiler omits storage for a temporary scanner field, every read must follow an assignment on that path. This includes the path where the block runs zero times. A rescue or ensure that can observe the field also needs a representable value.

A string returned by `scan` or `[]` can be modified independently of the original subject. String patterns match bytes. Wasm handles regular expression literals with character classes, alternatives selectable by the first byte, repetitions and up to eight numbered capture groups using a table. For patterns outside this subset, including atomic groups, the host can search supported text subjects and return byte ranges to Wasm. The search uses the suffix at the scanner position by default. With `fixed_anchor: true` it keeps the original subject and starts at the current offset. Captures can be accessed by number. When the last pattern is known and a name identifies one group, `s["word"]` and `s[:word]` also read that capture. After a failed match both return `nil`. For non-ASCII bytes or case-insensitive byte matching, the compiler checks that the input is binary or ASCII-only.
