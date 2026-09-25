[日本語](memory.ja.md)

# Memory allocation and limits

Chiburu starts with small buffers. When a buffer is full, it allocates overflow
storage. If linear memory is too small, it uses `memory.grow` in 64KiB pages.
The default limit is 32MiB for all Wasm linear memory, including the stack and RITE.

## Allocation

The VM does not use Rust's standard allocator. The bump allocator in
`runtime/src/memory.rs` manages overflow storage after `__heap_base`.
String bytes, Host replies, Array/Hash elements and object tables, String
metadata, and variable-length work buffers share this allocator.

String and Host reply buffers each start at 8KiB. Array/Hash element pools each
start at 256 slots, their object tables at 32 entries, and the String table at
512 entries. A Hash key/value pair uses two slots. Limits are not allocated in
full at startup. The linker determines initial linear memory from the selected
features, static tables, RITE, and stack.

A block at the end of the overflow area can grow in place. Other blocks move to
new storage. Capacity normally doubles, adjusted for the requested size and the
remaining memory budget. Old overflow blocks remain allocated until execution
ends. VM values use offsets or collection IDs, so moving storage preserves Ruby
references. Retaining old blocks also preserves temporary read pointers.

Array comparison scratch storage follows the current object-table capacity,
rather than allocating space for the configured maximum on every comparison.

There is no GC. Objects and temporary allocations are not reclaimed during a
run. Repeated concatenation can therefore use much more memory than the final
String. Growth alone does not solve memory use for a long-running CLI process.

## Web limits

| Resource | Default limit |
|---|---:|
| Total Wasm linear memory | 32MiB |
| Parsed HTTP request body | 1MiB |
| Total Rack response body | 8MiB |
| Form fields | 1024 |
| Form nesting | 16 levels |
| Host typed frame nesting | 32 levels |

The request limit includes multipart framing. File parts remain unsupported.
An oversized parsed body returns 413. VM allocation failures normally produce
500 through the existing error path. Depending on the allocation site, the VM
returns an error code, reports a Host reply error, or traps with a memory failure
marker. These failures are not all rescuable Ruby `NoMemoryError` exceptions.

[Cloudflare Workers](https://developers.cloudflare.com/workers/platform/limits/)
has a 128MB limit per isolate, shared by JavaScript, Wasm, and concurrent requests
in that isolate. The 32MiB VM default leaves room for parsing, transfer copies,
and response buffers. It is a policy, not a verified guarantee under concurrent
Workers load. The validation for this change runs on Node.js.

## Build settings and future CLI use

```sh
# Set a 64MiB total Wasm limit.
CHIBURU_MEMORY_MAX_BYTES=67108864 rake build

# Disable allocation beyond the initial buffers.
CHIBURU_MEMORY_GROW=0 rake build

# Omit the application-specified Wasm maximum.
CHIBURU_VM_PROFILE=cli rake build
```

`CHIBURU_MEMORY_MAX_BYTES` must be a multiple of 65536. Zero omits the linker
maximum. The `cli` profile also raises element and String count limits to
268435455. memory32, engine limits, and OS limits still apply.
The separate `rake build:cli` target now implements native allocation, standard I/O,
and `app.call(argv)`. This Wasm profile alone does not select that target.
See [CLI builds](cli.md) for its limits and build settings.

See [VM configuration](vm-configuration.md) for individual limits. Some fixed
tables remain: Array/Hash counts are limited to 1024 each; ordinary user objects
default to 32 with a maximum of 63. Frames and closures retain their existing
limits as well.

## String representation

A 64-bit String value holds a 28-bit offset, a 28-bit byte length, a 3-bit type
tag, and four flags for storage, indirection, freezing, and encoding. One bit
is unused. String length and total String arena use are limited to 256MiB−1,
independently of the total linear-memory limit. Using 32 bits for both offset
and length would require a different representation, such as a separate table.

Array/Hash offsets and lengths now use u32. Pool count limits and the memory
budget apply together; execution stops at whichever limit it reaches first.

## Host and focus

The Host reserves reply capacity with `host_reply_set_len` before writing to
the current `memory.buffer`. It does not reuse a JS ArrayBuffer view after
`memory.grow`. Resource services do not need to know Ruby pointer or String tag
layouts.

Focus snapshots use the new String representation and reserve arena capacity
before restoration. Large captured strings use static restore data rather than
a large stack temporary. Existing unsupported snapshot types, including live
Hash/Proc state, remain unsupported.

Web requests use fresh VM instances. Repeated `run` calls on the same instance
also reset bump usage and pool state, reusing the pages already allocated.
Wasm pages do not shrink. Values and pointers from an earlier run must not be
retained across the next run.

See the [archived validation record](archive/validation/memory-growth/README.md) for checks and
size comparisons.
