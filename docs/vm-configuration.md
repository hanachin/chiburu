[日本語](vm-configuration.ja.md)

# VM configuration

Chiburu starts with small buffers and grows them when required.
Build settings control the total Wasm memory limit and individual count limits. See [Memory](memory.md).

## Defaults

| Environment variable | Default | Maximum | Purpose |
|---|---:|---:|---|
| `CHIBURU_ARENA_BYTES` | 8192 | 65536 | Initial capacity of each String/Host reply buffer |
| `CHIBURU_MEMORY_MAX_BYTES` | 33554432 | 4294901760 | Total Wasm linear memory; 0 omits the linker maximum |
| `CHIBURU_MEMORY_GROW` | 1 | 1 | Set 0 to disable overflow allocation |
| `CHIBURU_MAX_PROGRAM` | derived from RITE | 16777216 | application RITE storage |
| `CHIBURU_MAX_STRINGS` | 4194304 | 268435455 | String objects |
| `CHIBURU_MAX_FLOATS` | 32 | 1000 | Float values |
| `CHIBURU_MAX_ARRAYS` | 1024 | 1024 | Arrays |
| `CHIBURU_ARRAY_ELEMS` | 4194304 | 268435455 | Array element storage |
| `CHIBURU_MAX_HASHES` | 1024 | 1024 | Hashes |
| `CHIBURU_HASH_ELEMS` | 4194304 | 268435455 | Hash element storage |
| `CHIBURU_MAX_OBJECTS` | 32 | 63 | User objects |
| `CHIBURU_MAX_IVARS` | 128 | 1024 | Instance variables |
| `CHIBURU_MAX_CLASSES` | 16 | 16383 | Classes/modules |
| `CHIBURU_MAX_FRAMES` | 16 | 128 | Call frames |
| `CHIBURU_MAX_REGS` | 32 | 255 | Registers per frame |
| `CHIBURU_MAX_ENVS` | 16 | 4096 | Closure environments |
| `CHIBURU_MAX_ENUM_CONTEXTS` | 8 | 32 | Enumerator contexts |
| `CHIBURU_MAX_TIMES` | 256 | 65536 | Time objects |
| `CHIBURU_STACK_BYTES` | 131072 | 16777216 | Wasm stack |

String storage, Array/Hash element pools, and their object tables grow from small initial capacities. Their limits are not allocated in full at startup. Element pools start at 256 slots each, Array/Hash tables at 32 entries each, and the String table at 512 entries. A Hash key/value pair uses two slots. Other metadata tables and the stack retain fixed capacities.

`CHIBURU_MEMORY_MAX_BYTES` must be a multiple of 65536. It includes the stack, static storage, RITE, and overflow allocations. `CHIBURU_MEMORY_GROW=0` rejects allocations beyond the initial buffers.

`CHIBURU_MAX_PROGRAM`, `CHIBURU_MAX_IREPS`, and `CHIBURU_MAX_REGS` are normally derived from the RITE input. `CHIBURU_MAX_CLASSES` is also estimated from CLASS/MODULE/SCLASS instructions and selected internal classes. Dynamic allocation such as `Class.new` cannot be determined from RITE alone and may require an explicit override. The build selects the smallest IREP ID width from u8/u16/u32 that fits the count. u32 builds with closures are not yet supported because they require an expanded Proc representation.

## Example

```sh
CHIBURU_MAX_ARRAYS=64 \
CHIBURU_ARRAY_ELEMS=512 \
CHIBURU_ARENA_BYTES=16384 \
rake build
```

These settings are VM build inputs. Run `rake build` after changing them.

## Test profiles

Compatibility tests use larger profiles for large test inputs.

```sh
CHIBURU_VM_PROFILE=mruby-test rake test
```

Use the `default` profile as the application baseline and adjust only the limits the application needs.

## Memory profile for a future CLI

```sh
CHIBURU_VM_PROFILE=cli rake build
```

This omits the Wasm linker maximum and raises element/String count limits to their representation limits. memory32, the 256MiB−1 String arena limit, and other fixed tables still apply. This selects a memory policy; it does not implement `app.call(ARGV)` or a native CLI backend.
