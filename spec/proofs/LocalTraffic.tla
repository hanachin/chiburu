---- MODULE LocalTraffic ----
EXTENDS Integers, TLAPS

\* locals::moves in src/wasm_compact/locals.rs. A valid set has
\* a value on the stack and a local of the matching Wasm type.
Store(loc, i, value) == [loc EXCEPT ![i] = value]
SetGet(loc, i, value) == <<Store(loc,i,value), Store(loc,i,value)[i]>>
Tee(loc, i, value) == <<Store(loc,i,value), value>>

THEOREM SetGetIsTee ==
    ASSUME NEW loc, NEW i, NEW value, i \in DOMAIN loc
    PROVE SetGet(loc,i,value) = Tee(loc,i,value)
BY SMT DEF SetGet, Tee, Store

\* All three opcodes are one byte followed by the very same ULEB.
\* The prefix and suffix outside the pair may have arbitrary costs.
THEOREM TeeCost ==
    ASSUME NEW width \in Nat, NEW rest \in Nat, NEW executions \in Nat,
           NEW otherOps \in Nat, width >= 1
    PROVE /\ rest + (1 + width) < rest + (1 + width) + (1 + width)
          /\ otherOps + executions <= otherOps + 2 * executions
          /\ (executions > 0 => otherOps + executions < otherOps + 2 * executions)
BY SMT
====
