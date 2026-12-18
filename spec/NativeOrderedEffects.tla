---- MODULE NativeOrderedEffects ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* Read a field, update it through another parameter, store the resulting
\* value in a shared table, then return the original and current values.
\* The two parameters can denote the same field. A late guard can require
\* replay in the original frame, where the last store can also raise.
VARIABLES pc, target, known, exit, direct, planned
vars == <<pc, target, known, exit, direct, planned>>
Initial(n) == [cells |-> [i \in 1..2 |-> n + i], table |-> 0,
               trace |-> <<>>, result |-> <<>>, raised |-> FALSE]
Init ==
    /\ pc = 1 /\ target \in 1..2 /\ known \in BOOLEAN
    /\ exit \in {"commit", "fallback", "raise"}
    /\ direct \in {Initial(0), Initial(1)} /\ planned = direct

Write(s) == [s EXCEPT !.cells[target] = @ + 1,
                        !.trace = Append(@, <<"cell", target, s.cells[target] + 1>>)]
Store(s, value) == [s EXCEPT !.table = value, !.trace = Append(@, <<"table", value>>)]
Return(s, before) == [s EXCEPT !.result = <<before, s.table>>]

Source(s) ==
    LET t == Write(s)
    IN IF exit = "raise" THEN [t EXCEPT !.raised = TRUE]
       ELSE Return(Store(t, t.cells[1]), s.cells[1])

Bind(s) ==
    LET t == Write(s)
        forward == IF target = 1 THEN t.cells[target] ELSE s.cells[1]
        value == IF Fault = "stale" THEN s.cells[1]
                 ELSE IF Fault = "false-alias" THEN t.cells[target]
                 ELSE IF known THEN forward ELSE t.cells[1]
        ordered == IF Fault = "swap" THEN Write(Store(s, value)) ELSE Store(t, value)
        answer == Return(ordered, IF Fault = "late-snapshot" THEN t.cells[1] ELSE s.cells[1])
    IN IF exit = "commit" THEN answer
       ELSE IF Fault = "leak" THEN Source(t)
       ELSE IF Fault = "drop-raise" THEN answer
       ELSE Source(s)

Step ==
    /\ pc = 1 /\ pc' = 2
    /\ direct' = Source(direct) /\ planned' = Bind(planned)
    /\ UNCHANGED <<target, known, exit>>
Next == Step \/ (pc = 2 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(pc = 2)
Parity == direct = planned
====
