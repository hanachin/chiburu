---- MODULE NativeTailReturns ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Fault

\* After the leaf completes, frames are in innermost-to-outermost order.
\* A frame tag stands for a failed or successful source-tail proof.
Frames == {"forward", "other-slot", "ensure", "rescue", "cut", "region", "special"}
Return(value, abrupt, events) == [value |-> value, abrupt |-> abrupt, events |-> events]
VARIABLES length, stack, leaf, cursor, result, combined, sourceVisits, budgetVisits, discoveryCredit
vars == <<length, stack, leaf, cursor, result, combined, sourceVisits, budgetVisits, discoveryCredit>>

Init ==
    /\ length \in 2..3 /\ stack \in [1..length -> Frames]
    /\ leaf \in {Return(4, FALSE, <<>>), Return(7, TRUE, <<"raise">>)}
    /\ cursor = 1 /\ result = leaf /\ combined = {}
    /\ sourceVisits = 0 /\ budgetVisits = 0 /\ discoveryCredit = 0

Unwind(frame, value) ==
    CASE frame = "ensure" -> Return(value.value, value.abrupt, Append(value.events, "ensure"))
      [] frame = "rescue" /\ value.abrupt -> Return(9, FALSE, Append(value.events, "rescue"))
      [] frame = "cut" -> Return(value.value, value.abrupt, Append(value.events, "join"))
      [] frame = "region" -> Return(value.value, value.abrupt, Append(value.events, "region-exit"))
      [] frame = "special" /\ ~value.abrupt -> Return(8, FALSE, Append(value.events, "special-return"))
      [] frame = "other-slot" /\ ~value.abrupt -> Return(6, FALSE, value.events)
      [] OTHER -> value

RECURSIVE Reference(_)
Reference(n) == IF n = 0 THEN leaf ELSE Unwind(stack[n], Reference(n - 1))

Ordinary ==
    /\ cursor <= length
    /\ result' = Unwind(stack[cursor], result) /\ cursor' = cursor + 1
    /\ sourceVisits' = sourceVisits + 1 /\ budgetVisits' = budgetVisits + 1
    /\ UNCHANGED <<length, stack, leaf, combined, discoveryCredit>>

CanCombine(frame, value) == frame = "forward" /\ ~value.abrupt
Injected(frame, value) ==
    \/ Fault = "cross-cut" /\ frame = "cut" /\ ~value.abrupt
    \/ Fault = "cross-region" /\ frame = "region" /\ ~value.abrupt
    \/ Fault = "skip-ensure" /\ frame = "ensure" /\ ~value.abrupt
    \/ Fault = "skip-rescue" /\ frame = "rescue" /\ value.abrupt
    \/ Fault = "wrong-register" /\ frame = "other-slot" /\ ~value.abrupt

Combine ==
    /\ cursor <= length
    /\ (CanCombine(stack[cursor], result) \/ Injected(stack[cursor], result))
    /\ cursor' = cursor + 1 /\ combined' = combined \cup {cursor}
    \* Fused returns still update the per-site count and advance discovery
    \* checkpoints, but do not count as an ordinary visit for the work budget.
    /\ sourceVisits' = sourceVisits + (IF Fault = "drop-source-visit" THEN 0 ELSE 1)
    /\ budgetVisits' = budgetVisits + (IF Fault = "charge-combined-work" THEN 1 ELSE 0)
    /\ discoveryCredit' = discoveryCredit + (IF Fault = "drop-discovery-credit" THEN 0 ELSE 1)
    /\ UNCHANGED <<length, stack, leaf, result>>

Next == Ordinary \/ Combine \/ (cursor > length /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

Parity == result = Reference(cursor - 1)
Stops == \A i \in combined : CanCombine(stack[i], Reference(i - 1))
Accounting == /\ sourceVisits = cursor - 1
              /\ budgetVisits + Cardinality(combined) = sourceVisits
              /\ discoveryCredit = Cardinality(combined)
EventuallyDone == <>(cursor > length)
====
