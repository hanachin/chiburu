---- MODULE OptimizationLaws ----
EXTENDS Integers, TLAPS

\* Reachable recursive boundary discovery. One visit for each discovered
\* method, then at most one clean traversal. Eager includes the previous
\* visits on each restart. The residual is the number of such visits.
THEOREM Batch ==
    ASSUME NEW methods \in Nat, NEW residual \in Nat
    PROVE /\ methods + methods <= methods + residual + methods
          /\ (methods > 0 => 2 <= 1 + methods)
BY SMT

\* Dedicated graph replay on a complete first pass. No amount of
\* simplification of a nonempty replay can undo already performed work.
THEOREM Replay ==
    ASSUME NEW entry \in Nat, NEW original \in Nat, NEW shared \in Nat,
           entry > 0, shared <= original
    PROVE /\ entry + shared <= entry + original
          /\ entry + original < entry + original + entry + shared
BY SMT

\* Wasm private inlining. An incoming value requiring a scratch
\* slot costs a set, a final retained argument may also need a tee,
\* and each local reset is a zero literal followed by a store.
THEOREM InlineCost ==
    ASSUME NEW arity \in Nat, NEW prefix \in Nat, NEW tee \in 0..1,
           NEW zero \in Nat, NEW rest \in Nat, prefix <= arity,
           arity - prefix + tee + 2*zero <= prefix + 1
    PROVE rest + (arity-prefix) + tee + zero + zero <= rest + prefix + 1
BY SMT

\* Removing the two box constants, constant key, equality and select.
\* One threshold plus comparison at each caller becomes one key plus
\* comparison. The retained get/load/wrap are included in rest.
THEOREM Unbox ==
    ASSUME NEW rest \in Nat
    PROVE rest + 2 < rest + 5 + 2
BY SMT

\* Exchange argument for function_indices::compact at an index-width
\* boundary. Each hot reference pays one byte less, each cold one one
\* more. Body-size prefixes are accounted for separately.
THEOREM IndexExchange ==
    ASSUME NEW hot \in Nat, NEW cold \in Nat, NEW unchanged \in Nat, hot >= cold
    PROVE unchanged + cold <= unchanged + hot
BY SMT

\* With one-byte indices and a preexisting signature, outlining one
\* region leaves a helper body, count/size/type/end, and a call per site.
\* Total replaced bytes and forwarded operands are independent of the
\* length of the unmodified prefix and suffix.
THEOREM Outline ==
    ASSUME NEW body \in Nat, NEW sites \in Nat, NEW forwarded \in Nat,
           NEW removed \in Nat, NEW oldOps \in Nat, NEW rest \in Nat
    PROVE /\ ((rest + body + 4 + 2*sites <= rest + removed)
              <=> (removed >= body + 4 + 2*sites))
          /\ oldOps < oldOps + 1 + forwarded
BY SMT
====
