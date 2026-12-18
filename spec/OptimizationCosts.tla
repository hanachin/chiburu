---- MODULE OptimizationCosts ----
EXTENDS Naturals, Sequences, FiniteSets, TLC

\* Measure emitted fragments, not entire modules. The fixture identifies
\* a concrete input of the model. Printing never changes the transition.
Measure(rule, metric, old, new, fixture) ==
    PrintT(<<"cost",rule,metric,old,new>> \o fixture)
Pair(rule, oldBytes, newBytes, oldOps, newOps, fixture) ==
    /\ Measure(rule,"bytes",oldBytes,newBytes,fixture)
    /\ Measure(rule,"ops",oldOps,newOps,fixture)
Bit(b) == IF b THEN 1 ELSE 0
Uleb(n) == CASE n < 128 -> 1 [] n < 16384 -> 2 [] n < 2097152 -> 3
             [] n < 268435456 -> 4 [] OTHER -> 5
\* Nonnegative signed i32 constants in the examples.
Lit(n) == IF n >= 134217728 THEN 6 ELSE 1 + Uleb(2*n)
Local(i) == 1 + Uleb(i)
====
