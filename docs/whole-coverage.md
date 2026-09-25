[日本語](whole-coverage.ja.md)

# Ruby compatibility

Chiburu uses mruby 4.0 as its comparison baseline.
The same RITE is executed by reference mruby and Chiburu, and selected assertions are compared.

## Current measurements

| Area | Passed / in-scope assertions | Status |
|---|---:|---|
| Ruby core | 604 / 604 | Measured assertions pass |
| 25 measured core extensions | 513 / 513 | Measured assertions pass |

These numbers describe measured assertions. They are not a percentage of the complete Ruby API.

## Core

Main measured areas include:

- Array
- Hash
- String
- Integer / Float / Numeric
- Range
- Enumerable
- Class / Module / Object
- Proc and blocks
- Exception
- Symbol
- Core Ruby syntax

Chiburu discards the VM after every request, so Ruby GC control APIs are outside its execution model.
Diagnostic and C-extension surfaces such as backtraces, the C API, and `source_location` are kept outside the VM core.

## Measured extensions

Main measured extensions include:

- array-ext
- catch
- class-ext
- enum-ext
- hash-ext
- kernel-ext
- metaprog
- method
- numeric-ext
- object-ext
- pack
- proc-ext
- sprintf
- string-ext
- struct
- toplevel-ext
- range-ext
- symbol-ext
- compar-ext
- set
- data
- enumerator
- encoding
- time
- strftime

Time, Encoding, Set, Data, and Enumerator also participate in per-application feature selection.

## Validate an application

Chiburu includes only the Ruby selected for the application.
Compatibility therefore depends on both Ruby behavior and the selected VM features and capacities.

Basic application checks:

```sh
rake build
rake test:integration
rake test:vm
```

For focus builds:

```sh
rake test:focus
```

For comparison against mruby:

```sh
CHIBURU_VM_PROFILE=mruby-test rake test:mruby
```

Raw measurement data and focused validation records live under `results/` and `docs/validation/`.
