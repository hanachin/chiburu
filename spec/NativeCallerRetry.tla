---- MODULE NativeCallerRetry ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* A caller learns another input after solving a child and its leaf.
\* On retry the caller has a fresh frame and may pass different actuals.
VARIABLES pc, changed, readsEscape, open, actual, direct, optimized, solves
vars == <<pc, changed, readsEscape, open, actual, direct, optimized, solves>>
Child == {"signature", "method", "dispatch", "arena"}
Leaf == {"descendant", "heap"} \cup (IF readsEscape THEN {"escape"} ELSE {})
Init ==
    /\ pc = 1
    /\ changed \in SUBSET (Child \cup {"descendant", "heap", "escape", "caller"})
    /\ readsEscape \in BOOLEAN /\ open \in BOOLEAN /\ actual \in BOOLEAN
    /\ direct = <<>> /\ optimized = <<>> /\ solves = 0

\* The caller's own facts are visible only through an open edge. The leaf
\* may read the old string's escape bit. Every lookup has a Boolean answer.
Read(i, key) == i = 2 /\ key \in changed
Body(i) ==
    [kind |-> Read(i, "signature"), method |-> Read(i, "method"),
     target |-> Read(i, "dispatch"), slot |-> Read(i, "arena"),
     raises |-> Read(i, "descendant"), writes |-> Read(i, "heap"),
     escaped |-> readsEscape /\ Read(i, "escape"),
     provisional |-> open /\ Read(i, "caller")]

\* Dependencies are forwarded from the leaf, including negative answers.
Reusable ==
    /\ (~open \/ Fault = "open")
    /\ \A key \in (Child \cup Leaf) \ {Fault} : Read(1, key) = Read(2, key)

Run(i, arg, body, heap) ==
    [cell |-> i, contents |-> arg, exit |-> IF body.raises THEN "raise" ELSE "return",
     target |-> i, plan |-> body, published |-> heap]
Step ==
    /\ pc <= 2
    /\ LET hit == pc = 2 /\ Reusable
           arg == IF pc = 1 THEN ~actual ELSE actual
           result == IF hit THEN Body(1) ELSE Body(pc)
           cell == IF hit /\ Fault = "old-frame" THEN 1 ELSE pc
           value == IF hit /\ Fault = "old-value" THEN ~actual ELSE arg
           heap == IF hit /\ Fault = "no-publish" THEN ~result.writes ELSE result.writes
       IN /\ direct' = Append(direct, Run(pc, arg, Body(pc), Body(pc).writes))
          /\ optimized' = Append(optimized, Run(cell, value, result, heap))
          /\ solves' = solves + (IF hit /\ Fault # "recompute" THEN 0 ELSE 1)
    /\ pc' = pc + 1
    /\ UNCHANGED <<changed, readsEscape, open, actual>>
Next == Step \/ (pc = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(pc = 3)
Parity == direct = optimized
Solves == pc = 3 => solves = (IF ~open /\ Body(1) = Body(2) THEN 1 ELSE 2)
====
