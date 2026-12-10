---- MODULE NativeJoinPartition ----
EXTENDS Naturals
CONSTANT Fault
VARIABLES edge, phase, prefix, key, chosen, accepts
vars == <<edge, phase, prefix, key, chosen, accepts>>
Input == 0..3
Nested(e) == e % 2
History(e) == e \div 2
Domain(e) == IF e % 2 = 0 THEN 1 ELSE 2
Init == /\ edge \in Input /\ phase = 0 /\ prefix = 4 /\ key = 4
        /\ chosen = 4 /\ accepts = FALSE
Read == /\ phase = 0 /\ phase' = 1 /\ prefix' = History(edge)
        /\ key' = Nested(edge) /\ UNCHANGED <<edge, chosen, accepts>>
Select ==
    /\ phase = 1 /\ phase' = 2
    /\ chosen' = IF Fault = "ignore-prefix" THEN key
                ELSE IF Fault = "ignore-field" THEN 2 * prefix ELSE 2 * prefix + key
    /\ accepts' = (Domain(edge) = 1 \/ Fault = "reuse-nonnull")
    /\ UNCHANGED <<edge, prefix, key>>
Done == /\ phase = 2 /\ UNCHANGED vars
Next == Read \/ Select \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 2 => chosen = edge /\ accepts = (Domain(edge) = 1)
EventuallyDone == <>(phase = 2)
====
