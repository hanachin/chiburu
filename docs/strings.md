[日本語](strings.ja.md)

# Ruby string architecture

In Chiburu’s `static-aot` backend, **a Ruby String object in Wasm can keep its contents in JavaScript**. Consider a post title read from D1 and rendered into HTML by ERB. Both the input and the HTTP response pass through JavaScript. If the Ruby code in between only compares and concatenates text, it can often do so without writing the body to the Wasm byte array.

Three questions guide the compiler and runtime.

| Question | Information used | Examples |
| --- | --- | --- |
| How does Ruby interpret the value? | Object identity, frozen state, encoding | `dup`, `force_encoding`, `valid_encoding?` |
| What do we know about the bytes? | ASCII content, UTF-8 validity, byte count | Character counting, WIT string validation |
| Where are the contents? | A JS reference, a span of Wasm bytes, or both | Comparison, concatenation, `getbyte`, HTTP responses |

On the edge, the cost of encoding and copying a body into Wasm grows with its length. References cost JavaScript bundle space and calls across the host boundary. Chiburu keeps operations on local byte spans in Wasm where possible and asks JS to operate on text it already holds.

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

`bytesize` reads the Wasm header. `length` can reuse a known character count. The same contents under ASCII-8BIT in `s.b` count as one character per byte. Here the first `getbyte` writes the UTF-8 bytes into Wasm memory. The following `byteslice` reuses them.

```mermaid
flowchart TD
    Input["D1 strings, JSON strings, Rack text values"] --> JS["Immutable JS string"]
    JS -->|Linear memory| Table["Request-local JS array"]
    Table -->|ID| Ref["Ruby String in Wasm"]
    JS -->|WasmGC default| Field["Request-local GC field"]
    Field -->|Header offset| Ref
    JS -->|Read reference| Direct["Wasm externref and UTF-8 byte count"]
    Direct -->|Compare or concatenate| Builtins["wasm:js-string"]
    Builtins -->|Intermediate string| Direct
    Direct -->|Store result| JS
    Direct -->|Single body| HTTP
    Ref -->|Character ranges or ASCII byte access| Builtins
    Ref -->|Need UTF-8 bytes| Both["JS reference and Wasm bytes"]
    Raw["Request body in JS"] -->|Read bytes in Wasm| Bytes["Wasm bytes"]
    Raw -->|Form parsing| Pairs["Ordered pairs"]
    Pairs -->|Valid long text| JS
    Pairs -->|Inline bytes| Bytes
    Blob["D1 BLOB"] --> Bytes
    Both -->|Change contents| Bytes
    Ref -->|Body reference| HTTP["fetch builds a Response"]
    Both -->|Original reference still available| HTTP
    Bytes -->|Raw bytes| HTTP
```

### Character and byte positions

For a UTF-8 string, `s[1..3]` normalizes the range to a start and a character count and uses the same operation as `s[1, 3]`. With a JS reference, the [slice routine](../src/js_string_builtins.wat) can map the character boundaries to UTF-16 positions and call `substring`.

When the entire string is ASCII, byte offsets coincide with UTF-16 indices. The runtime can use `charCodeAt` for `getbyte` and `substring` for `byteslice`, even on `s.b`. For any encoding, a full slice can share the contents through a distinct Ruby header. An empty slice can skip reading the contents entirely. If an earlier operation already copied the bytes into Wasm, the slice can reuse that span and avoid another transfer.

In [loops that consume strings](type-analysis.md#loops-that-consume-strings), the uses of a search result determine whether Wasm needs a character count. For UTF-8 `"🌊,x"`, `i = s.index(',')` finds the comma at character 1 and byte 4. If the string stays unchanged and the only use of the position is `s.slice!(0, i + 1)`, Wasm can take the first five bytes. An immediate `chomp!(',')` moves the end of that range back one byte. If the code also tests `i > 1`, the comparison must use the Ruby character position of 1.

### Passing references through expressions

The [code generator](../src/wasm/js_text.rs) examines uses of each value to find intermediate Ruby strings it can omit. For example, when `"<li>" + name + "</li>"` goes straight to the response body, Wasm can load `name` once and pass the string through locals and arguments as an `externref`.

The [WebAssembly JavaScript String Builtins routines](../src/js_string_builtins.wat) use `concat` to join strings and add the UTF-8 byte counts of the operands. Eligible literals come from `wasm:js/string-constants`. A single body can go directly to `fetch` as a JS string. Calls that request a byte response still receive UTF-8 bytes.

JS `length` and `substring` use UTF-16 code units. Ruby character operations use `codePointAt` where needed to advance past a surrogate pair together. Operations on binary strings or malformed UTF-8 can fall back to the original bytes.

For `strip`, `lstrip`, `rstrip` and their bang variants, standard builtins check the ends of a JS string. When trimming is needed, a [host helper](../compiler/ruby/host/text-trim.mjs) handles ASCII whitespace and trailing NULs. Each removed character is one byte, so the difference in UTF-16 lengths gives the number of bytes removed. Wasm preserves the Ruby encoding, checks frozen state and applies mutations. Strings without a JS reference use the [byte implementation](../src/string_web_aot.wat).

### What Wasm stores

By default, a GC field associated with the Ruby header holds the `externref`. With linear memory the header holds a 32-bit ID indexing a request-local JS array. A [String backed by JS](../src/js_string.wat) occupies a 16-byte slot. The pointer `s` used as the Ruby value points just past a prefix word.

| Location | Contents |
| --- | --- |
| `s - 4` | A JS reference marker and the address of the UTF-8 bytes if already materialized |
| `s + 0` | One byte each for the object kind, Ruby encoding, known UTF-8 validity and frozen state |
| `s + 4` | Byte count |
| `s + 8` | ASCII flag with WasmGC or request-local JS string ID with linear memory |

Some Wasm literals store their contents immediately after the header. Views over byte spans and JS references can use a [shared pool of slots](../src/split_views.wat) in unused space on the initial Wasm pages. Once the pool fills, it normally grows in blocks of 16 slots.

Both [GC fields](../src/wasm_compact/request_gc/text.rs) and the [linear-memory host table](../compiler/ruby/host/text-storage.mjs) hold the JS string, UTF-8 byte count and, when known, character count. If the byte count is unknown, the host skips the ASCII prefix and counts both lengths while checking surrogate pairs in the remainder. Strictly decoded strings already have a byte count, so the host can defer counting characters until requested. For well-formed JS strings, only ASCII has equal UTF-8 byte and UTF-16 code unit counts. The runtime caches this property in the header.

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

The distinct object created by `dup` can share immutable contents. For `setbyte`, the [replacement routine](../src/string_replace.wat) keeps the target header in place and updates its backing store and validity information. The alias `same` observes the change. The copy `other` keeps the original contents.

`s.replace(source)` also adopts the encoding of `source`. When the encoding can change at runtime, Chiburu updates the tag on the shared header and invalidates facts about the previous contents and encoding. All aliases see the new tag. The receiver keeps its identity, even when the source is frozen.

`force_encoding` updates only the encoding byte in the header. For example, retagging `"🍓"` as US-ASCII makes `valid_encoding?` return false. The bytes remain valid UTF-8, so switching back to UTF-8 can reuse that proof. Retagging unknown bytes as UTF-8 leaves their validity unknown.

## Dividing validation between compiler and runtime

During [type analysis](type-analysis.md), [StringFacts](../src/string_facts.rs) tracks a set of possible cells in the following table. Each cell shows Ruby’s answer to `valid_encoding?`.

| Ruby encoding | ASCII only | Valid UTF-8 with non-ASCII characters | Invalid UTF-8 |
| --- | --- | --- | --- |
| UTF-8 | true | true | false |
| US-ASCII | true | false | false |
| ASCII-8BIT | true | true | true |

For `flag ? "🍓" : "\xFF".b`, the first branch gives UTF-8 with valid non-ASCII text. The second gives ASCII-8BIT with bytes that are invalid as UTF-8. Keeping those **two pairs** at the join proves that `valid_encoding?` always returns true. Only the first branch yields a valid WIT `string`. Tracking the two axes separately would introduce an impossible combination of a UTF-8 tag and invalid UTF-8 bytes, forcing a redundant Ruby check.

The [blog index](../examples/sinatra-blog/views/index.erb) appends a partial template’s result on each iteration. The [analyzer](../src/host_each/carry.rs) tracks aliases of a private output buffer together and carries its updated contents to the next iteration. It retains an encoding when the initial value (zero iterations) and the outputs of every branch agree. The blog uses [D1 result column analysis](cloudflare-d1.md) to carry the UTF-8 encoding of `slug` and `title` from its STRICT table through the block parameter to the partial. Without this information a D1 value can be TEXT or BLOB even with UTF-8 template source. For example, appending `"沖縄".b` to an ASCII-only UTF-8 buffer changes the result to ASCII-8BIT. When the inputs leave this open, the runtime checks compatibility and computes the result encoding.

A D1 reply creates fresh strings, so an earlier `force_encoding` cannot affect their encoding. The [control-flow check](../src/row_map.rs) follows calls and loops to find changes to shared string encodings reachable after a row arrives. Setting UTF-8 preserves the inferred encoding of a TEXT column but can invalidate a BLOB column on the same path. If a projected encoding can change, the compiler repeats the analysis with runtime encoding checks while keeping the Ruby type and nullability of each column.

The compiler computes column facts on demand within a query. When a recursive call passes a known encoding name to `force_encoding`, its spelling can specialize the argument. For example, the bytes of `"uTf-8".downcase` are known. The callee borrows the original string and reads its own encoding at runtime. A possible write through an alias invalidates the content assumption.

For example, [code generation](../src/wasm.rs) selects how to implement `length`.

- If every character occupies one byte, read the byte count from the header.
- If UTF-8 counting is safe, subtract the [number of continuation bytes](../src/utf8_length.wat) from the byte count. The Wasm routine uses `i64.popcnt` on groups of eight bytes.
- If invalid bytes are possible, the [general scan](../src/scalar_runtime.wat) counts each invalid byte individually. When a JS reference is available, the runtime can use the host’s character count.

The runtime header records a smaller fact about validity. It says whether the bytes are known to be valid UTF-8. **Unknown leaves the question open.** A full copy or concatenation of two proven spans can preserve the proof. When a [dynamic Hash](../src/runtime_hashes.wat) copies a string key, the [response header writer](../src/wit_output_hash.wat) can still use that proof to skip validation of the name.

A `byteslice` can split a character. The two halves of the four bytes of `"🍓"` are each invalid in isolation, yet joining them in order restores valid UTF-8. When byte edits or writes through an alias invalidate a proof, the runtime can defer checking until an operation needs an answer.

### Malformed sequences and character carries

In `"\xe3\x81"` a three-byte character ends early. `chars` returns one byte at a time for malformed input. `scrub` replaces the longest prefix that could have formed a valid character as one unit. The [Wasm boundary routines](../src/string_boundaries.wat) distinguish the two cases and measure the repaired string before allocating it once. On binary or proven-valid input, `scrub` needs only a copy.

`succ` and `next` propagate carries from right to left. [Constant evaluation](../src/string_transforms.rs) and the [request-time implementation](../src/string_successor.wat) share a Unicode range table. The compiler includes the table in Wasm only when a successor operation remains at runtime.

## Crossing the host boundary

Public WIT `string` values require valid UTF-8. A `list<u8>` can carry arbitrary bytes. The matching `app.wasm` and `app.mjs` exchange references through `chiburu:text/v2` with linear memory and through GC fields at frame offsets with WasmGC. Deploy the two files together.

In WasmGC builds for JS, the generated JS holds constant Regexp patterns of at least 128 bytes that round-trip through UTF-8. Each call writes the constant’s index into the frame. The adapter checks the expanded length against the frame limit and gives the service a private copy. Mutating that copy cannot affect another request. Dynamic patterns and non-UTF-8 bytes use the ordinary byte-list path.

| Boundary | Behavior |
| --- | --- |
| `Chiburu.export` | The [export adapter](../build/string_export.mjs) accepts a well-formed JS string and stores its reference and UTF-8 byte length in fresh RubyState for each call. It returns a JS reference directly or strictly decodes UTF-8 if only bytes are available. Inputs are limited to 1 MiB. Direct results bypass the service frame. |
| Rack input | Well-formed JS text values can travel by reference. The [fixed field index](../src/js_request_fields.wat) stores their byte counts during validation. HTTP bodies and values supplied as bytes retain their original bytes. |
| JSON, Cloudflare Access and D1 | Callers that accept references can receive [nested keys and values from JSON and Access](../runtime/host/json/value-tree.mjs) and D1 strings by reference. D1 BLOBs stay as bytes. |
| Interpreting external input as text | Unknown bytes undergo strict decoding. Even an ASCII JSON input such as `"\ud800"` can produce an unpaired surrogate after parsing. The host rejects it before passing it as a WIT string. |
| HTTP response | The [response writer](../src/wit_output.rs) checks types, encoding compatibility and size. `fetch` can pass a JS body directly to `Response`. For a mix of text and bytes, it records insertion points and assembles a `Blob` in the original order. |

The [frame limit](../compiler/ruby/host/codec.mjs) is 1 MiB. A reference counts toward that limit at its full UTF-8 byte width. `callBytes` returns a regular byte frame, and `call` and `handle` return bodies as bytes. Reference IDs stay private.

For a fixed set of permitted Rack input keys, the [compiler assigns a slot to each key](../src/wasm/request_index.rs). When arbitrary keys are allowed, [request validation](../src/scalar_runtime.wat) checks the field count and allocates a lookup table for that request. Its size is the smallest power of two at least twice the field count, with a minimum of 16 slots. Each slot stores a four-byte offset into the frame. Three fields use 64 bytes and the maximum of 4,096 fields uses 32 KiB.

### Rack input bodies

For WasmGC `call` and `fetch`, the [adapter](../build/request_gc.mjs) transfers Rack fields and body separately. JS can skip building a combined buffer. With JS strings enabled and a body of at least 64 bytes, JS retains a private snapshot. Wasm records its length and the last byte so Rack can check for a trailing NUL. The snapshot uses a range of logical offsets above the 64 MiB arena. These offsets cannot address arena storage directly.

A Ruby string returned by `rack.input.read` can refer to a range of the body. On the first byte access beyond the cached suffix, the [input runtime](../src/lazy_input.wat) allocates space in RubyState and transfers the whole body once. All existing views resolve their offsets against that allocation. When a host service such as a form parser needs that range, the adapter can copy it from the [JS snapshot](../build/request_text.mjs) into the service argument. Wasm allocates only the length word for that field in the argument frame. Mutations to a service argument cannot affect what Ruby reads after `rewind`.

The [form example](architecture.md#rack-form-parsing) has a 65-byte body. In this example JS reads the full HTTP body first and defers transfer into the byte array in `RubyState`. [On-demand input](app.md#reading-http-bodies) can also defer reading the stream itself.

```mermaid
flowchart TD
    JS["JS retains 65 bytes"] -->|defer_body| Slot["Record length and final y<br/>No body allocation"]
    Slot --> Read["rack.input.read<br/>Advance the cursor<br/>Return a string view"]
    Read --> Tail["Check for a trailing NUL<br/>Use the cached byte"]
    Tail -->|borrow-body| Frame["JS uses saved bytes<br/>for query.parse"]
    Frame --> Pairs["Rack uses the parsed pairs"]
    Pairs -->|Use fields only| Done["No further input transfer"]
    Pairs -->|Return raw bytes| Fill["materialize-body<br/>Allocate and copy 65 bytes"]
    Fill --> Reuse["Reuse those bytes"]
```

The [input object](../compiler/ruby/host/application.rb) tracks its position independently of which bytes are resident in Wasm. `rewind` only resets the cursor to zero. Storing the string in `env["rack.request.form_vars"]` also preserves the snapshot without allocating body storage. Copying a short slice inline or comparing pending bytes in Wasm can trigger the transfer earlier.

Bodies under 64 bytes transfer in full when read. The `handle` and `callBytes` entry points always transfer complete WIT frames up front. The entire body counts toward the frame limit on every path.

The URL-encoded parser returns bytes tagged as UTF-8 in Ruby. For values longer than 16 bytes, a strict decode that preserves the BOM allows the adapter to pass a JS string reference. Invalid UTF-8 travels as the original bytes.

### Example from the Articles API

The [article creation handler](../examples/articles-api/app.rb) passes the HTTP body to `JSON.parse`, checks `body.bytesize <= 8000`, writes the article to D1 and returns it through `JSON.generate`. Three lengths matter here.

1. The length of the JSON input counts bytes received on the wire.
2. The article body limit applies to the UTF-8 bytes after JSON escapes have been resolved. Both `"🍓"` and `"\ud83c\udf53"` contribute four bytes to this limit.
3. The [JSON serializer](../runtime/host/json/service.mjs) computes the output width including quotes and escapes. Passing that width with the JS reference lets Wasm enforce the frame limit without receiving the entire JSON text.

With WasmGC, the packaged [`generate-value` handler](../runtime/host/json/service.mjs) walks the JSON tree and reads JS string keys and values by reference. For a custom handler the [adapter](../runtime/host/json/value-tree.mjs) expands the strings into UTF-8 and passes a regular `list<u8>` that remains valid across suspension. Linear memory frames reserve the full string widths. The packaged handler reads them synchronously before allocating the reply.

## Storing text in WasmGC

With [instance sharing](development.md#wasmgc-instance-sharing), an immutable [GC struct](../src/wasm_compact/request_gc/text.rs) holds the `externref`, the UTF-8 byte count and the character count if known. Ruby headers and WIT frames live in a packed byte array. A separate GC array holds references at the corresponding byte offsets. This works for unaligned fields and requires no JS string IDs.

The index has one entry per 256 bytes in the packed array. The first write in a range allocates 256 reference slots for that range. Growing the packed array grows the index and preserves the existing slots.

For example, `dup` gives a second header a reference to the same immutable value. A subsequent `replace` updates only its target. Two requests can use the same offset because each starts from a different root struct. An external `callBytes` frame with a reference marker fails validation if there is no matching typed field.

### String operations and I/O

The [compiler](../src/wasm_compact/request_gc.rs) selects additional parameters according to the data each operation needs. This distinction also applies to functions implemented in JavaScript.

| Operation | Additional argument |
|---|---|
| Standard `wasm:js-string` builtins, UTF-8 byte counts and trimming JS strings | None |
| UTF-8 reads and writes, ASCII substitution | `RubyState` |
| Marking input body spans, offering text to the HTTP response | `RubyState` |

Host arguments have two sizes. The same rules apply to [flat arguments](../src/host_frames.rs) and [nested values such as lists and records](../src/wit_value_lower.rs).

- **Logical size** includes the full UTF-8 width of each string and the contents of every byte sequence. The 1 MiB WIT limit applies to this size.
- **Packed size** determines how much space Wasm and JS allocate and transfer. A JS string reference or a byte span borrowed from the saved input body takes only a four-byte length word. The reference belongs to that exact position. The next field starts immediately after the word.

For example, a referenced 3,500-byte `string` followed by a `u32` has a logical size of 3,508 bytes and a packed size of 8 bytes. JS reads the reference at the start and the integer at offset 4. For nested values, the first traversal computes both sizes and the second writes the frame.

`offer` accepts a string and its insertion point for an HTTP response. When the caller requests bytes, `offer` declines the string and Wasm writes the bytes in place.

The [adapter](../build/request_gc.mjs) keeps transfer data in a `WeakMap` keyed by the active `RubyState` reference. The [String runtime](../build/request_text.mjs) uses the same key for scratch space, a substitution table and an immutable span of the adapter's own encoded input body. Without a cached span the decoder reads the Wasm byte array. The map holds no external service bindings. The adapter removes the entry on both success and failure.

To avoid crossing the boundary once per short string, the [WIT codec](../compiler/ruby/host/codec.mjs) validates ordinary host result strings up to 16 UTF-16 code units and writes their UTF-8 bytes into the frame. Ruby can hash D1 column names directly from those bytes. This rule does not apply to Rack input fields or JSON responses whose serializer already computed the byte count.

In the opposite direction, the [JSON writer](../src/js_string_gc.wat) checks UTF-8 validity and includes byte-backed strings up to 16 bytes in the frame. Strings with a JS reference keep that reference regardless of length. Each direction uses the unit of length available to the sender before conversion.

## Sharing across requests with linear memory

The [host binding](../compiler/ruby/host/binding.mjs) reuses the compiled Wasm module and creates a fresh Wasm instance and string table for each request. An ID or heap address from one request cannot identify a string in another.

For immutable literals in a module, the byte address and length determine the contents. `$js_operand` checks the location of the backing bytes. This lets a new Ruby header borrowing the original literal benefit from the same cache. The host retains up to 256 decoded strings per module, each under 256 UTF-8 bytes.

To trace these decisions, see the [CRuby comparisons and materialization checks](../validation/js-strings/check.mjs), [concatenation and encoding cases](../validation/js-strings/concat.mjs) and [host boundary checks](../compiler/ruby/host/tests/decoder-views.mjs).
