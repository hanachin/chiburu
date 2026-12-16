[日本語](strings.ja.md)

# Ruby string architecture

In Chiburu’s `static-aot` backend, **a Ruby String object in Wasm can keep its contents in JavaScript**. Consider a post title read from D1 and rendered into HTML by ERB. Both the input and the HTTP response pass through JavaScript. If the Ruby code in between only compares and concatenates text, it can often do so without writing the body to Wasm linear memory.

Three questions guide the compiler and runtime.

| Question | Information used | Examples |
| --- | --- | --- |
| How does Ruby interpret the value? | Object identity, frozen state, encoding | `dup`, `force_encoding`, `valid_encoding?` |
| What do we know about the bytes? | ASCII content, UTF-8 validity, byte count | Character counting, WIT string validation |
| Where are the contents? | A JS reference, a span of Wasm bytes, or both | Comparison, concatenation, `getbyte`, HTTP responses |

On the edge, the cost of encoding and copying a body into linear memory grows with its length. References cost JavaScript bundle space and calls across the host boundary. Chiburu keeps operations on local byte spans in Wasm where possible and asks JS to operate on text it already holds.

## Follow one character through a request

JavaScript reports `"🍓".length` as **2** UTF-16 code units. Ruby counts **1 character** under UTF-8. Its UTF-8 representation takes **4 bytes**, `F0 9F 8D 93`.

```ruby
s = "🍓"  # An example value received from the host
s.length                       # => 1
s.bytesize                     # => 4
s.b.length                     # => 4
s.getbyte(0)                   # => 240
s.byteslice(0, 2).valid_encoding?  # => false
```

`bytesize` reads the Wasm header. `length` can use the character count held by JS. The same contents under ASCII-8BIT in `s.b` count as one character per byte. The runtime can wait until `getbyte` needs the actual bytes to write UTF-8 into Wasm memory.

```mermaid
flowchart TD
    Input["D1 strings, JSON strings, Rack text values"] --> JS["Immutable JS string and request-local ID"]
    JS -->|ID and byte count| Ref["Ruby String in Wasm"]
    JS -->|borrow-ref| Direct["Wasm externref and UTF-8 byte count"]
    Direct -->|Compare or concatenate| Builtins["wasm:js-string"]
    Builtins -->|Intermediate string| Direct
    Direct -->|spill-ref when stored| JS
    Direct -->|response-ref for a single body| HTTP
    Ref -->|Read a byte| Both["JS reference and Wasm bytes"]
    Raw["Request body, D1 BLOB"] --> Bytes["Wasm bytes"]
    Both -->|Change contents| Bytes
    Ref -->|Body reference| HTTP["fetch builds a Response"]
    Both -->|Original reference still available| HTTP
    Bytes -->|Raw bytes| HTTP
```

### Passing references through expressions

The [code generator](../src/wasm/js_text.rs) examines uses of each value to find intermediate Ruby strings it can omit. For example, when `"<li>" + name + "</li>"` goes straight to the response body, Wasm can borrow `name` once from the JS array and pass the string through locals and arguments as an `externref`.

The [WebAssembly JavaScript String Builtins routines](../src/js_string_builtins.wat) use `concat` to join strings and add the UTF-8 byte counts of the operands. Eligible literals come from `wasm:js/string-constants`. When `fetch` takes a single body directly, even the result can skip the ID table. Calls that request a byte response still receive UTF-8 bytes.

JS `length` and `substring` use UTF-16 code units. Ruby character operations use `codePointAt` where needed to advance past a surrogate pair together. Operations on binary strings or malformed UTF-8 can fall back to the original bytes.

### What Wasm stores

Linear memory cannot store an `externref`. A Ruby object that needs to retain JS text stores a 32-bit ID indexing a request-local JS array. A [String backed by JS](../src/js_string.wat) occupies a 16-byte slot. The pointer `s` used as the Ruby value points just past a prefix word.

| Location | Contents |
| --- | --- |
| `s - 4` | A JS reference marker and the address of the UTF-8 bytes if already materialized |
| `s + 0` | One byte each for the object kind, Ruby encoding, known UTF-8 validity and frozen state |
| `s + 4` | Byte count |
| `s + 8` | Request-local JS string ID |

Some Wasm literals store their contents immediately after the header. Views over byte spans and JS references can use a [shared pool of slots](../src/split_views.wat) in unused space on the initial Wasm pages. Once the pool fills, it normally grows in blocks of 16 slots.

The [host table](../compiler/ruby/host/text-storage.mjs) holds the JS string, UTF-8 byte count and, when known, character count. If the byte count is unknown, the host skips the ASCII prefix and counts both lengths while checking surrogate pairs in the remainder. Strictly decoded strings already have a byte count, so the host can defer counting characters until requested. For well-formed JS strings, only ASCII has equal UTF-8 byte and UTF-16 code unit counts. The ID carries this ASCII fact.

### Reads and writes

`$string_data` saves the address of the bytes it materializes. Repeated byte reads reuse that address. If both operands already have bytes in memory, Wasm can perform comparison and concatenation locally. When an operand exists only in JS, the [generated code](../src/js_string.rs) can use standard builtins to compare strings or concatenate two UTF-8 strings.

```ruby
s = "🍓".dup
other = s.dup
same = s
s.setbyte(0, 0xff)
same.valid_encoding?   # => false
other.valid_encoding?  # => true
```

The distinct object created by `dup` can share immutable contents. For `setbyte`, the [replacement routine](../src/string_replace.wat) keeps the target header in place and updates its backing store and validity information. The alias `same` observes the change. The copy `other` keeps the original contents. A call to `force_encoding` changes the interpretation of the same bytes.

## Dividing validation between compiler and runtime

During [type analysis](type-analysis.md), [StringFacts](../src/string_facts.rs) tracks a set of possible cells in the following table. Each cell shows Ruby’s answer to `valid_encoding?`.

| Ruby encoding | ASCII only | Valid UTF-8 with non-ASCII characters | Invalid UTF-8 |
| --- | --- | --- | --- |
| UTF-8 | true | true | false |
| US-ASCII | true | false | false |
| ASCII-8BIT | true | true | true |

For `flag ? "🍓" : "\xFF".b`, the first branch gives UTF-8 with valid non-ASCII text. The second gives ASCII-8BIT with bytes that are invalid as UTF-8. Keeping those **two pairs** at the join proves that `valid_encoding?` always returns true. Only the first branch yields a valid WIT `string`. Tracking the two axes separately would introduce an impossible combination of a UTF-8 tag and invalid UTF-8 bytes, forcing a redundant Ruby check.

The compiler computes these facts on demand and shares them within one query. They add no dimensions to the method specialization key. For example, [code generation](../src/wasm.rs) selects how to implement `length`.

- If every character occupies one byte, read the byte count from the header.
- If UTF-8 counting is safe, subtract the [number of continuation bytes](../src/utf8_length.wat) from the byte count. The Wasm routine uses `i64.popcnt` on groups of eight bytes.
- If invalid bytes are possible, the [general scan](../src/scalar_runtime.wat) counts each invalid byte individually. When a JS reference is available, the runtime can use the host’s character count.

The runtime header records a smaller fact about validity. It says whether the bytes are known to be valid UTF-8. **Unknown leaves the question open.** A full copy or concatenation of two proven spans can preserve the proof. When a [dynamic Hash](../src/runtime_hashes.wat) copies a string key, the [response header writer](../src/wit_output_hash.wat) can still use that proof to skip validation of the name.

A `byteslice` can split a character. The two halves of the four bytes of `"🍓"` are each invalid in isolation, yet joining them in order restores valid UTF-8. When byte edits or writes through an alias invalidate a proof, the runtime can defer checking until an operation needs an answer.

## Crossing the host boundary

Public WIT `string` values require valid UTF-8. A `list<u8>` can carry arbitrary bytes. The matching `app.wasm` and `app.mjs` from a build also use the private `chiburu:text/v2` interface to exchange references. Deploy the two files together.

| Boundary | Behavior |
| --- | --- |
| Rack input | Well-formed JS text values can travel by reference. The [fixed field index](../src/js_request_fields.wat) stores their byte counts during validation. HTTP bodies and values supplied as bytes retain their original bytes. |
| JSON, Cloudflare Access and D1 | Callers that accept references can receive [nested keys and values from JSON and Access](../runtime/host/json/value-tree.mjs) and D1 strings by reference. D1 BLOBs stay as bytes. |
| Interpreting external input as text | Unknown bytes undergo strict decoding. Even an ASCII JSON input such as `"\ud800"` can produce an unpaired surrogate after parsing. The host rejects it before passing it as a WIT string. |
| HTTP response | The [response writer](../src/wit_output.rs) checks types, encoding compatibility and size. `fetch` can pass a JS body directly to `Response`. For a mix of text and bytes, it records insertion points and assembles a `Blob` in the original order. |

The [frame limit](../compiler/ruby/host/codec.mjs) is 1 MiB. A reference counts toward that limit at its full UTF-8 byte width. `callBytes` returns a regular byte frame, and `call` and `handle` return bodies as bytes. Reference IDs stay private.

### Example from the Articles API

The [article creation handler](../examples/articles-api/app.rb) passes the HTTP body to `JSON.parse`, checks `body.bytesize <= 8000`, writes the article to D1 and returns it through `JSON.generate`. Three lengths matter here.

1. The length of the JSON input counts bytes received on the wire.
2. The article body limit applies to the UTF-8 bytes after JSON escapes have been resolved. Both `"🍓"` and `"\ud83c\udf53"` contribute four bytes to this limit.
3. The [JSON serializer](../runtime/host/json/service.mjs) computes the output width including quotes and escapes. Passing that width with the JS reference lets Wasm enforce the frame limit without receiving the entire JSON text.

The JSON argument reserves each string's full UTF-8 width even when it carries a reference. The packaged `generate-value` handler reads the tree synchronously before allocating the reply, so it can read Wasm memory directly and skip copying the reserved space. Custom handlers receive a copy that survives suspension and memory growth. When the binding replaces reference IDs with inline bytes, it writes only to that copy.

## Sharing across requests

The [host binding](../compiler/ruby/host/binding.mjs) reuses the compiled Wasm module and creates a fresh Wasm instance and string table for each request. An ID or heap address from one request cannot identify a string in another.

For immutable literals in a module, the byte address and length determine the contents. `$js_operand` checks the location of the backing bytes. This lets a new Ruby header borrowing the original literal benefit from the same cache. The host retains up to 256 decoded strings per module, each under 256 UTF-8 bytes.

To trace these decisions, see the [CRuby comparisons and materialization checks](../validation/js-strings/check.mjs), [concatenation and encoding cases](../validation/js-strings/concat.mjs) and [host boundary checks](../compiler/ruby/host/tests/decoder-views.mjs).
