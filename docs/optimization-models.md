[日本語](optimization-models.ja.md)

# Optimization trade-offs

A smaller Wasm module can take more work to run. If eight sites repeat the same instructions, moving them into a shared function can eliminate seven copies. A request that reaches those sites 100 times now executes 100 extra calls.

When evaluating an optimization in Chiburu, consider **work during the build, bytes deployed and work per request** separately.

| Question | What to check in an application |
| --- | --- |
| Does analysis do less work? | See [`native_admission.work`](type-analysis.md#measuring-analysis-work) in `static/compiled/manifest.json` for total passes and instruction visits, including replays. |
| Is the deployed Wasm smaller? | Check the length of [`static/release/app.wasm`](architecture.md#wasm-generation-and-deployment-size). Include the accompanying JavaScript and other assets when comparing entire Workers. |
| Does a request take less work? | Check that identical inputs produce the same responses, then compare instruction counts or latency in the same environment. Measure initial instantiation separately from requests that reuse the instance. |

Paths are relative to `BUILD_DIR`. The verification tools below are optional for application builds.

## When replacing three instructions with one adds a byte

The compiler can evaluate `1 << 30` at build time. This is called **constant folding**. Here is the expression using 32-bit Wasm integers.

| Form | Wasm instructions | Expression size | Executed instructions |
| --- | --- | ---: | ---: |
| Before | `i32.const 1` → `i32.const 30` → `i32.shl` | 5 bytes | 3 |
| After | `i32.const 1073741824` | 6 bytes | 1 |

Wasm uses a variable number of bytes to encode an integer. Each opcode here takes one byte. The values `1` and `30` each take one byte, while `1073741824` takes five. The size therefore changes from `2 + 2 + 1` bytes to `1 + 5` bytes.

There are three ways to check this example.

- **Reproduce it in the compiler.** A [Rust test](../src/wasm_compact/simplify_generated.rs) transforms a small module, checks that the expression loses two instructions and confirms that the encoded module grows by one byte.
- **Find inputs that cause growth.** A [TLA+ model](../spec/NativeNumericFolding.tla) defines a set of operations and inputs. The TLC model checker explores this set. One example of growth refutes a claim that folding always saves space.
- **Prove when growth occurs.** The [TLAPS proof](../spec/proofs/EncodingCosts.tla) covers the replacement of two `i32.const` instructions and a one-byte binary operation with one `i32.const`. The expression grows by one byte exactly when both input values take one byte each and the result takes five.

## What happens with other rules

| Rule | Savings | When costs can grow |
| --- | --- | --- |
| [Fuse a store and a read](../spec/proofs/LocalTraffic.tla) | Replacing `local.set` and `local.get` for the same local with `local.tee` saves one opcode and its index, and one instruction per traversal | Given matching types and a single entry to the pair, neither the size nor the executed instruction count can increase |
| [Remove boxing of a comparison result](../spec/NativeBoxedPredicate.tla) | Five fewer instructions per successful call | Each caller now carries the comparison key. Eight uses of `1073741824` add 20 bytes in the [Rust example](../src/wasm_compact/mod.rs) |
| [Share a body across inputs](../spec/NativeSharingWork.tla) | Three calls reading `128, 128, 2` can share one body in place of two | A dedicated replay adds four visits to the original five in a model that counts one visit per call and per body |
| [Allocate text reference pages on demand](../spec/NativeTextPages.tla) | Each unused page saves 256 reference slots | The root needs one slot per possible page. At full occupancy all of those slots are extra. This excludes GC overhead |

These properties apply to individual transformations. Later rewrites, section lengths and external `wasm-opt` passes can change the final size. The compiler does not use the verification results to select build candidates.

## Run a check and read the results

Use the [validation environment](development.md#run-regression-checks) from the repository root. Start with constant folding alone.

```sh
rake 'check:tlc[numeric-folding]'
ruby -rjson -e 'p JSON.parse(File.read(ARGV[0])).dig("costs", "binary-fold")' \
  build/output/tlc/numeric-folding-tlc-summary.json
```

| Field | Interpretation for this example |
| --- | --- |
| `bytes` | The expression size changes by −5 to +1 bytes |
| `ops` | The instruction count for one evaluation changes by −2 in every case |
| `bytes.witness` | The input `[1, 30, 1]` gives the maximum increase, from five bytes to six. The entries are the left operand, the right operand and a flag for a left shift |

Every difference in `costs` is **after − before**. A positive maximum includes a `witness`. Each model's `Report` defines the input order. Different metrics may reach their maxima on different inputs.

A check can report `passed: true` even when a cost increases. The check verifies the stated properties of the rule and looks for counterexamples when faults are deliberately injected. Only the fault-free rule contributes to `costs`.

```sh
rake 'check:tlc[optimizations]'
rake check:tlaps
```

The first command runs the optimization models together. The selector also accepts a name, module or suite from the [registry](../validation/tlc-models.json). TLC requires Java. The task downloads `tla2tools.jar` on first use and verifies its checksum. Results go to `build/output/tlc/<name>-tlc-summary.json` by default.

The second command checks the proofs. Install [TLAPS](https://proofs.tlapl.us/) separately and put `tlapm` on your path or set `TLAPM` to the executable's path.

## Proof boundaries

The assumptions of each theorem in [spec/proofs](../spec/proofs/) determine its scope.

| Module | Property |
| --- | --- |
| [`LocalTraffic`](../spec/proofs/LocalTraffic.tla) | Value preservation and cost of fusing a store and read of the same local |
| [`DemandWork`](../spec/proofs/DemandWork.tla) | In a fixed finite domain, consuming each callee and object pair without requeuing seen pairs bounds visits by the number of possible pairs |
| [`PartitionCapacity`](../spec/proofs/PartitionCapacity.tla) | A column with at most six values per group can cover at most `6n` distinct values in `n` groups. This gives a lower bound for search |
| [`OptimizationLaws`](../spec/proofs/OptimizationLaws.tla) | Visit counts for batched discovery and replay, instruction counts for inlining and predicate rewriting, cost equations for index swaps and outlining |
| [`EncodingCosts`](../spec/proofs/EncodingCosts.tla) | Growth conditions for folding binary i32 expressions, fixed-offset helper costs and the relationship between page occupancy and reference slots |

TLC explores the finite states defined by each model's `Init` and `Next`. For example, [partition search](../spec/NativePartitionSearch.tla) checks pruning and backtracking against all 256 labelings for four-row, two-column examples. It also checks that search never returns a partial solution on budget exhaustion. This leaves minimality for an arbitrary number of rows open.

## Rules and units

| Area | Suite or model | Operations and metrics |
| --- | --- | --- |
| [Repeated analysis](../src/application.rs) | `NativeRecursiveDiscovery`, `request-discovery`, `check_analysis_algorithms_tlc` | Restarts, branches, resumption, heap strings and demand propagation. Counts visits, passes, required fields and estimated work |
| [Input partitions](../src/recursive_methods/input_sets/minimum.rs) | `check_graph_partition_tlc`, `check_partition_search_tlc` | Aliases, cycles, comparisons, column capacity and search budget. Counts specializations, cell probes and replay work |
| [Partial evaluation and resumption](../spec/NativePartialEvaluation.tla) | `check_pure_summaries_tlc` | Dependency changes, fresh identities, writes before exceptions and order of external calls |
| [Joining branches](../spec/NativeResidualJoin.tla) | `check_pure_summaries_tlc` | Registers and fields across successive branches, cut position on incompatible shapes and visits to common continuations |
| [Continuation inputs](../spec/NativeContinuationInputs.tla) | `check_pure_summaries_tlc` | Field presence, alias writes, rebinding and reuse across unrelated changes |
| [Return observations](../spec/NativeContinuationObservations.tla), [handler joins](../spec/NativeHandlerInputs.tla) and [heap writes](../spec/NativeHeapContributions.tla) | `check_continuation_replay_tlc` | Truth, nil and identity, arrival order and matching exception inputs, reachable frozen copies, duplicate and discarded writes. Counts continuations, handlers, freeze records and repeated solves |
| [Continuing after effects](../spec/NativeEffectContinuation.tla) | `check_pure_summaries_tlc` | Fresh replies, writes through aliases, state on failure and event count and order |
| [Control transfers](../spec/NativeControlContinuation.tla) | `check_pure_summaries_tlc` | Conditional writes to captured locals, loop-carried values, updates and event order on exceptional exits |
| [Rebinding in specialized functions](../spec/NativeSpecializedContinuation.tla) | `check_pure_summaries_tlc` | Unobserved and absent fields, read and write permissions, target identity and current arguments |
| [When to try partial evaluation](../spec/NativePartialAdmission.tla) | `check_pure_summaries_tlc` | Repeated inputs, immediate updates, probe budgets and access checks limited to the verified prefix |
| [Representing partial results](../spec/NativeResidualRepresentation.tla) | `check_pure_summaries_tlc` | Stable inputs, writes through aliases, String identity, character counts and intermediate overflow |
| [Local allocations and writes](../spec/NativeLocalEffects.tla) | `check_pure_summaries_tlc` | Two calls that may alias, lazy allocation, prior values, shared identity, frozen receivers and dispatch changes |
| [Nested allocations and staged writes](../spec/NativeStagedEffects.tla) | `check_pure_summaries_tlc` | Child-to-parent references, reads through aliases of fields and Hash entries, and the updates preceding a frozen store |
| [Effects across a call](../spec/NativeEffectIntervals.tla) | `check_pure_summaries_tlc` | Resumption, alias writes, missing keys versus nil values, method overrides, frozen objects and exceptional exits |
| [Ordered accesses](../spec/NativeOrderedEffects.tla) | `check_pure_summaries_tlc` | Snapshots before and after a field write, aliasing, order of Hash stores, guard failure and exceptional exits |
| [Dependency worklist](../spec/NativeDependencyWorklist.tla) | `check_graph_partition_tlc` | Compares results and body visits with full iteration on every three-function directed graph, including empty initial results, exceptions, newly reachable calls and changes confined to the heap |
| [Caller retries](../spec/NativeCallerRetry.tla) | `check_graph_partition_tlc` | Changes to the child's dependencies or the caller alone. Checks arguments, write destinations, exit targets, published heap facts and the number of solves |
| [Sharing intervals across specializations](../spec/NativeSourceIntervals.tla) | `check_graph_partition_tlc` | Two activations with different aliases, fields, encodings, overrides, writes and exits. Compares modeled body count with distinct alias and dispatch pairs |
| [Ruby calls](../src/call_prefix.rs) | `check_ruby_shortcuts_tlc` | Readers, empty iteration, guarded calls, shared argument and assignment prefixes and regexp tries. Counts skipped operations and table bytes |
| [Arrays](../src/wasm/array_tuples.rs) and [request fields](../src/wasm/request_index.rs) | `check_lowering_algorithms_tlc` | Header copies, name comparisons and index bytes |
| [Wasm rewrites](../src/wasm_compact/) | `check_wasm_rewrites_tlc` | Constants, locals, stack, unused inputs and results, predicates and inlining. Counts fragment bytes and instructions |
| [Code and data sharing](../src/wasm_compact/generated.rs) | `check_wasm_sharing_tlc` | Indirect dispatch, function merging and ordering, outlining, operand tables and immutable data. Counts extra instructions per call and encoded bytes |
| [Temporary values](../src/wasm_temporaries.rs) and storage | `check_wasm_storage_tlc` | Live intervals, conflicts, forwarded values, memoization, rescans and drops at control transfers |
| [WasmGC](../src/wasm_compact/request_gc.rs) | `check_request_gc_tlc` | RubyState and host argument propagation, lazy text pages and fixed offsets. Counts reference slots, code bytes and instructions per call |
| [Initial data packing](../src/wasm_compact/packing.rs) | `check_packed_data_tlc` | Overlapping LZ copies, delta and transpose filters, individual rANS and range coding steps. Counts payload bytes and restoration work |
