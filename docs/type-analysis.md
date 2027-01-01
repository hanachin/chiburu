[日本語](type-analysis.ja.md)

# Type analysis for request handling

Chiburu's `static-aot` backend starts at the initialized Rack application's `call` method. It asks **what must remain in Wasm to handle requests that satisfy the input contract?** Type analysis is part of the symbolic execution that answers this question. The result is a `Plan` containing expressions, branches, effects, and functions needed at runtime.

## Why precision matters at the edge

On Cloudflare Workers, the size of the deployed Wasm, instance initialization time, and CPU time per request all matter. Shipping method tables for every Ruby class, constructing them at startup, and searching them on each call would incur costs in all three areas.

Chiburu uses the receiver's known class and identity together with the inheritance relationships and method definitions captured at initialization to resolve calls at build time. Once it knows the target, it can follow the body or use a matching built-in operation. Even when the value is unknown, knowing its type can eliminate tests and unreachable branches. Generating a separate body for every call can also inflate the Wasm. The analyzer determines which differences affect the result so it can share code where possible.

Ruby code can redefine core methods during initialization. In [src/admission.rs](../src/admission.rs), `Contracts::intrinsic` checks the assumptions of a built-in operation against the core baseline. A test in [tests/native_guards.rs](../tests/native_guards.rs) shows that changing an unused method leaves the check for `Integer#+` intact, while changing the body of `Integer#+` itself fails the check.

## From initialization to Wasm

| Stage | Implementation |
| --- | --- |
| Ruby initialization | [compiler/ruby/build/pipeline.rb](../compiler/ruby/build/pipeline.rb) and the `native_rite.rb` and `native_rite_runtime.rb` files in [compiler/ruby/capture/](../compiler/ruby/capture/) translate instructions from `mrbc` into Ruby and initialize the app inside CRuby's `Ruby::Box`. |
| Input preparation | [compiler/ruby/capture/preparation.rb](../compiler/ruby/capture/preparation.rb) and related files combine the core and app records. The `snapshot` in `prepared.json` contains initialized objects, classes, methods, closures, bytecode records called IREPs, and request input constraints. |
| Analysis entry | [build/native_static_pipeline.rb](../build/native_static_pipeline.rb) passes the input and `compiler/ruby/build/native-core-baseline.json` to [src/main.rs](../src/main.rs). In [src/application.rs](../src/application.rs), `prepare_entry` checks core definitions and the entry point. Then `analyze_admitted` runs `analyze_passes` and `analyze_entry`. |
| Symbolic execution | [src/machine.rs](../src/machine.rs) steps through instructions. In [src/symbolic.rs](../src/symbolic.rs), `analyze_work` processes paths and builds the control flow and functions in the `Plan` defined in [src/plan.rs](../src/plan.rs). |
| Code generation | Starting at `lower` in [src/wasm.rs](../src/wasm.rs), the compiler organizes the remaining control flow and lowers the required expressions to Wasm. See [Wasm generation and deployment size](architecture.md#wasm-generation-and-deployment-size) for function sharing and size comparisons. |

Ruby runs top-level gem and application code during [initialization](mruby.md). Rust's `Machine` starts from that state and examines instructions reachable from request handling at build time. No request samples enter type inference.

The compiler releases the input bytes after parsing the JSON. If `--auto` switches from static analysis to the [returning VM boundary](../src/returning_boundary.rs), both paths start from the same validated image. The regexp caches used by static analysis stay local to that attempt.

### Ruby analysis and Rack I/O

Consider a method that returns `flag ? 2 : 1`. When both paths return immediately, [local_join.rs](../src/local_join.rs) can combine them into one expression that selects an integer. The same checks apply to a Ruby method and a Rack application. If the integer is the final application result, response validation rejects it because Rack requires a three-element tuple.

- **Ruby analysis** uses dispatch, types, identity, live values, exceptions and writes to determine which optimizations apply. [admission.rs](../src/admission.rs) checks the relevant method definitions before substituting a built-in operation.
- **Execution order** is represented in the control-flow graph. `symbolic::analyze` can record host calls and shared string writes where they must execute. A [pure call probe](../src/pure_summaries.rs) tracks the reads on which its result depends and rejects candidates that require runtime effects.
- **Rack I/O** has separate input and output checks. [request_resources.rs](../src/request_resources.rs) records the origin of the input object. [rack_response.rs](../src/rack_response.rs) converts the result when the application exits. Blocks and outlined functions can inherit the input while returning Ruby values and exceptions to their callers.

## What the analyzer tracks

Most of the Rust analysis modules sit directly under [src/](../src/). These files describe different aspects of the same request.

| Information | Files | Representation |
| --- | --- | --- |
| Dispatch and location | `world.rs`, `flow.rs`, `machine.rs` | `World::lookup` searches for methods. An IREP record ID and instruction position identify a program point. |
| Values and identity | `value.rs`, `state.rs` | `Value` distinguishes known integers and byte strings, references to saved objects (`Saved`), references to objects allocated during analysis (`Local`), and other values. Saved objects can change, so each path tracks heap writes. |
| Runtime values | `expr.rs`, `request_environment.rs`, `integer_limits.rs` | `Value::Dynamic { id, types }` carries an expression ID and a set of possible types. `Expressions::intern` gives identical expressions the same ID. A `Domain` can also describe string encoding, collections, and finite sets or intervals of integers. |
| Strings | `string_facts.rs`, `ascii_outputs.rs`, `heap_strings.rs` | Possible pairs of Ruby encoding and byte properties, path-specific ASCII proofs, and aliases and writes through the heap. |
| Path conditions | `branch_facts.rs`, `predicate_type_phi.rs`, `symbolic.rs` | Truth tests, nil checks, and comparisons with literals establish facts along a path. When a condition remains unknown, analysis follows the feasible paths. |
| Joins | `frame_liveness.rs`, `value_join.rs`, `local_join.rs`, `return_join.rs` | The analyzer identifies registers read later and merges values and continuations. Paths stay separate when a join cannot preserve aliasing, writes, or exceptions. |

For example, `ArticlesAPI#unmatched` in the [Articles API](../examples/articles-api/app.rb) reads `env["PATH_INFO"]` and tests `path == COLLECTION` and `path.start_with?(DETAIL)`. The [input settings](../examples/articles-api/build-options.json) require a UTF-8 string for `PATH_INFO`.

- Initialization establishes that `COLLECTION` is `"/api/articles"`. The path's contents depend on the request, but the compiler can select a string comparison without knowing the contents.
- `Types` is a bit set. A required string can use `BYTES`. A string that may be absent can use `OPTIONAL_BYTES` (`NIL | BYTES`). In the latter case, only paths that rule out nil can assume a string.
- If earlier conditions leave the comparison undecided, its expression and branch remain for runtime. Knowing the type of the path can still leave the response status open.

In the [Sinatra blog](../examples/sinatra-blog/app.rb), Mustermann builds its parameter conversion table on first use with `@param_converters ||= scan_params(to_ast)`. Route registration has already cached the syntax tree in an `ObjectSpace::WeakMap`. The key and tree [remain alive for the lifetime of each RubyState](architecture.md#object-lifetime-in-rubystate). When the lookup key is provably the same object as a saved key, [src/saved.rs](../src/saved.rs) returns a reference to the saved value. The analyzer follows that reference, accounting for writes along the current path, and folds the table construction. Static compilation declines lookups without a proven identity match and mutations of the map itself.

For methods that initialize a field with `@field ||= ...`, [src/memo_summaries.rs](../src/memo_summaries.rs) records the saved objects read, the return value and the instance variable writes. Another path or analysis pass can reuse that computation for the same method, receiver and arguments if the inputs are unchanged. Each replay recreates fresh objects on the current path and preserves aliases between the return value and the written fields. Changed inputs or effects outside this representation cause the analyzer to follow the method normally.

In `total = 7; items.each { |s| total += s.bytesize }`, the number of items can vary at runtime. Only `total` needs to pass from one iteration to the next. [src/arrays.rs](../src/arrays.rs) replaces one local in the immediate caller with a formal parameter and reads its value at each normal block exit. When all other observable state is invariant and no effects or exceptions remain, `Expr::Fold` carries the value in a Wasm local. An empty array leaves the initial value intact, and `each` returns the original array. For integer addition and subtraction, [src/integer_limits.rs](../src/integer_limits.rs) checks that intermediate values within each iteration also fit the integer representation. For straight-line additions and subtractions of integer literals or item byte lengths, [src/wasm.rs](../src/wasm.rs) keeps the accumulator in an `i64` local and boxes it once at loop exit.

[String analysis](../src/string_facts.rs) tracks three possible byte classes for each of UTF-8, US-ASCII and ASCII-8BIT. The classes are ASCII, valid UTF-8 containing non-ASCII characters, and invalid UTF-8. A branch joins the sets of pairs. In `flag ? "🍓" : "\xFF".b`, both arms satisfy Ruby’s `valid_encoding?`, but only the first can cross a WIT `string` boundary unchanged.

Results are shared within a query. A retag preserves the bytes, while a possible write through an alias invalidates content proofs. When the character count always equals the byte count, generated code can load the header. For proven UTF-8 it can [count continuation bytes in Wasm](../src/utf8_length.wat). The general scan counts each invalid byte as one character. See [Ruby string architecture](strings.md) for the storage choices.

### Ordered callbacks

A block can read the state left by the previous call. Here `["a", "b"]` produces `["start", "a"]` and leaves `last` equal to `"b"`. With `["a", "bad", "c"]`, the handler sees `"bad"` and the block never visits `"c"`.

```ruby
last = "start"
begin
  labels = rows.map do |row|
    begin
      raise ArgumentError, "bad row" if row == "bad"
      last
    ensure
      last = row
    end
  end
rescue ArgumentError
  labels = [last]
end
```

The [iterator analysis](../src/arrays.rs) first checks whether a block can be expressed as a value. In this check it keeps branches separate and combines their results with `select`. For example, `words.reverse_each { |word| return word if allowed(word) }` can select the matching string even if `allowed` branches. This keeps temporary stores used for sharing control flow out of the block’s effects.

When an expression cannot describe all the exits of an Array `map`, `collect` or `each` block, the analyzer can build an [ordered loop](../src/host_each.rs). The first analysis identifies writes to objects that already exist at the call site. [Loop state](../src/host_each/carry.rs) gives captured locals and instance variables slots for scalar values. Writes to an object captured at initialization belong to the current request. Aliases of an initially empty Array or Hash can share a single runtime collection.

Suppose `writer.saved = s` in a block creates `@saved` for the first time. The loop carries the value and the presence of the field separately. Both an empty input and an assignment of `nil` leave a read of `@saved` returning `nil`. Only the assignment makes `instance_variable_defined?` return `true`. Every alias of the receiver uses the same slots.

A field may receive a new type on a later iteration. For example, in `@previous = @current` followed by `@current = s`, the first assignment can copy a string only after the first trip. When the exit reveals another field or widens its possible values, the analyzer repeats the block with the wider input. It retains the original values for the empty input.

The loop initializes the slots once, including for empty input. Each iteration reads a snapshot, executes the block and its `ensure` handlers, then commits the new values together. A raised exception transfers control to the caller with the changes made so far. A `break` targeting this iterator returns its operand. In either case the partial `map` result stays private. A temporary assignment followed by restoration may leave the original reference in place. Reads through another alias during the block still see the assignment.

The slots can hold strings, integers, booleans and `nil`. The ordered pass checks every exit against the slot types, string encodings and integer bounds. If a write falls outside the representation, the compiler rejects the loop. The same analysis handles [rendering the blog’s list of articles](../examples/sinatra-blog/html_helpers.rb) without using the SQL row limit to generate code.

## What a method needs from its caller

A `native` function in [src/recursive_methods.rs](../src/recursive_methods.rs) is a function the compiler extracts from Ruby bytecode. This term is separate from Ruby C extensions. The compiler may inline a body at its caller or create several functions for one IREP.

1. **Discover required fields.** [src/instance_projection.rs](../src/instance_projection.rs) selects the part of the receiver's state passed to a function. In [src/projection_reads.rs](../src/projection_reads.rs), `Contracts` records instance variable paths read and written per IREP. An omitted field has an unknown value. If the body needs it, `NeedProjection` requests the path and triggers another analysis attempt. `NeedEnvironment` collects dependencies on Rack environment keys.
2. **Decide whether calls can share a function.** The `compatible` check and the comparison of argument `kinds` cover the IREP and entry position, receiver state, argument kinds and arity, environment, exception context, and nonlocal exits. Even for arguments of the same class, a saved object's ID can affect the result.
3. **Stabilize recursive results.** When recursion widens the possible normal returns or exceptions, the analyzer revisits the body. The fixed point is reached when both stop growing. [src/native_admission.rs](../src/native_admission.rs) checks dependencies including callees. Incomplete discovery results stay out of the emitted program.

Suppose `store` reads `@open` and assigns `@value`. The first inlined call can identify the input and the write together. If a later, isolated body also needs the old `@value`, the analyzer retries that body with the extra input. The earlier inline expansion remains valid. Changes to shared cells or environment contracts still require checking their dependents.

Several continuations can reach the same send, so even a single call in the source can cause repeated analysis. The [call site counter](../src/projection_reads/callees.rs) groups visits by caller, instruction position and resolved callee. For example, if `display.item(parts)` reads an array and `@options`, the analyzer compares the estimated work of expanding branches and calls with the cost of passing inputs. Only the candidate site and target carry over to the next pass. The compiler checks the actual fields and arguments at each call.

An earlier call may have exposed a string in a field to another reference that can change its encoding. When runtime encoding tags are available, the caller passes the string reference and the callee can read the current tag on demand.

Suppose `reader.choose(env)` reads `env["PATH_INFO"]` and `settings[:enabled]`. If `settings` returns `@settings`, a small plain Hash with Symbol keys, the analyzer records the path `["@settings", ":enabled"]`. Nested lookups can lead to another Hash or a Ruby object. Paths that reach the same object share a node, including back edges in cyclic structures. Reading an unexamined key requests a new path. A confirmed miss supplies `nil`. Adding the key or changing its value supplies a new input at the next call. Unread values do not become function arguments. This projection requires a verified built-in `Hash#[]`. Writes and enumeration use the caller’s view of the Hash.

For example, the built-in conversion in `Array(options[:allowed])` only uses its argument. A shared function can apply it even with a partial view of the implicit receiver. Ordinary method lookup gives application overrides priority, and the analyzer [verifies the built-in conversion](../src/conversions.rs) before using it.

The analyzer retries locally when it can supply missing information there. When changes to function boundaries or shared representations invalidate the assumptions of a pass, `analyze_passes` starts again from the entry point. [src/recursive_methods/restart.rs](../src/recursive_methods/restart.rs) checks dependencies to determine which groups of functions remain reusable. [src/pure_summaries.rs](../src/pure_summaries.rs) reuses results of calls proven free of side effects.

### Which callers need another analysis?

Suppose `A` calls `B` and `C`, and `B` calls `D`. When `D` gains a possible exception, the analyzer revisits `B`. If `B` handles the exception and reports the same result and effects to its callers, propagation stops there. The change to `D` leaves `C` alone.

The [worklist](../src/recursive_methods/dependencies.rs) records the readers of each provisional specialization. Observing that a call has no normal exit yet counts as a dependency, even if the call disappears from the plan. Rebuilding a body replaces its previous edges with the reads on the new paths. Readers later in the current round can run immediately. Earlier readers and self edges go into the next round. Several updates to one reader share a queue entry. The same rule handles mutual recursion.

The observed result includes returns, exceptions, nonlocal exits, environment keys, cell requirements and forwarded writes. For string encodings and frozen status in the shared heap, the analyzer records each query, its answer and its readers. A change to heap facts triggers one check per distinct query. A changed answer wakes its readers even when the writer returns the same result. The analyzer also checks shared assumptions such as expression metadata and function identities. Bodies remain private until convergence and validation of their callees.

Call order can change between passes over the same initial state. When recording load dependencies, the analyzer can also reuse expensive groups and their callees from the preceding pass. A region result keeps its local node number when its function moves. The analyzer rechecks a header encoding decision at each call where that decision can change the input type.

A [load during analysis](../src/load_hints/inputs.rs) can change definition numbers and call order. The analyzer [rebinds references](../src/recursive_methods/restart/relocate.rs) to verified definitions, shared input expressions and previously restored callees. An unverified dependency causes the group to be analyzed again.

If two specializations inline the same method, both depend on its definition. The innermost group records each distinct read and passes the set to its caller when it finishes. Even a discarded result can influence a decision in the caller, so its reads still propagate. Each enclosing group determines independently whether a callee lies outside its boundary.

During a load, groups share comparison data for definitions and saved objects within one image and one mapping of definition numbers. Each group still checks its own dependencies, including inlined calls, child bytecode and failed constant or method lookups.

When [restoring a body](../src/plan.rs), adjacent exits that share an environment table or heap under the same renaming can share its translated form. If a branch updated an object, the analyzer checks its contents again even when its local ID is unchanged. Expression checkpoints share immutable descriptions of array and hash element types. Updating an expression's types replaces its description and leaves earlier checkpoints intact.

The analyzer checks [specialization decisions](../src/recursive_methods/restart/projections.rs) for the argument and field combinations the group actually queried. It adds newly recorded refusals once, after validation. If the per-method limit can affect a decision, it checks the entire history for that method.

The call signature includes the keys passed from the request environment (`env`). If analysis of the body also queried the required keys, the analyzer checks those answers too.

Each group [records its contributions](../src/heap_strings.rs) to the string analysis, including encodings, possible mutability and flows between storage locations. For example, two specializations may both store UTF-8 strings in the same array. The second store leaves no difference between the input and output facts. Recording both stores lets either specialization supply its own facts if the other disappears on the next pass.

Before replaying the recorded operations on a different input, the analyzer checks that they reproduce the original output on the original input. For encoding bounds fixed during a pass it compares only the locations queried and records those observations again. A query about the evolving set of encodings or the frozen state requires an exact match of the string facts. The same restriction applies after rolling back speculative heap writes. A write that repeats an existing fact can pass the output check even when the analyzer discarded it.

A leaf can be reused under a different `catch` if it never queried a target or issued a `throw`. If the caller has modified additional objects since initialization, the analyzer checks that the leaf did not read them, including reads folded into constants.

For example, a recursive method may call `words.include?(word)` on an initialized array of ASCII strings. When the array and its elements are unchanged and the built-in comparisons apply, [the analyzer](../src/saved.rs) can use a lookup table that returns a boolean. Changing an element in the caller invalidates a result that depended on it, even if the array itself is unchanged. A string-keyed Hash with boolean values and a boolean default can use the same index for the keys whose values differ from the default.

A caller can register a function before the worklist reaches it. A nested group that observed the initial result can rejoin the enclosing solve if exactly one unvisited sibling has the same input contract. An intermediate result cannot substitute for that initial state. The analyzer checks the complete call graph again before keeping a group across a load and before code generation.

The verbose build log separates reuse of decoded bytecode (`capture_records`), results of pure calls (`capture_source_proofs`) and complete groups (`capture_bodies`). In `capture_bodies`, `decisions.restored` counts successful group restorations. The counts for changed numbering (`relocated`) and references to earlier restored bodies (`rebound_callees`) can overlap. The `staged_siblings` counter records restorations that leave an unvisited callee on the enclosing worklist. The `visits_saved_by_record` map attributes the skipped analysis work to each group’s root method. These counts measure compiler work. Wasm execution is measured separately.

A caller may need an additional field after analyzing several children. A [local retry](../src/recursive_methods/retry.rs) can retain multiple completed groups in the same pass. For a call across groups, the referenced function must still occupy the same slot with the same incarnation. A dependency on a provisional parent prevents replay. Retention requires at least 1,024 instruction visits and an expression range of at most 32,768 entries per group.

On reaching the call again, the analyzer checks argument types, field layout, exception context, dispatch, admission decisions for the methods consulted, and heap and expression facts. For older strings, it checks escape status only where the child inspected it. A match restores the heap facts established by the child and builds the call with the current arguments and write destinations. A mismatch triggers ordinary analysis.

Restoring a group skips the [iterations of a self-recursive call](../src/recursive_methods/transitions.rs) that would otherwise prepare later passes. The analyzer keeps input and output pairs for the exact published body, indexed by its position in the group. It binds each pair to the new definition and rechecks the input summary and dependencies at the point of use. Each solve still starts with an unknown result. A replacement body occupying the same slot cannot inherit those pairs.

### Evaluating the known part of a call

```ruby
def price(quantity)
  rate = @settings.multiplier * 30
  rate * quantity + 1
end
```

Suppose `multiplier` reads a field initialized to 4. If the analyzer can bound the request's integer `quantity` tightly enough to rule out overflow, [partial evaluation](../src/memo_summaries.rs) computes a rate of 120 at build time. Each call retains the expression `120 * quantity + 1`.

Ordinary method analysis and partial evaluation [observe the same field operations](../src/projection_reads.rs). An isolated probe records reads and writes on the initialized heap by [object identity and field name](../src/projection_reads/dependencies.rs). Writing `@multiplier` through an alias invalidates the rate. Changing only `@trace` allows reuse. Copying all the fields with `dup` creates a dependency on the whole instance.

For lazy initialization written with `@table ||= build` or an early return, the probe records the return value and writes along the path it took. The [result graph](../src/memo_summaries/graph.rs) binds each call's operands and allocates fresh objects before connecting their references. This preserves cycles and aliases. A later call in the same request sees the updated field.

#### Deciding when to try partial evaluation

The analyzer makes two decisions. It estimates whether a region is worth exploring. After interpreting that region in isolation, it checks which part can safely run with the caller's current inputs.

```ruby
def adjusted(n)
  base = yield n
  (base * 3 + 7) * 2
end
```

The [candidate analysis](../src/memo_summaries/admission.rs) records straight-line regions once per control graph. At function entry and after a control transfer, it considers a region with a field or captured-variable store immediately. For a region with only computation, such as the arithmetic after `yield`, it waits for the same input conditions at the same location and looks for at least three operations, excluding register transfers and constant loads. This heuristic allows one operation each for binding inputs and restoring the frame. If the probe stops early, the verified prefix must satisfy the same test on its own.

For a computation following a series of register transfers, the first consumer is the starting point. Different request values can share the required input conditions. Different integer bounds can separate them. Seeing the same inputs once in ordinary analysis and once during specialization gives no evidence of recurrence within either context. The analyzer counts observations separately and shares verified results across contexts. A new Ruby call ends the linear probe so that its own result can be shared across callers.

Whole calls, forward forks and continuations after an ordered operation can be tried on the first encounter. The analyzer keeps separate limits on new probes for each kind of entry. When the limits are reached, existing proofs remain available. A repeated input signature is only a reason to try a proof. Every reuse still checks the actual dependencies.

For example, a method may read `@base`, compute a value, then conditionally assign `@tag`. Even if the caller has changed `@tag`, the prefix that reads only `@base` can be reused. If the first operation already reads a changed field, the initialized heap cannot supply that input. The [probe](../src/memo_summaries/residual.rs) keeps the work and dependencies at each usable cut together. When only part of a method can be replayed, an operation beyond the cut cannot justify replaying a prefix consisting solely of register transfers. The [bounded model](../spec/NativePartialAdmission.tla) checks scheduling and the access checks at that cut.

Separately initialized objects can share the [partial evaluation of methods and block calls](../src/memo_summaries/static_calls.rs). For example, in `@table ||= @rows.map { |row| row.price * @rate }`, two receivers of the same class can differ in unrelated fields if their directly read `@rate` and the values and references in the rows agree. A send to the implicit receiver or another path from an input back to that receiver requires its complete layout.

The [input graph](../src/memo_summaries/static_calls/inputs.rs) assigns slots in encounter order from the receiver and arguments. Passing the same row twice repeats a slot. Two distinct rows with equal values occupy different slots. Cycles point back to existing slots. The comparison also covers array and Hash order, Hash defaults, string bytes and encodings, and frozen state.

Replay binds input slots to the current objects, allocates fresh result identities, connects references and applies verified instance variable writes. The analyzer continues normally when a constant independently reaches an input, a block captures outer locals, a call changes collection contents, or the proof exceeds its graph or instruction budget.

Dependencies from the callee also guard the enclosing method. For example, if `@settings.multiplier * 30` only reads a field and performs integer arithmetic, updating `@trace` on the same settings object preserves the result. A call to `@settings.dup` copies even fields that the source never names, so it requires a guard on the whole object.

### From partial evaluation to residual code

**Residual code** is the work that remains until a request arrives. Consider a method that reads the clock only when the quantity is nonzero.

```ruby
def quote(n)
  @count += 1
  amount = n + @base
  return amount if n == 0
  amount + Time.now.to_i
end
```

With `@base` initialized to 7, the [partial evaluator](../src/memo_summaries/residual.rs) records the expression `n + 7` and the update to `@count`. It saves the instruction position before the branch and the registers needed from that point on. [Symbolic execution](../src/symbolic.rs) resumes there, so the increment happens once and the clock read and its exceptional edge stay inside the nonzero arm. This handoff happens at compile time. The Wasm module needs no bytecode interpreter for it.

```mermaid
flowchart TD
    Probe["Evaluate with known values and runtime parameters"] --> Join{"Can both arms safely become expressions?"}
    Join -->|Yes| Select["Select registers and fields with the same condition"]
    Select -->|Common continuation| Once["Analyze the suffix once from the join"]
    Once --> Probe
    Join -->|No| Cut{"Can we reproduce the prefix state?"}
    Cut -->|Yes| Resume["Restore writes and live registers"]
    Cut -->|No| Entry["Analyze from the original call"]
    Resume --> Graph["Record branches, external calls and exceptional edges"]
    Entry --> Graph
    Select -->|Both arms return| Result["Select the return value"]
    Result --> Plan["Emit Wasm from the Plan"]
    Graph -->|Known inputs on the normal successor of an effect| Probe
    Graph --> Plan
```

Consider a clock read after `amount = n > 1 ? @rate * n : @base`. The [control-flow analysis](../src/block_flow.rs) finds the first instruction common to the two paths. The partial evaluator stops both arms there and uses the [same live-register merge](../src/local_join.rs) as ordinary analysis. It visits the continuation once and can hand off to symbolic execution immediately before the clock read. A partially explored arm can never supply a restart point.

When both arms are free of external effects and exceptions, the compiler can select between scalar values if reference edges, field presence and order, array lengths and Hash keys agree. For example, [integer interval analysis](../src/integer_limits.rs) folds `7 * n` to 7 on the arm where `n == 1`. This fact stays local to that arm. A field read by just one arm still contributes a dependency. A reusable prefix carries only its own dependencies. The analyzer checks later reads and writes against the caller's state when it resumes.

Runtime parameters include bounded integers, booleans and strings with a known encoding, including optional strings. Reads of potentially shared mutable string content stay in the ordered control graph. The probe can borrow a reproducible graph of ordinary request-local instances if they remain unchanged and no references escape. Up to eight unresolved branches can be nested. Sequential branches reuse the same depth after each join. An instruction budget bounds the whole probe. For a probe starting at method entry, resumption requires a point in the outer frame where no block or exception handler needs reconstruction. If there is no safe point to resume, analysis starts from the original call.

A [bounded TLC model](../spec/NativePartialEvaluation.tla) compares return values, fresh identities, updates visible on exceptions and the number and order of external calls against direct execution as arguments and dependencies change.

The [join model](../spec/NativeResidualJoin.tla) explores three successive diamonds in either arm order. It checks register and field values against direct execution and counts one visit to the continuation of each successful join.

### Continuing partial evaluation after an effect

Both timestamps below are unknown until the request runs. Treating the first reply as a parameter lets the compiler build the calculation that precedes the second read.

```ruby
@price = n
first = Time.now.to_i
if first > 20
  @price += @rate
else
  @price += @base
end
second = Time.now.to_i
@price + second
```

[Symbolic execution](../src/symbolic.rs) records external calls, checks that can raise and ordered updates in the control graph. On the normal successor, [partial evaluation](../src/memo_summaries/continuation.rs) can start again and proceed up to the next effect. The request still reads the clock twice. If the second read fails, `rescue` and `ensure` observe the value of `@price` just before that read. The range of seconds checked by the decoder also lets the compiler omit overflow checks on additions that fit within the integer range.

For example, if `@rate` is 7 and `@base` is 3 and both additions are safe, the compiler builds `n + (first > 20 ? 7 : 3)`. This requires the same integer operation and left operand, with only the constant on the right differing. The shared calculation stays in a single expression even when the price feeds both a subsequent addition and a string conversion.

#### Inputs used now and inputs carried forward

Suppose the request's `env` is needed after the second clock read. The arithmetic above is independent of its contents. Even an assignment to another local can carry the original reference through the interval. Each use binds the slot to the current input, so a later mutation through the other local reaches the original object.

The [input analysis](../src/memo_summaries/continuation/demand.rs) uses [register reads and writes](../src/frame_liveness.rs) to follow values through moves, field accesses and calls. If `input.weight` only reads the weight field, the compiler can skip the environment stored alongside it. The probe checks actual dispatch and [recorded accesses](../src/projection_reads/dependencies.rs) on both branches. A missing input can refine the projection within the same work budget.

Cache entries match the restart position, upper bound, types and ranges used by the computation, field presence and alias relationships. A slot carried forward has no constraint on its contents or type. Partial evaluation stops before testing or computing with an opaque operand. An operation that may inspect the entire object requires its full layout. The [input model](../spec/NativeContinuationInputs.tla) checks that a write reaches the current array when the reference changes and that unrelated inputs do not prevent reuse.

The original frame and its handlers stay in place, allowing evaluation inside a single protected region. At a back edge, a change of protection or a value that cannot be reproduced, symbolic execution continues from the last verified point. The [continuation model](../spec/NativeEffectContinuation.tla) compares two uses of an interval with direct execution, including replies, aliased writes, state on failure and event order.

#### Resuming after a control transfer

```ruby
total = 0
items.each do |item|
  n = item.bytesize
  total = n + 7 if n > 1
end
total
```

The false arm has no assignment, yet the join needs the incoming value of `total`. The probe maps [captured locals](../src/memo_summaries/continuation/lexical.rs) to extra registers. A join of differing values counts as a read. Each application locates the slots in the current activation and publishes only the changes in the verified interval. Restored closures sharing a cell use the same write operation as ordinary assignment. If two coordinates cannot be treated independently, symbolic execution handles the original instructions.

The [control graph](../src/flow.rs) identifies straight-line regions following a call, a branch or a handler prologue. At a runtime branch, the evaluator also looks for a common forward continuation. Ordered array and hash operations, loop back edges, non-local returns, raising an exception and selecting its handler stay on the graph. Inside `rescue` and `ensure` the original frame retains `$!`. The probe accepts operations that can be reproduced independently of this context. An operation whose write target cannot be identified remains on the control graph.

When a short-circuit expression such as `if a && b` tests the same register again at the join, [local branch merging](../src/local_join.rs) can use facts learned about the left operand on the path that evaluates the right operand.

[Loop analysis](../src/source_while.rs) checks the body until the ranges of values carried between iterations stabilize. On the edge where `i < path.bytesize` holds, the upper bound of the right operand limits `i` even when the length is unknown at compile time. For a conditional update such as `n += 1 if n < 10`, [integer range analysis](../src/integer_limits.rs) applies the guard to each arm before combining the two ranges, even if the branch has already folded into a single expression. A failed external call takes the exceptional edge in that iteration. The [bounded model](../spec/NativeControlContinuation.tla) compares results and event order across two invocations with different loop inputs, conditional assignments and failures.

In `@line += 1 while scan.skip_until(/\n/)`, the scanner keeps its cursor in Wasm. The generated loop advances that cursor on each test. When a loop calls a method or block, a first analysis identifies assignments to captured locals and existing fields of reachable objects. The compiler adds integer, boolean and `nil` locations to the loop parameters and repeats the analysis until the ranges on all backedges stabilize. It materializes supported arrays and hashes of scalar values before the loop so that every iteration updates the same collection. It checks the rest of the object graph on each way back to the header and at each exit. Normal completion, `break`, `return` and exceptions all expose the field values from the selected path. A loop that advances only the scanner needs no extra counter. When a register carries a match position, `nil` or a boolean, the compiler bounds the Integer alternative separately. A match at position zero remains truthy.

For example, `result << scan.scan(pattern)` updates the contents seen through every alias of `result` even though it does not reassign the local variable. For private strings, the analysis tracks successive versions and transfers the selected version to the next iteration or the loop exit.

When a loop appends newly allocated objects, the compiler also infers a [logical description of the elements](../src/arrays/objects/tree.rs). For example, a tree node can hold a value and an array of children. A recursive description covers trees of any depth when the nodes share a class and their reads and writes are compatible. Arrays hold references, so adding a child through the original variable also updates the node seen through the array. Constructors can initialize different fields. An ordinary read of an uninitialized field returns `nil`. This representation requires a single element class.

The analyzer records the possible types of each field. [Reaching definitions](../src/arrays/objects/field_versions.rs) tell the compiler which of those types a particular read can see. For example, in `rows << row` followed by `row.value = [row.value]`, the right-hand side reads a String. The assignment allocates the Array at that point and updates the same row. A later read through an alias sees the Array. An intermediate write can widen the inferred type and trigger a recheck of the loop.

A write through a known reference replaces its previous definition. A possible alias keeps both possibilities. At a branch the scheduler combines the incoming definitions for each shared continuation. In a loop that fills an initially empty array, the compiler distinguishes a fresh row from rows created on previous iterations. It considers the definitions that reach the next iteration separately from those that reach each exit. A `break` before the assignment can therefore expose a String. Unknown writes invalidate the narrowing. No field version number is stored in Wasm.

For a primitive that validates a field and retries the same instruction, the compiler reuses the field read while its definition is unchanged. This lets a regular expression read from a collection pass the encoding check once on that path. A write that might replace the field invalidates the read. A value returned to Ruby still uses a snapshot so a later assignment cannot change an earlier result.

A recursive call receives a reference to the node and the values needed by the callee. The specialization records the keyword names in order and binds their values at each call. When the compiler inlines a nested call, it associates each saved set of fields with its symbolic activation. This keeps the caller's references available even when an iterator suspends the caller. Some methods temporarily replace instance variables while processing a child. The [save and restore check](../src/recursive_methods/saved_fields.rs) verifies that other operations cannot observe the private stack and that every path back to the caller restores the saved fields. Reading the old value before replacing it or exposing the unrestored state to a caller’s `rescue` or `ensure` prevents this optimization. An exception proven to terminate the entire export needs no restoration.

Passing a stored node as an argument and reading it through an instance variable use the same logical field names. A [projected receiver](../src/projection_reads.rs) can also hold a `StringScanner`. The callee borrows its cursor and subject. If the scanner subclass has mutable integer counters, the compiler can place them in shared cells at the loop entry. The enclosing loop and its recursive calls then observe the same position and counts. A bound `Method` retains its receiver, so a call such as `method(:visit).arity` requires proof that the built-in metadata query consumes the temporary immediately.

A Ruby helper such as `Formatter.render(@labels)` can pass the object to `new(labels).render`. [Call analysis](../src/machine.rs) follows the class method and a source-defined `initialize` on a plain instance. Reads through the temporary formatter still refer to the caller’s `@labels`. The analyzer checks the borrowed fields when the caller exits. A partially projected Hash cannot use this route to enumerate unobserved keys.

#### Partial evaluation in specialized functions

When [specialization](../src/recursive_methods.rs) produces a separate Wasm function, partial evaluation can start after argument binding and resume after ordered operations and control transfers. Two specializations can reuse a result for the same interval of Ruby instructions if the facts used by that computation agree. These include integer ranges or finite sets, string encoding, validity and any known literal content. A known string still binds to the current argument object. For a borrowed string, evaluation starts after the callee binds the argument. Reads that could observe a change in bytes or encoding through an alias retain their original order.

For example, the projected fields of `item.child` might omit `@rate`. A read yields `nil` if the projection explicitly records its absence. If the field has yet to be examined, the evaluator leaves the caller unchanged and lets the original instruction [request the field](../src/projection_reads.rs). Each reuse checks read and write permissions separately, including on intermediate objects. Enumerating all fields requires a complete object.

#### Choosing a representation for each use of a partial result

```ruby
n = env["PATH_INFO"].bytesize
count = n > 1 ? -12 : 4
text = count.to_s
[200, {}, [text, "/", text.bytesize.to_s, "/", (n * 3 - 5).to_s]]
```

At the join, the input determines `count`, but the only possible results of `to_s` are `"-12"` and `"4"`. The [string analysis](../src/scalar_objects.rs) can use the same condition to choose 3 or 1 for `text.bytesize`. Both alternatives give `false` for `empty?`. Using the byte count for `length` also requires both alternatives to be ASCII. When encoding compatibility is known, the [WIT response writer](../src/wit_output.rs) can use the selected bytes directly.

A Ruby observer still sees the fresh US-ASCII string returned by `Integer#to_s`. For example, a read after `replace` through an alias of `text` must see the new content. A condition that could change if read again also keeps its original evaluation point.

The value of `n * 3 - 5` varies with the request. For a short [integer expression](../src/scalar_emission.rs) whose intermediate results all fit the supported integer range, [Wasm emission](../src/wasm.rs) can pass an `i64` directly to a comparison or decimal formatter. A bound on expansion limits repeated work on shared expressions. Calculations that exceed the bound or require exception checks keep their ordinary producers.

### Partially evaluating request-local allocations and writes

[Call summaries](../src/memo_summaries/graph.rs) and [block updates](../src/block_reuse/effects/plan.rs) use the [same residual program](../src/residual.rs) for value definitions and field writes. A destination or value can be a known value or a slot in the program. Each application binds slots anew, so temporary object identities stay local to a call. The analyzer rebuilds [movable expressions](../src/expr/residual.rs) in the caller's arena and commits field writes in order.

```ruby
def attach(item)
  @previous = @items
  @items ||= [item]
  @mirror = @items
end
```

The [local effects analysis](../src/block_reuse/effects.rs) derives a graph connecting arguments, field reads, fresh values, writes and the return value. In this example, `@previous` receives the old value. Both `@mirror` and the return value refer to the array that `@items` holds after the call. A later invocation that needs a new array gets its own instance.

The same method can receive two references to one object on one call and two distinct objects on the next.

```ruby
def attach_to(left, right, key, text)
  child = Entry.new(self, text)
  left.item = child
  @index[key] = right.item
  @index[key]
end
```

The [per-call plan](../src/block_reuse/effects/plan.rs) assigns temporary numbers to fresh values and records writes in order. With simple accessors, `right.item` refers to the child if `left` and `right` alias. Otherwise it reads the current field of `right`. A Hash read can likewise use the latest write to the same table and key. Even when the key bytes determine the result, the plan preserves the request-local identity of a string captured at initialization for later uses. Once all checks pass, the analyzer allocates each numbered value once and applies the writes. The child can refer to its parent and several references can designate the same child.

The analyzer caches the steps for each IREP, argument count and previously selected dispatch arm. It considers up to eight forward paths in methods of at most 64 instructions on ordinary instances. It follows `new` when it can verify ordinary allocation and a Ruby initializer. Each outer path has a budget of 256 nodes including nested attempts, with at most eight nested constructors. Small request-local Hashes can use symbols and known ASCII strings with verified key comparison. The plan can reuse [read-only predicates](../src/read_predicates.rs) for branch decisions. If a pending write could affect the test, the analyzer returns to the original instructions before consulting a stale field or table.

The analyzer can [fuse adjacent Array operations](../src/block_reuse/pipeline.rs) when the intermediate arrays are private. In the following example it computes each byte length and updates the sum only for lengths greater than one.

```ruby
items.map(&:bytesize).select { |n| n > 1 }.reduce(0) { |sum, n| sum + n }
```

Ruby normally finishes one stage for all elements before starting the next. To process one element at a time, the analyzer verifies method dispatch and uses [callback analysis](../src/arrays.rs) to check that each call returns normally and leaves caller state unchanged. Possible exceptions, side effects or assignments to captured variables during argument evaluation lead back to the source instructions.

The analyzer [tracks uses of intermediate arrays](../src/block_reuse/pipeline/demand.rs) by following register copies forward and checking liveness computed backwards. For example, a program may map a runtime array, sum the result and read its length. Whether the length is read before or after the sum, the input length suffices because `map` preserves the element count. This reasoning does not apply to `select`. The analyzer can discard an indexed read when it proves that the read is safe and all copies of its result go unused.

Supported stages include `map` / `collect`, `select` / `filter` / `reject`, `reduce` / `inject` with an explicit seed, and `size` / `length`. Whole-method analysis can use the same fusion logic for literal Symbol callbacks. The per-call plan caches the instruction range and operations, then checks the current array contents on each invocation.

Blocks can pass instances of user-defined classes to one another. Here the analyzer constructs a `Part` and traces the read of `@text` in `width` back to the input element. The runtime loop can sum the byte lengths without building an array of parts.

```ruby
class Part
  def initialize(text)
    @text = text
  end

  def width
    @text.bytesize
  end
end

input.split(',').map { |s| Part.new(s) }.map(&:width).reduce(0, :+)
```

After checking that caller state is unchanged, [result handling](../src/arrays/results.rs) transfers the new objects reachable from the return value to the next stage. It preserves shared children, cycles and frozen state. A callback can update an object private to the current element. A write through that object to an existing child visible to the caller prevents fusion. When two branches produce matching graphs, the branch predicate selects the differing scalar fields.

- With known elements, the analyzer processes each element separately. Objects reachable from the final array or accumulator retain their identities for subsequent Ruby code.
- For a runtime-length array, an [object accumulator](../src/block_reuse/pipeline/aggregate.rs) with a stable class and field layout can keep its fields in Wasm locals. For a multi-field accumulator, each field must keep its type across iterations. Supported field types are integers, booleans and strings. Each iteration computes the next values before publishing any of them, so one field can depend on another field’s previous value. Integer reductions require [proven bounds](../src/integer_limits.rs).
- When a block updates and returns the same accumulator, the final values are written back to the seed. When it returns a new object each time, only the first invocation receives the seed. Analysis accounts for closures that can observe this difference. An empty array or a filter that removes every element returns the original seed. A [single private field](../src/block_reuse/pipeline/carry.rs) needs no identity branch when the seed has no observable aliases.

Here the request determines whether the block runs. `result.equal?(seed)` is true for an empty input and false after the first update.

```ruby
class Stats
  attr_reader :bytes, :count

  def initialize(bytes, count)
    @bytes = bytes
    @count = count
  end
end

seed = Stats.new(0, 0)
result = input.split(',').map { |s| Part.new(s) }.reduce(seed) do |total, part|
  Stats.new(total.bytes + part.width, total.count + 1)
end
result.equal?(seed)
```

When `map` produces independent instance graphs with a common layout, [object rows](../src/arrays/objects.rs) keep classes, constants and reference edges in the analyzer. One distinct dynamic field value needs only one array of values. If that value is the input element, a private input array can supply the column as it stood at the time of `map`. Computed columns are normally evaluated during `map`. Multiple columns are stored together per row.

An indexed read reconstructs the graph in the analyzer. All aliases of the array identify the element by its [position](../src/arrays/objects/positions.rs). For two entries, `rows[-1]` and `rows[1]` are the same object. The objects at `rows[0]` and `rows[1]` remain distinct even when their fields are equal. Subsequent maps and reductions account for edits and identity comparisons on previously read elements. For scalar callbacks the analyzer can omit a runtime branch when it proves that the calculation at an observed position is the ordinary calculation for that element.

When an element selected by `each` remains visible after the loop, [runtime references](../src/arrays/objects/live.rs) preserve its identity.

```ruby
posts = rows.map { |row| Post.new(row) }
chosen = nil
posts.each { |post| chosen = post if post.slug == key }
chosen.rename('selected') if chosen
posts.map { |post| post.title }
```

The row address varies at runtime. The analyzer tracks the node within that row, its class, named fields and links, including cycles. Wasm generation resolves each field against the projected row. Equal field values in different rows denote distinct objects. A parent and its child also have distinct identities within a row.

References returned by `break` or a method return, or copied into another array by `map`, follow the same rules. When several positions refer to the same element, a write through any of them changes the original object. Nullable fields have separate storage so that a present object with a nil field remains distinguishable from a missing element.

Each independently assignable field gets its own slot. The compiler reuses existing rows when they already meet this condition. For elements previously read by index it preserves earlier scalar reads and redirects object aliases to the same storage. [Loop analysis](../src/host_each/carry.rs) checks the zero-trip input and the references carried by each exit. Compilation declines incompatible layouts, changes to graph links and assignments outside the represented field types.

```ruby
rows = fields.map { |s| Entry.new(s) }
total = 0
rows.each_index do |i|
  following = rows[i + 1]
  total += rows[i - 1].width + rows[i].width + (following ? following.width : 0)
end
```

Here `each_index` binds the subscript to the Wasm loop counter. At the start, `i - 1` refers to the last element. At the end, `i + 1` returns `nil`.

If a field of the first element changed before the walk, `rows[i]` sees the edit at `i == 0` and `rows[i - 1]` sees it at `i == 1`. With a single element both see the edit at `i == 0`. A conditional in the loop handles the affected iterations without building a new array.

For an edit at position `p` in an array of length `n`, an in-bounds read of `rows[i + d]` refers to that position when `i == p - d` or `i == p - d - n`. For a constant offset `d`, [position analysis](../src/arrays/objects/positions.rs) can turn this test into a comparison with the loop counter. Supported [integer reductions](../src/wasm/index_fold.rs) compute a loop-invariant target once before the walk.

Temporary identities from each iteration can be discarded when the observed elements stay unchanged and only one captured scalar carries updates across iterations. Supported integer reductions keep intermediate results in Wasm integers when their ranges are proven.

When `each_index` updates the current element, the next iteration may read the updated value.

```ruby
widths = fields.map { |s| s.bytesize }
widths.each_index { |i| widths[i] += widths[i - 1] if i > 0 }
widths.last
```

[Scan analysis](../src/arrays/scan.rs) records the values carried between iterations in `Expr::Scan`. Here the next iteration only needs the running sum. If the first iteration reads `i - 1`, its initial value comes from the original last element. For a single element, `i` and `i - 1` refer to the same position, so an earlier write in the same iteration is visible.

The scan result is captured when `each_index` runs. Calling `clear` on an input string afterwards leaves an already computed byte count unchanged.

A block can read several positions. Each read sees the value at that point in the walk.

```ruby
widths = fields.map { |s| s.bytesize }
widths.each_index do |i|
  widths[i] += (widths[i - 3] || 0) - (widths[i + 2] || 0)
end
[widths[0], widths[-2]]
```

A negative subscript adds the length once. An out-of-range read returns `nil`. A normalized position before `i` reads an update, `i` reads the current cell, and a later position reads the input. With two elements at `i == 1`, the index `i - 3` is `-2` and reads the updated first element. With three elements it always refers to the current position. Subscripts that name the same row observe the same object.

[Wasm generation](../src/wasm/scan.rs) starts with the `ScanOutput` values used by subsequent code and follows dependencies between iterations.

- A read of the immediate predecessor can use a local. For older values the scan uses a circular buffer whose capacity is the smaller of the maximum distance and the array length. The example needs at most three entries. A distance with no proven tighter bound can require the entire length.
- Future values come from the input. An integer projection such as `bytesize` can run inside the loop if evaluating it later preserves its value.
- Constant subscripts after the walk need only the values at those positions. If a consumer needs the entire column or a runtime subscript, the output column also supplies the updated prefix.
- A write can feed a later iteration even when only the captured total is returned. Conversely, updates can depend on the captured total even if the caller only uses the array.

When `fields` comes from `text.split(",")` and the scan needs only the byte length of each field, the [splitter](../src/array_runtime.wat) can produce a private column of lengths directly. Each entry stores the byte count plus one. An empty field has value one, leaving zero for an out-of-range subscript (`nil`). This requires a single ASCII separator other than a space and an unboxed integer scan. If another consumer already needs the split strings, the scan shares the ordinary array.

This representation covers private fixed-length integer arrays and rows with a single field whose objects have not already escaped. The block can write the current position and at most one captured integer. The scan requires proven integer bounds and compatible string operations. Rapid growth from adding several past values, appends, reordering and mixed layouts can prevent this lowering.

For an array of mapped integers, the analyzer can recover [the range of each element](../src/integer_limits.rs) through snapshots. A reduction gives the block parameter that range and checks partial totals separately. A change to the array contents ends the search for the original proof.

When a whole method cannot be summarized, the analyzer can apply the same plan to [an interval starting at the current instruction](../src/block_reuse/effects/interval.rs). An interval stays within one handler scope and respects continuation boundaries. An unknown call runs in its original frame. Analysis can resume with the registers and heap visible on return. If a store could raise, as on a frozen receiver, following the original instructions preserves all updates preceding the exception.

```ruby
a.x = 1
result = yield(a)
a.y = a.x + 1
a.z = result
```

If the block returns with `a.x` still known to be the integer 1 and `+` has its built-in meaning, the analyzer can assign 2 to `a.y`. If an alias changed `a.x` to 9, it can assign 10. Neither calculation needs the value of `result`. If the current field value is unknown, the read and addition remain in the runtime program.

Read-only intervals and updates share the same plan and checks. Only registers read before assignment are inputs. If a guard fails, the analyzer can use a verified prefix and return to the source at the next instruction. The plan's node budget splits long straight-line sequences into separate intervals.

For small ordinary arrays the analyzer checks the copy hooks before combining `dup` with a subsequent `shift` or `pop`. Removing an element changes the copy as seen through every alias of that copy. The original array retains all its references.

[Ordered observations and postconditions](../src/hash_read_facts.rs) can supply known values for shared fields and Hash entries. [Write analysis](../src/argument_writes.rs) translates argument positions through calls and discards facts that a write through an alias could invalidate. A nil lookup alone cannot eliminate `delete`. The analyzer needs proof that the key is absent, the table is mutable and neither comparison nor deletion invokes custom code.

A plan can contain several ordered accesses. For example, it can save a field, replace its value, then store the new value in a Hash. The first read keeps the original value. The next read can reuse the value written to the field. Before sharing an array, the analyzer applies prior allocations and writes to a provisional state and binds all aliases to the same array. It publishes the state and the remaining runtime operations together once the guards succeed. The analyzer discards writes and expressions from a rejected path. It tries another method path when a known guard selects a different arm.

For adjacent `dup.freeze` on a string argument during initialization, the analyzer verifies built-in dispatch including copy hooks and retains the copy at the point of freezing. The manifest entry `pure_summaries.local_effects` counts initializers, methods, conditional paths, fresh values, nested instances, accessors, field updates, Hash reads and writes, and calls to `to_str` that preserve string identity. It also records completed intervals (`intervals`), composed tests (`predicates`), fused sums (`reductions`) and omitted deletions (`absent_deletes`). The counters `array_copies` and `array_edits` track array operations. The counters `ordered_hashes` and `ordered_cells` track ordered accesses to shared storage. A Hash read used only by the next branch can still disappear if the successor is known. The manifest also counts plans with multiple runtime operations (`ordered_sequences`), shortened intervals (`prefixes`) and folded integer additions and subtractions (`integer_ops`).

### Object fields needed by delegated calls

Suppose `show(a, b)` calls `render(b.profile, a)` and `render` reads `@name` on its first argument. If `profile` reads `@profile`, then `show` needs `@profile.@name` on its second argument. The [callee analysis](../src/projection_reads/callees.rs) follows Ruby methods forward using the actual receiver classes. It then traces reads back through the argument and field mappings at each call to find the paths needed at the entry.

The compiler decides how far to trace reads separately from where to extract a function. For repeated calls along a single path, it weighs the decisions duplicated by inlining against the cost of calling a function and passing its inputs. A shared entry can still inline its delegates. Mutually exclusive arms and repeated iterations of a loop do not add copies of the same body. When each call copies the same local directly into the same scalar argument slot, the compiler leaves the first call inline so the caller can retain branch outcomes. It estimates savings on the remaining calls. The normal analysis checks whether the value is still the same.

The receiver and positional arguments share a graph of request-local instances that preserves aliases and cycles. If every normal exit returns the same input or one of its children, a path identifies the original object in each caller. The inferred paths are hints. Ordinary analysis checks the actual reads, writes and return values, requesting additional inputs as needed. If a call requires an effect that cannot cross the boundary, such as an unrepresented write through an argument, the compiler can analyze it inline.

### Finding the receiver of a forwarded call

[Selector reachability analysis](../compiler/ruby/chiburu/lib/selector_execution_closure.rb) derives [forwarding candidates](../compiler/ruby/chiburu/lib/typed_call_relations.rb) from the mruby instructions of two methods with the same owner.

1. In an `initialize` method without branches or calls, find instance variables that store a required positional argument unchanged.
2. In `method_missing`, find calls to `send`, `__send__` or `public_send` on one of those variables that pass along the original method name, remaining arguments and block.

For example, `Rack::BodyProxy` stores its first argument in `@body`, the receiver of two `__send__` calls. One handles `to_ary` and calls `close` in an `ensure` clause even if the forwarded call raises. The `to_str` branch calls `super` and contributes no forwarding site.

`typed_call_relation_candidates` records the forwarding sites and the type information available at each allocation site. Missing constructor inputs or unknown writes leave the receiver type unknown. A candidate alone cannot narrow dispatch or bypass the body of `method_missing`.

### When calls can reuse an analyzed function

A method that takes a collection and a string and calls itself directly may receive `nil` on a recursive call. An alias can also change the string’s encoding with `force_encoding`. When runtime encodings are enabled, the analyzer checks one body that accepts either `nil` or a reference to the original String header at both the initial and recursive calls. If this proof succeeds, differences in the encoding known at each call site do not require separate functions.

[Integer field demand](../src/recursive_methods/cell_demands.rs) records which shared instance variables a method reads, which comparisons it folds and which values it may store. Each caller maps these requirements back from the callee’s parameters to the actual cells, even if constant folding removes the call.

For example, a method that starts by setting `@status = 500` can ignore whether the previous value was 201 or 409. A method that only tests `@status >= 400` can share a folded comparison when every candidate gives the same answer. Reading the value itself requires [checking the input range](../src/projection_reads.rs). All possible writes must fit the caller’s domain, including writes on exceptional exits. A recursive call whose proof is still open cannot establish that the old value is unused.

Suppose a field in the caller admits `1, 2, 3` and the last assignment set it to `1`. A body proved for `1, 2` can read that field if its writes also fit the caller’s range. A write through an alias or a branch join can invalidate the known value.

### Partitioning specializations by object graph

A caller may have changed objects since initialization. When an isolated method consults the [snapshot](../src/state/snapshot.rs), the analyzer records which objects it was allowed to read. The record includes reads on either branch and in callees, even if the result becomes a constant. For example, after changing a second counter, the caller can reuse a method that reads only the first counter. Changing the first counter requires a fresh proof. If a recursive call still has an incomplete read set, the caller keeps the full exclusion check.

[Input set analysis](../src/recursive_methods/input_sets.rs) records the receiver and arguments of each call together, including calls that reused a body. [Graph normalization](../src/projection_reads/inputs.rs) uses the paths the method reads or writes and the indices assigned to objects within that call. For example, `f(a, a)` and `f(a, b)` have different graphs when `a` and `b` are distinct, even with equal field values. Cycles, classes, frozen state, missing fields and explicit `nil` are also significant.

For a fixed graph structure and call context, each row holds the values that can vary together. When grouping observed rows, the analyzer turns differing read-only integers and booleans into parameters. More than six read-only integers can use a bounded interval. Strings with different encodings can share a body when the runtime can read the encoding. Existing shared cells retain their contracts.

Consider `return left.child.value if key == "first"`. The key selects a branch and the field supplies the result. [Input use analysis](../src/recursive_methods/input_sets/outputs.rs) tracks which arguments and fields reach each register, taking the union at joins. If no field feeds a decision and all varying fields are read-only integers in the signed 32-bit range, the first analysis can already use parameters covering that range. For string arguments used only for equality, each comparison can use the actual string's runtime encoding.

This shortcut covers a subset of fixed-arity methods without loops or handlers. Values outside the range and writable cells go through ordinary input set analysis. Cycles, aliases, active exceptions and exit targets still participate in matching. When the first pass shares the body, partitioning it needs no separate pass from the entry point.

Widening early can hide a constant even when every caller passes the same value. [Wasm generation](../src/native_specialization.rs) checks calls to the projected body from the entry point, other functions and iterations. Integers that agree at every site can simplify additions and subtractions in a return value, subject to the tagged integer range. The calls retain their effects and exceptional exits.

Suppose a method tests `@status >= 400` and assigns `500` on another path. With initial values of `409` and `411`, the test is true both before and after the write. For fresh cells, the analyzer can check both calls with the candidate set `409, 411, 500`. An initial value of `201` stays in a separate group because the test can give either result. Each object keeps its own value and storage.

The [partition search](../src/recursive_methods/input_sets/minimum.rs) separates rows by the outcomes of observed cell comparisons. Within each such set, it finds the fewest groups that keep every cell within six candidate integers. The search starts at the largest lower bound across columns and tries assigning whole rows with increasing group counts. Identical input sets and tests give the same search order. The solver skips sets exceeding 64 rows or exhausting its search budget.

Minimality applies to the observed input set under the fixed graph structure, call context, comparison tests and available representations. The analyzer verifies calls, returns, writes and exceptions against the proposed body. The number of specializations in other methods and final Wasm size are outside this objective.

Arrays and hashes retain their proven boundary types and sharing relationships without recursively expanding their contents. Integer and String positional arguments participate in the row when [callee preflight](../src/projection_reads/callees.rs) selects object inputs. Other boundaries keep the positional argument kinds fixed.

[Pass scheduling](../src/application.rs) tries the proposed partitions on the next pass. Even a completed entry can get one more analysis when a proposal could reduce the observed body count. This can share a pass with heap encoding refinement. The compiler accepts this extra analysis only when dependencies close, the application has fewer native bodies, and the new pass visits no more instructions than the completed pass. Cumulative analysis work includes both passes.

The manifest lists the record, observed row count and proposed group count for each plan in `native_admission.graph_partitions`. Count the bodies in `native_recursive_functions` to measure actual specialization. When present, `graph_partition_replay` reports instruction visits before and after an accepted replay.

### Exception types and per-call results

For an exception passed directly, the analyzer [groups previously observed inputs](../src/recursive_methods/partitions.rs) whose effect-free exits return the same constant. For example, a handler lookup may return `false` for several exception classes. When another analysis pass is needed, it checks the body again over the combined inputs. If only tests of the exception selector remain and every path returns the same constant, the caller can use that result while preserving argument evaluation and required writes.

When the caller passes a private `[error]` array, a body can also handle inputs with different return types. For example, `error.is_a?(RangeError) ? error.message : false` returns only a string at a call known to pass a `RangeError`. The [return analysis](../src/recursive_methods/partitions.rs) works backward from normal exits to find which results each input can reach. It narrows the alternatives only at tests of the relevant exception selector and keeps both edges for unknown tests. The caller uses the types for the alternatives it passes, falling back to the full return type when the mapping is unknown.

Suppose `dispatch(error)` calls `handle([error])` and both methods only use `error.message`. Calls with different classes of `error.cause` can share one function for each method. For a single exception argument, passed directly or in a private one-element array, [src/native_arguments.rs](../src/native_arguments.rs) keeps only the presence of a cause in the parameter type. A nil cause stays distinct because re-raising can set it.

If the method raises a new exception wrapping the original, the caller substitutes the original cause type into its copy of the result summary. The runtime uses the existing exception pointer. When the body reads the cause or needs its type to prove a write safe, the analyzer retries with the concrete type.

Consider a method that stores its exception argument directly with `env['app.error'] = error`. If the entry calls it and the method does not need the old value, the [analyzer](../src/recursive_methods.rs) can treat the cell as a destination and share the function across calls with different previous exception types. The caller passes a tag identifying the concrete type including its cause chain. The function stores that tag alongside the original exception pointer. The manifest lists the keys under `forwarded_exception_stores`.

The caller keeps both the previous type and the argument type as possibilities for conditional writes and exceptional exits. When [every normal return establishes the same write](../src/binding_postconditions.rs), subsequent reads on the normal path can use the argument type alone. Reading the old value requires a concrete proof. If sharing fails and the only missing information is extra exception tags for already tagged cells, the analyzer inlines that call locally.

### Simplifying calls from Ruby method definitions

For `points >= 1 && points < 3`, [src/read_predicates.rs](../src/read_predicates.rs) resolves `points` for each receiver class and records the field and comparison expression. Each call reads the field from the current state. If all possible integers agree on the result of the whole expression, the analyzer can fold it. A subclass that overrides `points` to count reads takes the ordinary method path.

For Rack middleware and Sinatra filters, the analyzer inspects the Ruby method body and the values known on the current path. If it cannot establish the conditions below, it follows the instructions normally. Tests for [method analysis](../validation/static_core_checks.rb) and [Array and Hash operations](../validation/static_core_profile_checks.rb) reproduce these patterns in small Ruby classes and compare the results with CRuby.

| Ruby operation | What the analyzer checks | What it can skip or share |
| --- | --- | --- |
| [`each` in a recursive walk through superclasses](../src/empty_iteration.rs) | Every array visited is empty and the walk has no other effects | Skip the block and preserve the original array as the return value of `each` |
| [`condition && predicate(*tuple)`](../src/guarded_call.rs) | The arguments can be expanded and the predicate returns a Boolean without side effects | Share the continuation of the short-circuit path and the path where the predicate returns false |
| [String computation followed by `entries[key] = text`](../src/assignment_prefix.rs) | The string can be computed independently of the receiver's state | Extract the computation into a shared function and run `entries` and `[]=` at the original call site |
| [A Hash accessor normalizing keys before `super`](../src/hash_delegate_prefix.rs) | The initialized table contains the key, Ruby selects its value, and the superclass operation and arguments are known | Fold the conversion. Follow the original code on a miss or a falsey result |
| [Conditional `items[i] = []`](../src/block_reuse/conditional_array.rs) | The local array index is known, intervening calls have no effects, and temporary registers are dead at the join | Share the continuation by selecting the original reference or a fresh empty array |
| [A method creating and editing a string](../src/recursive_methods.rs) | Every exit leaves the input string unchanged and each return gives a private string or `nil` | Share one conversion function across callers |
| [A method returning an array](../src/recursive_methods.rs) | All paths returning an array have the same known storage layout | Read the elements of a `split` result directly. For a shared mutable array, follow its header to the current elements |
| [`consume(*fields(text), suffix)`](../src/machine.rs) | The caller needs the individual elements to build its arguments | Keep the producer inline when sharing its result would hide those elements. An immediate send with a standalone splat can use the shared array directly |
| [A request reader calling `parse(input)`](../src/recursive_methods.rs) | The receiver holds only the request environment and `nil`. Analysis checks which fields the calls use and which effects can cross the function boundary | Share the composition across callers and pass the current inputs on each call |
| [A handler accessing a Hash subclass through another object](../src/instance_projection.rs) | Sharing the handler would force a local Hash subclass without its own runtime representation into a general table | Keep the call inline so later lookups and iteration can use the known entries |
| [A block accumulating repeated keys in a Hash](../src/host_each.rs) | The Hash starts empty. Every write stores a string, `nil` or a fresh array of those values. Every append preserves that element type. | A non-array read from the same Hash can supply a scalar when the next occurrence creates an array. The [heap shape](../src/heap_regions.rs) also lets a later `join` consume the array. |

In [methods that check several arguments](../src/call_prefix/guards.rs), some branches are decidable before the string contents are known. For example, a [regular expression search](../compiler/ruby/chiburu/lib/core/parity/regexp.rb) starting at position 0 is in bounds even for an empty string, and `string[0, 0].bytesize` is 0. The analyzer replaces each string argument with a distinct unknown string and follows the path using its usual instruction semantics.

Within one analysis pass, another call to the same method body with the same argument types and scalar values can restore the registers from the current arguments and proven constants. Omitted arguments have their own entries. Writes and host calls run at their original sites. Branches that depend on string contents and changes to methods or constants fall back to ordinary analysis.

[src/runtime_classes.rs](../src/runtime_classes.rs) assigns two runtime tags to direct subclasses of Hash. For classes delegating key operations to `super`, it prefers a class using the same conversion for reads and writes. For nested hashes, it considers classes whose own methods only return `self` without arguments. Each tag requires a unique candidate. The analyzer checks the contents on allocation and writes, and resolves calls using the actual Ruby definitions.

For a value read from a form or JSON, [call analysis](../src/machine.rs) first looks for an operation shared by the possible receiver types. For example, `empty?` can read the length of a string, array or hash at the same offset. When behavior differs, the compiler emits a [runtime tag test](../src/runtime_hashes.rs) and resolves the method on each branch using the already evaluated receiver and arguments. For `value["name"]`, a hash performs a key lookup and a string searches for a substring. With the standard conversions, an array raises `TypeError` for a string index, following the caller’s `rescue` and `ensure` paths. Compilation fails if any reachable branch lacks an implementation.

Rack header access and HEAD responses use these same rules. For methods that read the request environment, the analyzer follows delegated calls to discover the keys actually read. HTTP input and output, [query](../src/rack_query.rs) decoding and [multipart](../src/rack_multipart.rs) decoding have separate contracts.

### Loops that consume strings

`Rack::Utils.forwarded_values` reads names and values from the HTTP `Forwarded` header. Rack's Ruby code defines the allowed names, quoting rules and limits on parameters and escapes. [Loop analysis](../src/text_loop.rs) reads the method body selected by ordinary dispatch, joins register types across iterations and translates branches, nested loops and early returns into [structured Wasm](../src/wasm/text_loop.rs).

This lowering handles methods taking one String or `nil` and mutating only locally created strings, arrays and hashes. A method can return an array of strings, a hash or `nil`. For a hash, the caller must use the result only in an [immediate lookup](../src/hash_keys.rs) such as `&.[](:host)` with a known Symbol. Unsupported operations or control flow leave the method to ordinary analysis.

[Scalar replacement](../src/wasm/text_loop/spans.rs) tracks which registers refer to the same string and which registers later instructions read. Where safe, it represents strings by [byte ranges and encodings](strings.md#character-and-byte-positions) and stores the values in `(groups[key] ||= []) << value` as a list of ranges per key. It retains objects when identity matters, for example when code mutates a string after inserting it into an array.

For example, `forwarded_values(header)&.[](:host)` returns `nil` for `host=a;bad=x` because Rack rejects the unknown name `bad`. The loop keeps scanning after the first `host`. Within a RubyState the generated code compares input encodings and bytes before reusing a private result. For request fields whose contents cannot change, a reference comparison replaces the byte comparison. Each successful lookup returns a fresh array and strings.

### Object identity and field storage

The analyzer tracks which references denote the same Ruby object and the values held in its fields. Once the call graph is known, [storage selection](../src/wasm/field_storage.rs) connects each actual argument to its formal parameter. It collects the observations required across the whole connected component, including recursive calls and nested blocks.

- A compiler-owned cell represents a variable shared by several methods. If all callers refer to one cell created once per request, Wasm can hold its fields directly. Two instances using the same method or a fresh allocation on each loop iteration need distinct addresses. Both representations can omit unread fields among the value, presence flag and exception tag.
- A Hash observed only through `[]` with known string keys can use one fixed slot per required key. The [host reply decoder](../src/wasm_host.rs) uses the same layout. For example, when a loop over D1 rows reads only `row["title"]`, the decoder validates every column in order and stores just the title. A missing column reads as `nil`.
- Operations such as `key?`, enumeration, mutation and passing a Hash to an external consumer require the ordinary representation throughout the component. An unknown argument source also rules out a change of layout.

#### Objects built in loops

Consider a loop that appends nodes to `parent.children`. Another loop may append the parent to a tree before or after the first loop runs. [The analyzer](../src/arrays/objects/tree.rs) checks the class, named fields, possible values, encodings and collection writes at each publication. If a new edge widens a field, the producing loops recheck earlier reads. Sharing the same class does not imply that every object has the same field types.

For example, `rows.first.note = "!"` after a loop can introduce `@note` on an object already in the array. A read before this assignment must still return `nil`. The analysis carries the field requirement back to the constructor, checking the nearest enclosing loop that covers the producers and the write. If there is no such loop, [the entry analysis](../src/application.rs) restarts with the wider contract. Only source locations and logical field information cross the pass boundary.

A subsequent `each` can use the [producer’s exit facts](../src/arrays/objects/field_versions.rs) for its current argument if each position received a distinct fresh object and earlier visits cannot modify unvisited objects. This lets the block read a completed payload and then clear it. A repeated reference or a possible write through another alias invalidates this reasoning. For example, `left.concat(right)` copies references. Changing a row through `right` is visible through `left`, while popping it from `right` leaves the length of `left` unchanged. The [array operation](../src/runtime_hashes.rs) checks the element contracts and drops the proof of distinct rows.

For arrays stored in fields, the analyzer tracks [array identity and the element types on each path](../src/array_contents.rs) separately.

```ruby
list = parent.children
parent.children.map! { |child| [child, child] }
list.flatten!
```

When both reads refer to the same array, `list` sees the replacements made by `map!`. [Loop analysis](../src/host_each/in_place.rs) takes the next block argument from the unvisited suffix. After normal completion every element is an array. A `break` or exception leaves a prefix of arrays followed by the original elements from the current position onward. In either case, `flatten!` restores the child element type. Assigning `parent.children = []` redirects subsequent field reads while `list` keeps its original reference. The history of element types exists only during analysis.

When a node holds a nested hash, the same key can refer to different arrays on different paths. [The heap analysis](../src/heap_regions.rs) takes the union of readable element types and the intersection of permitted writes. For example, a lookup may yield an array of integers or an array of strings. Both support a length query. Appending an integer requires proof that the reference points to an array that can hold integers.

For example, after a guard on `parent.children.first.kind == :text`, the analyzer matches the array reference and index when it sees `parent.children.first.value`. A possible write to the array through any alias invalidates that observation.

A recursive method can receive both an element loaded from an array and a temporary object awaiting insertion. Suppose it reads `node.options[:start]` on the temporary object. The analyzer records the [argument position and field path](../src/projection_reads.rs). On replay it follows that path on the actual argument. The two calls can use different object identities and storage locations.

The residual program names each instance variable by class and name. [Wasm storage selection](../src/wasm/instance_storage.rs) assigns offsets when emission starts. Constructors and methods for the same class agree on the offsets of all read fields. A field with no reads can lose its storage while evaluation of its initializer and later writes stays ordered. Each allocation keeps its own identity even when no fields need storage. For an object backed by an existing `map` projection, the emitter resolves each field against the corresponding member of the projected graph.

```mermaid
flowchart TD
  A["Initial values at each allocation site"] --> B["Track types and definitions by field name"]
  B --> C["Check loop backedges, exits and callees"]
  C -->|"New field or type"| B
  C -->|"Read and write conditions hold"| D["Residual operations on named fields"]
  D --> E["Assign slots by class during Wasm emission"]
  E --> F["Store fields that have readers"]
  E --> G["Keep evaluation of writes to unread fields"]
```

Under `emission_facts.instance_storage`, `reserved_slots` counts the slots reserved across allocation sites and `omitted_fields` counts initializers whose stores were omitted. A site inside a loop contributes once, regardless of its execution count. The plan includes reads from retained expressions even when later passes can eliminate them. An unused slot may also remain between two live fields to keep their offsets consistent across constructors.

### Encodings of strings on the heap

[src/heap_strings.rs](../src/heap_strings.rs) tracks the possible encodings of strings stored in shared arrays, hashes, function arguments and return values. If these facts narrow the possible encodings at a read, `heap_encoding_replay` can analyze the entry once more after convergence. The compiler accepts the result only if no unresolved dependencies remain and the observed encodings stay within the inferred bounds.

## Reusing analysis results across specializations

Two specializations may both read `left.child.value` before handling different exceptions. [Source intervals](../src/block_reuse/effects/interval.rs) share the operations for the read. Their inputs are entry registers or the results of earlier operations in the interval. Each application resolves the methods on the current objects and reads the current fields. For comparison to a string literal, the analyzer checks the built-in `String#==` and creates the literal at that use.

An interval can include writes when the analyzer can preserve the order of reads and writes. The plan's node budget splits long intervals. Branches, unknown calls, changes in handler coverage and analysis boundaries end an interval. Each activation keeps its own rescue, ensure and block exit targets.

When the initialization snapshot and IREP map are unchanged, [src/admission.rs](../src/admission.rs) shares the results of comparing method bodies against the reference implementations of built-in operations. It records dependencies on child IREPs and fixed call targets. Each path checks those dependencies before using the operation.

In `factory.build(text).label`, the intermediate object can have a different class on each path. The analyzer follows Ruby dispatch for each call, just as it does when a local variable holds the intermediate value. For a setter, [src/instance_projection.rs](../src/instance_projection.rs) uses the fields actually read and written while analyzing the method body. Before sharing a specialized body, it checks which receiver fields are needed as inputs, which field is updated, and what the method returns.

For `@part = nil` followed by `@part = s if s && s.size > 0`, [src/local_join.rs](../src/local_join.rs) can join paths that differ only in the values of existing fields. A conditional expression selects the original string or `nil`. If the assignment also supplies the result, both uses share that value. Creating a field on just one path prevents this join because `instance_variable_defined?` could distinguish the two paths.

### When to resume a path

The [scheduler](../src/symbolic/scheduler.rs) gives each pending join a queue. In a group of paths returning to the same caller, a split can put its new arms behind siblings that are already waiting. When the queue grows, it drains a subtree first. An inner group releases its results to the enclosing group when its producers finish, including those that raise or return elsewhere. The scheduler changes the order of analysis. Each execution still observes Ruby effects in program order.

```ruby
accepted = permitted?(input)
record_attempt
return unless accepted
serve
```

Several branches of `permitted?` might return `true`. If inline analysis cannot join them inside that method, it can collect the returns in the caller. Before delaying a use beyond an immediate test, the [control-flow analysis](../src/block_flow.rs) checks that at least two arms can return normally without a common meeting in the callee. It follows copies of the result to a common first use on normal paths. It stops looking across loops, changes of exception region or paths that bypass that use. A dead result permits a meeting immediately after the call. For an ordinary value use such as addition, the scheduler collects paths that already stop there. It leaves an operation that combines several instructions intact. In separately analyzed functions the analyzer keeps paths separate if the caller reuses a dynamic argument whose type or encoding the guard may have refined.

In this example each path still runs `record_attempt`. If its effects and the other live values are indistinguishable on all successful paths, the analyzer only needs to process `serve` once. A full return buffer can combine equivalent states before later paths arrive. Incompatible states can continue separately. Exceptions follow the original `rescue` and `ensure` paths. A waiting handler tracks the oldest pending sibling that can reach it. Work issued since that sibling must finish before the handler resumes, even if the order of the queue changes.

An [outlined loop](../src/source_while.rs) stops analysis at the edges that return to the next iteration. Their values determine the next input. Consider `break if blank && scanner.check(pattern)`. One path may already know the condition is false while another still needs the test. Neither continuing path will reach a meeting outside the loop during this iteration. The [scheduler](../src/effect_join.rs) can collect them at the false successor inside the iteration and handle the exit separately.

Consider a parser that starts with `previous = nil`, assigns `previous = Item.new(text)` for a new item and appends to `previous.value` for a continuation line. The new-item path never reads the old value. The [loop scheduler](../src/source_while/frontier.rs) works backwards from the latches to find such assignments, then tracks the incoming definitions forward. It parks paths at their first read of an incoming value or at an exit that can export it. Once the new-item path reaches the latch, the scheduler combines its result with the initial value and supplies the type and field facts to the waiting paths. Runtime effects stay in program order.

A block can read a local that the loop replaces on every iteration. For example, `row = Row.new` may precede `parts.each { |part| row.add(part) }`. [Register liveness](../src/frame_liveness.rs) can omit the previous `row` from the loop inputs when every path replaces it before any read or block creation. The check includes the zero-trip exit. A closure outside the loop, an assignment from a child block or an exception handler can keep the old value live. The loop still checks that a captured cell cannot escape the iteration.

All backedges, including those on resumed paths, must confirm the inferred types, integer bounds and field facts. A wider result or a change of storage representation requires another analysis of the body. If an original and an overwritten definition meet at the same point, or a handler intervenes, the scheduler uses ordinary whole-body iteration.

The scheduler can defer the first read of an incoming `nil`, Boolean or integer when no captured variable can expose it earlier. For objects added to an initially empty Array, [field definitions](../src/arrays/objects/field_versions.rs) distinguish a store to the new object from a possible write through an alias. A later read of the same field may return the same mutable Array. For example, after `item.parts << +""`, the String needs its own writable header if `item.parts.last << text` can modify it.

An iterator can expose a missing input when a block writes to a projected Hash such as `@options`. The [scheduler](../src/symbolic/scheduler/stores.rs) stops the path at the unsupported store. The innermost queue groups writes to Symbol keys on the same Hash in the same activation. Even a single request goes straight through enclosing queues without waiting for unrelated paths. The [caller that owns the Hash](../src/projection_reads/symbol_cells.rs) widens the inputs and retries the analysis.

A recursive call may need to know how an empty collection will be filled. During store discovery, the [scheduler](../src/symbolic/scheduler.rs) can follow a guard’s literal return before exploring a reflective call. If the call requests storage, the next attempt can try that arm first at the same call site when the first argument is the same Symbol. The hint lasts for one loop analysis. It only changes the order of pending work. Both branches still have to pass the checks.

Suppose a previous iteration created `row`. After `info = row.properties[:info] ||= {}`, another block might run `(info[:items] ||= []) << text`. The [object layout analysis](../src/arrays/objects/tree.rs) remembers the field and key that supplied the dictionary on both the read and allocation paths. It can then ask the producer to try a layout that holds arrays under Symbol keys and strings under String keys. The analyzer checks every store against that layout on replay.

The [analysis limits](../src/analysis_limits.rs) count the instructions expanded directly in a loop body separately from work in loops with their own queues. The body limit is 16,384 visits. The total also includes nested loop analyses and discarded attempts. A suspended path resumes in the same graph, so its prefix is counted once.

For a destructuring assignment such as `item, width = read_item` inside a loop, the scheduler can collect normal returns at the call and try again as the caller extracts the elements. Objects allocated on separate arms can stay virtual if the live states agree on class, fields, frozen state and alias relationships. Only the differing field values need inputs on those edges. For objects already stored in memory, [passing a reference with a checked layout](../src/value_join.rs) preserves identity.

A block return can require a runtime test. In `text.sub!(pattern) { ... }`, the block can freeze `text`. If its frozen state is unknown, the [substitution continuation](../src/regexp.rs) requests a branch at the [return instruction](../src/machine.rs) while the block frame still holds the operands. Each path resumes in the caller, which commits the replacement or raises `FrozenError`.

A call used directly as a condition can determine the result on each path inside the callee. For example, consider `record_failure unless permitted?(input)` followed by `serve`. The caller might never fork. When [scheduling the call](../src/effect_join.rs), the analyzer can already look for a common successor after the guarded work. Only failing paths execute `record_failure`. Paths reaching `serve` can share its analysis if the join preserves observable differences such as input positions and writes.

When a callee handles exceptions, the scheduler can collect normal returns immediately before the test. In `read(input) || {}`, several rescued failures may return `nil`. If they leave equivalent state, the analyzer can share the fallback starting at the allocation of the empty Hash. Exceptions that propagate to the caller follow their own paths.

A continuation that uses a Hash can sometimes accept both a runtime Hash and a fresh empty Hash from another path. The analyzer checks that the empty Hash has no aliases, custom default or frozen state and materializes it only on that incoming edge. Subsequent writes and deletions affect the Hash supplied by the path taken.

A required request field may be overwritten on just one path. If the field remains present and each edge can pass a stored String reference, the continuation receives the current binding. Other references to the original input remain intact. Deletion can change key presence and keeps the paths separate.

Several paths can reach a single return instruction with different results. For example, a method may build a string, conditionally append a suffix and return the local variable. The [return analysis](../src/return_region.rs) can pass each result to a shared continuation when it proves that the caller's state is preserved and each string is private to the call.

A method can return a string and store another in an instance variable. Appending to the result must still change the field if they refer to the same string. Columns that always carry the same value share one output. To export several remaining strings independently, the analyzer must prove that each normal exit supplies distinct strings created during this call. If only some paths share a string, the compiler keeps the original operations in the caller.

### Which differences between inputs matter?

Think of the inputs arriving at the same instruction as rows, with one column for each register. Each row keeps its heap, call stack, exception state and incoming edge in the generated code. The [continuation's demands](../src/continuation_demand/observations.rs) determine which distinctions a column must preserve.

```ruby
def pick(flag)
  return false if flag
  nil
end

if pick(flag)
  serve
end
```

Here the only consumer of the result is `if`. Both values are false in a condition, so the analysis can use the same result for that test. A caller using `pick(flag)&.to_s` must distinguish `nil` from `false`. Storing the value in a returned array requires the value itself. The analysis combines requirements from copies and branch successors and follows ordinary returns into the caller. Captured registers and unknown uses retain the exact value.

For a [sequence ending in a return](../src/block_reuse/exits.rs), the analyzer follows copies and constant assignments backwards from the result. For example, the inputs to `return [status, headers, body]` can share a description of which three registers to read. Each row supplies its own elements and gets a fresh array. A known test advances just that row while an unresolved test stays at the original branch. Calls, writes, protected regions and pending joins return control to the ordinary analyzer.

If an arm returns directly to a waiting caller, the branch transfer can deliver its value to that join. A method that simply forwards the result needs no intermediate register spill. If a forwarding method also has a pending join, the transfer stops at the innermost one. Siblings still need the original call stack to identify potential producers, so the scheduler keeps it intact until the input’s turn to run.

Sharing this analysis can still produce separate Wasm paths. Before comparing candidates for a join, the analyzer gives a column a common value only when the continuation observes the same result on every input. The join must still verify reachable state and control. A failed proof leaves the original inputs intact.

Suppose only one branch copies and freezes a string. The freeze can affect the continuation only if the copy is still reachable. For copies created after the split, the analyzer checks registers, aliases, exception contexts and the reachable heap before discarding the freeze record from a join candidate.

When return values or instance variables differ, the analyzer can [pass values on incoming edges](../src/value_join.rs) while preserving the object graph. If one branch sets `@count` to 3 and the other sets it to 5, a shared continuation still reads the value from the selected branch. At a [handler entry](../src/handler_flow.rs), immediate and already computed scalar values can travel with the exception from the same edge. The analyzer discards tentative assignments if the checks on exception identity, cause, protected intervals or other state fail.

### Joins across call sites

The [decision queue](../src/symbolic/scheduler/decisions.rs) can also wait before expanding a conditional in a method reached from distinct sends. Consider a test of `ok` inside `decide`.

```ruby
answer = if cached
  decide(ok, default: fallback)
else
  record_miss
  decide(ok, default: fallback)
end
```

The first path can pause before creating either arm of the test. The scheduler gives a caller that could supply another input a chance to run first. An input can carry inner joins that have received no arrivals. When the queue fills, further paths proceed independently.

The instruction identifies candidates. The analyzer first compares stacks of equal depth with matching frames and result destinations. If the predicate, return points, live values, reachable objects and exception state agree, it expands the branch once. `record_miss` stays on its original path. If later code can observe its writes, the stores are distinct.

When the predicate or a local differs, the analyzer checks whether the differences can become [continuation arguments](../src/symbolic/scheduler/decisions/parameters.rs).

```ruby
if cached
  n = 1
  answer = decide(left, fallback: 30)
else
  n = 2
  answer = decide(right, fallback: 40)
end
render(answer, n)
```

Suppose `decide` simply tests its first argument and returns a value. The two paths can pass `(left, 30, 1)` and `(right, 40, 2)` respectively and share one analysis from the test onward. When a predicate and an argument hold the same value on each incoming path, they use one slot. Each edge binds the values before entering the branch. This avoids repeating a lookup on a mutable object after the join.

The return points, reachable state and exception handling must still agree after extracting the arguments. The remaining instructions must return normally to the same code without observing any difference in call sites. A wrapper that just returns the result can drop out of the comparison if no surviving reference can reach its frame. Paths that fail these checks proceed independently.

In the `CHIBURU_NATIVE_ANALYSIS_PROFILE` report, `passes[].scheduler` records the largest ready queue in a group (`peak_ready_per_group`), splits queued behind siblings (`sibling_batches`) and group releases with several arrivals (`reductions`). Compare `inputs` and `outputs` at those releases to see how many paths continue separately.

`exit_inputs` counts individual rows advanced through returns and known guards. `exit_groups` counts the groups processed together. `exit_reuses` counts inputs using a previously derived return projection. `common_exits` counts branches whose two returns can use a single result. `observed_columns` counts columns normalized in candidate joins, including candidates that subsequently fail a state check. `side_exits` counts returns delivered directly from a branch to a waiting caller. `forwarded_returns` counts intermediate frames bypassed on return.

`retired_frozen_copies` counts freeze records removed from ordinary join candidates, including unsuccessful attempts. In `continuation_boundary_diagnostics.counts`, `Joined:joined_return_values` counts successful joins with incoming values at a return site. `Joined:joined_handler_inputs` counts successful joins passing values alongside an exception.

For groups costing at least 8,192 instruction visits, `passes[].restart_native_groups` reports attempts to restore a body from the previous pass. `relinked` reports reuse after matching identifiers and the visits saved. `different specialization` counts mismatches of input contracts. Another candidate may still match.

`parameterized` counts successful joins through argument extraction, `parameters` counts the slots bound and `forwarded_frames` counts forwarding frames removed. A join can need zero slots when aligning stack depths is enough.

For decisions collected before a split, compare `wave_inputs` with the number of representatives in `wave_outputs`. `shared_activations` counts inputs shared across distinct invocations and `shared_call_sites` counts those shared across different instruction positions in the stack. The `different_test`, `different_control`, `different_registers` and `different_state` counters classify failed comparisons. Of the predicate mismatches, `different_test_definition` counts comparisons of dynamic tests whose expression definitions, including their operands, differ. Identical definitions can still refer to independent inputs. One input can be compared with several representatives.

### Measuring sensitivity to traversal order and available parallelism

Set `CHIBURU_ANALYSIS_ORDER` to vary how the analyzer chooses ready paths. The default `adaptive` uses breadth first within groups returning to one caller. `breadth` also favors waiting siblings at other splits. `depth` follows new paths first. `reverse` reverses sibling order and `random:42` shuffles siblings using the given seed. All orders respect joins and handler readiness. Even breadth first drains a subtree when a batch would take the queue past 16 entries. Compare responses to the same requests across orders since specialization counts and emitted code can vary.

[`passes[].work_span`](../src/symbolic/scheduler/span.rs) estimates time in symbolic instruction visits. A segment can start once its producer finishes. Resuming a join, handler or deferred decision waits for all segments processed so far. The model counts function analysis outside the entry queue as serial work (`serial_native`).

- `work` counts all visits. `span` measures the longest dependency path with unlimited workers. Sum each quantity over the passes before taking the ratio.
- `two_lanes` and `four_lanes` assign each segment in dispatch order to the earliest available worker. `under_64` counts the `segments` costing fewer than 64 visits.

For example, 120 units of work and 100 units on four workers predict a 1.2× speedup in this model. Visit costs vary and the model omits shared state conflicts, synchronization and copying. Measure actual build times separately.

### Partitioning paths by what the continuation observes

```ruby
if flag
  @item = left
else
  @item = right
end
@item = nil
finish
```

[src/effect_join.rs](../src/effect_join.rs) collects paths at the same resume point in one activation. Each path retains its own host calls and writes. The analyzer decides how many versions of the remaining Ruby code it needs. If the next branch already has a known outcome, it first groups paths by destination.

Consider an expensive operation after `return if a && b`. When `a` is false, Ruby skips `b`. The analyzer holds that path at the start of the operation, where it can meet the path that evaluated `b` and found it false. A path that found `b` true still returns to the caller.

1. [Backward register liveness](../src/frame_liveness.rs) includes reads by closures and exception handlers. In this example, every path overwrites `@item` before observing its previous value. An ordinary mutable instance can therefore discard the difference. An intervening read or call, a potentially frozen receiver or a shared cell requires keeping the original binding.
2. The analyzer intersects observations of arrays and hashes and follows the [references needed at resumption](../src/handler_flow.rs) through the [object graph](../src/state.rs). It preserves identities present on entry, callers, aliases, pending exceptions and transfer targets. A restored closure frame or snapshot string can be omitted when its initial state is intact and no reference survives. The string check covers bytes, encoding, frozen status, mutation and retention by callees.
3. Paths with equal observable states share one analysis of the suffix. [Edge assignments](../src/value_join.rs) can pass evaluated integers and runtime references to a common continuation. Paths stay separate when these assignments cannot preserve a distinction the continuation needs.

The [scheduler](../src/symbolic/scheduler.rs) caches [direct references](../src/reference_scan.rs) for each version of an object across joins. If one path changes only `child.value` in `parent.child.value`, both paths can reuse the edge from `parent` to `child`. Each path still looks up `child` in its own heap. Within a path, the join can reuse the reachability check for restored objects when the extra references used by the check and the aliases it removes cannot change which objects are reachable.

For example, consider two calls that can each return a different String.

```ruby
title = row["title"].to_s
body = row["body"].to_s
render(title, body)
```

If each column contains a String or `nil`, `String#to_s` returns the original String and `nil.to_s` returns a frozen empty String. Both results have runtime references. Joining after the first call lets the analyzer process the second column once. It can then analyze `render` once for all combinations of the two columns.

Paths through different methods or blocks can supply references to registers or existing fields of the same instance on return to a common caller. If two variables alias a String on only one path, the original references preserve `equal?`, frozen status and the visibility of mutations. The analyzer marks mutable source Strings as shared so a write through either the original variable or the result updates the same object. Arrays and hashes also require tracked heap regions. Repeating a mutable hash lookup or allocating another String cannot supply the original reference.

A field that holds a joined String can pass its encoding to a [specialized method](../src/recursive_methods.rs) at runtime. A calculation such as `text.bytesize` observes the bytes at the time of the call. If a later write can change them, the analyzer [saves the result](../src/predicate_values.rs) at that point. When [block fusion](../src/block_reuse/pipeline.rs) combines several operations into one expression, the analyzer follows the operands down to the original read or an already saved result.

This comparison applies at forward joins in entry analysis. It does not combine different activations or intercept an exception during unwinding. In `continuation_boundary_diagnostics.counts`, `Joined:joined_continuation_state` counts matches on state and `Joined:joined_continuation_values` counts joins with edge assignments. `Joined:joined_return_state` counts matching states in a caller after a fork in an inlined method. The count in `native_admission.extended_continuation_join.committed_joins` also includes extended joins in separately analyzed bodies.


A join can preserve a type without preserving a value. For example, if each path gives `h[key]` a different string, [src/hash_read_facts.rs](../src/hash_read_facts.rs) can retain the String type. In `h[key] && f()`, evaluation always proceeds to the right operand. If the left operand is dead there, [src/runtime_hashes.rs](../src/runtime_hashes.rs) can skip the lookup. Returning `h[key] || f()` still requires the actual string.

[src/handler_flow.rs](../src/handler_flow.rs) suspends paths arriving at an exception handler while it looks for compatible paths to merge. Repeated merge attempts reuse a projection that drops dead registers and unreachable objects. The original state remains available for resumption. Two paths reaching the same handler can reference different objects, so each suspended path owns its projection and discards it when a merge changes its state.

The routes to a handler may have observed different array elements or Hash entries. The analyzer keeps only facts justified on every incoming path. It still checks the store, live registers and exception context before sharing the handler.

## Measuring analysis work

When static analysis rejects a call, the [diagnostic](../src/analysis_refusal.rs) shows the inferred receiver and argument types, the operation and its callers. For example, `Hash#fetch(String, &Proc)` takes a string and a block. Frames start at the rejected instruction and proceed outwards. A frame without Ruby debug information uses the bytecode record and instruction index. If a later attempt exhausts the budget, the diagnostic preserves the first refusal.

Set `CHIBURU_NATIVE_ANALYSIS_PROFILE` to a file path to keep the `passes` array even on failure. Instruction visits count work done by the analyzer, including analysis of rejected callbacks.

| Question | How to read the profile |
| --- | --- |
| What changed? | `attempt` numbers passes within one initialized image. `retry_change` gives the change for the next pass. When `pass` resets to 1, compare the starting `policy` fields. |
| Which call failed? | Match `refusal_id` to `refusals[].id`. Read the inferred types and operation in `site.call` and the call chain in `site.frames`. A refusal without an associated instruction has a null `site`. |
| How often did it recur? | Groups match on the reason and the available frames, operation and types. `count` includes the first occurrence. `repeated_instruction_visits` counts visits in subsequent passes that ended in this refusal. |
| What did the next decision cost? | `retry_result` tracks the next refusal, fixed point or other failure. Its `instruction_visits` includes intervening passes spent rediscovering dependencies. |

For example, if discovery takes 5 visits and a pass ending in the same refusal takes 7, the repeated pass costs 7 visits and the next decision costs 12. These counts overlap. The [diagnostic tests](../tests/analysis_diagnostics_test.rb) show why these observations do not control retries. Joining two string results can hide the exact value needed by `String#to_sym`. Analyzing the returns separately preserves both literal values and lets the application compile.

A smaller partition can take more work to discover. The [work ledger](../src/convergence.rs) in `native_admission.work` counts every entry pass, including retries and optional replays even when the compiler discards the result. `work_attempts` gives the breakdown by pass. `analysis_instruction_visits` covers only the selected pass.

Each source load starts a new ledger. The manifest contains `native_admission.work` for the last linked image, while `native_body_reuse.restart_hits` counts hits in the selected pass. To compare all completed passes across loads, sum `instruction_visits` in the verbose log's `pass_end` events. To include attempts interrupted by a source load, sum `instruction_visits` in `pass_profile` events with `phase` set to `admission`. Completed passes appear in both event streams, so adding the totals would count them twice. Use `capture_bodies` to see which groups were reused across loads.

In the selected pass, `native_body_reuse.dependency_edges` counts registrations of provisional reads, including replacements. `changed_summaries` counts invalidated observations. Set `CHIBURU_STATIC_NATIVE_REUSE=0` to run full rounds and disable native replay across retries and passes.

In `work_attempts[].caller_retry`, `later_hits` counts hits on groups after the first one and is included in `hits`. The `misses` map gives the reasons for declining reuse. Each hit adds the group's original visit count to `recorded_visits`. Compare cumulative visits across all passes to measure the actual change.

Set `CHIBURU_GRAPH_PARTITIONS=0` to build with input graph partitioning disabled. The manifest records this setting in `graph_partitions_enabled`. [Optimization models](optimization-models.md) describes the bounds on partitions and analysis work and gives examples of increases in Wasm size or executed instructions.

### Measuring the cost of additional routes

[The benchmark](../validation/route_scaling.rb) adds zero, one and two alternative URLs for the same article detail operation in a temporary copy of `articles-api`. Run the first two commands with the respective analyzer versions, keeping the toolchain and build options fixed.

```sh
CHIBURU_ANALYSIS=/path/to/baseline/chiburu-analysis ruby validation/route_scaling.rb > baseline.jsonl
CHIBURU_ANALYSIS=/path/to/candidate/chiburu-analysis ruby validation/route_scaling.rb > candidate.jsonl
ruby validation/route_scaling.rb --compare baseline.jsonl candidate.jsonl
```

- Require identical status, headers and body for the [ten common requests](../validation/route_scaling.mjs). Also verify success and 404 responses at each added URL against the original. Only the common requests contribute to the Wasm instruction total.
- Measure sharing by how much the selected pass grows in instruction visits and control nodes per added route. Compare the second increment with the first. A join count alone says little about the amount of work shared.
- Check overall visits and forks across all attempts. Report graph partition replay work, specialization count, Wasm and JS bytes and executed instructions alongside them. `delta` gives the candidate minus the baseline at the same route count. `baseline_growth` and `candidate_growth` measure the change from the previous route count within each version. Inspect `request_instruction_deltas` for differences on individual requests. Each run records `build_seconds`. For timing comparisons, repeat the runs in isolation.

## Tracing an artifact back to the source

For an [Articles API build](../examples/articles-api/README.md#build-from-ruby-source), join `prepared.json` and `static/compiled/manifest.json` from the same `BUILD_DIR` by record ID. This Ruby snippet shows the fields Sinatra's routing depends on.

```ruby
require "json"

dir = ENV.fetch("BUILD_DIR")
snapshot = JSON.parse(File.read(File.join(dir, "prepared.json"))).fetch("snapshot")
manifest = JSON.parse(File.read(File.join(dir, "static/compiled/manifest.json")))
record = snapshot.fetch("methods").fetch("Sinatra::Base#process_route")
p manifest.fetch("native_admission").fetch("fields").fetch("reads").fetch(record.to_s)

bodies = manifest.fetch("native_recursive_functions").select { |f| f.fetch("record") == record }
p specializations: bodies.size, visits: bodies.sum { |f| f.fetch("instruction_visits") }
```

The read paths include `["@request", "@env"]` and `["@response", "@headers"]`. The latter means the method reads `@headers` on the object referenced by the receiver's `@response`. Record IDs can change between builds.

`specializations` counts the analyzed bodies for this method. `visits` sums the instruction visits recorded for those bodies. A shared body can explore more branches, so fewer specializations can still mean more analysis work. For an exception in a single-element array, `input_partitions`, when present, counts the input alternatives. Each pair in `return_partitions` maps an input tag to a bitmask of possible normal return types.

Build with `CHIBURU_STATIC_VERBOSE=1` to trace changes in the number of exception types, including cause chains, by record ID and environment key in `updates.environment_exception_shapes` on `pass_end` events.

| Manifest fields | Interpretation |
| --- | --- |
| `execution_backend`, `entry_fallback`, `runtime_dynamic_imports` | Check the backend first. With `--auto`, a static analysis refusal or exhausted budget can lead to another execution strategy in [src/returning_boundary/](../src/returning_boundary/). Ordinary host calls appear in `host_imports`. |
| `native_admission` | `passes` counts passes in the selected admission round. `fields.reads` and `fields.writes` record paths. `projection_retries` and `environment_batches` describe work to supply missing dependencies. |
| `pure_summaries.source_intervals` | `sites` counts distinct start positions used. `uses` includes the first application. `source_instructions` totals the source lengths of those applications. Other transfers can already combine instructions, so this total differs from visits saved. |
| `pure_summaries.memoized_writes` | `uses` counts applications during analysis and `hits` counts applications of cached proofs. `residual_uses` counts applications with runtime arguments. `residual_branches` counts branches combined into expressions across those applications. `residual_joins` counts the subset merged at a common continuation. `residual_resumes` counts resumptions from a prefix. `disjoint_uses` counts applications despite writes to unrelated fields, and `context_misses` counts failed dependency checks. |
| `pure_summaries.memoized_writes.after_effect` | Counters for intervals at specialized function entry and after effects and control transfers. `attempts` counts distinct signatures tried, `probe_visits` counts instructions visited to prove them, `uses` counts applications during analysis and `hits` counts reused proofs. `branches` and `joins` count branches and joins across those applications. `carried` counts opaque input slots across applications. These counts exclude runtime calls. |
| Breakdown of `pure_summaries.memoized_writes.after_effect` | `flow_attempts` and `flow_uses` count probes and applications triggered by control flow. `linear` counts the straight-line subset of those applications. `blocks`, `handlers` and `loops` count applications in each context and can overlap. `capture_writes` counts changes published to captured locals. |
| Scheduling in `pure_summaries.memoized_writes.after_effect` | `deferred` counts linear candidates left to ordinary analysis pending another observation. `repeated` counts probes started on recurrence. A probe may fail or stop early. |
| `pure_summaries.memoized_writes.after_effect.native` | Subset of the counters above for analysis inside specialized functions. `entries` counts applications at function entry, `projected` counts applications with a projected object among the inputs and `projection_misses` counts applications declined by the current field access checks. |
| `native_recursive_functions[]` | Compare `arguments`, `instance_projection`, `environment_dependencies`, `return_types`, `exceptions`, and `fixed_point_passes` by `record`. When present, `forwarded_exception_cause` is the zero-based index of the argument whose cause type stays with the caller. Analysis functions need not correspond one-to-one to final Wasm functions. |
| `control_nodes` and `emitted_control_nodes`, `expression_nodes` and `live_expression_nodes` | Compare the graph constructed during analysis with the portion needed for emission. [src/cfg_sharing.rs](../src/cfg_sharing.rs) shares identical continuations. |
| `emission_optimization.field_storage` | `scalar_cells` and `addressed_cells` count allocation sites for simplified cells. `omitted_fields` counts the fields removed. `projected_hashes` and `projected_lists` count Hash and host row list sites with fixed field positions. |
| `wasm_bytes` | This measures `application.wasm` at this stage. Measure `static/release/app.wasm` for the deployed size after further optimization. |

See [tests/native_guards.rs](../tests/native_guards.rs) for type checks and branches in small instruction sequences, [validation/static_core_checks.rb](../validation/static_core_checks.rb) for comparisons with CRuby, and [validation/method_reanalysis_checks.rb](../validation/method_reanalysis_checks.rb) for checks on reanalysis reporting.
