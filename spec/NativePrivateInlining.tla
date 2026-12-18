---- MODULE NativePrivateInlining ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* inline_calls::plan. Argument reads are a prefix in call order.
\* A reused last argument needs a tee. A read-before-write local needs
\* a constant and set on every activation, including loop iterations.
VARIABLES arity, leading, reuse, zero, sites, width, prefix
vars == <<arity,leading,reuse,zero,sites,width,prefix>>
Init ==
    /\ arity \in 1..4 /\ leading \in 0..arity /\ reuse \in BOOLEAN
    /\ zero \in 0..2 /\ sites \in {1,3} /\ width \in {1,2} /\ prefix = 9
Tee(p) == Bit(reuse /\ p=leading /\ p>0)
Added(p) == arity-p + Tee(p) + 2*zero
Candidates == {p \in 0..leading : Added(p) <= 1+p \/ Fault = "ignore-reset-cost"}
ChoosePrefix == IF Candidates = {} THEN 8
                ELSE CHOOSE p \in Candidates : \A q \in Candidates : p >= q
Next == \/ /\ prefix = 9 /\ prefix' = ChoosePrefix /\ UNCHANGED <<arity,leading,reuse,zero,sites,width>>
        \/ (prefix # 9 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(prefix # 9)
Active == prefix <= arity
\* Distinct arguments in ascending order. Pop the suffix in reverse
\* order to the corresponding scratch locals. Reset stale scratch state.
Scratch(i) == IF Fault = "swap" THEN arity+prefix+1-i ELSE i
Parity == Active =>
    /\ (\A i \in (prefix+1)..arity : Scratch(i)=i)
    /\ ([i \in 1..zero |-> IF Fault = "stale" THEN i ELSE 0] = [i \in 1..zero |-> 0])
    /\ Added(prefix) <= 1+prefix
\* A ten-byte body after the prefix. Count only changed instructions
\* and the disappearing private definition, with a one-byte type index.
Report == Active =>
    LET bytes == (arity-prefix+Tee(prefix))*(1+width) + zero*(3+width)
    IN Pair("private-inline",2*sites+2*prefix+10+4,sites*(10+bytes),
            1+prefix,Added(prefix),<<arity,leading,Bit(reuse),zero,sites,width>>)
====
