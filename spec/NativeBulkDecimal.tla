---- MODULE NativeBulkDecimal ----
EXTENDS Naturals
CONSTANT Fault
VARIABLES source, current, stored, output, hostCalls, phase
vars == <<source, current, stored, output, hostCalls, phase>>
Init ==
    /\ source \in 0..2 /\ current = source /\ stored = 3
    /\ output = 3 /\ hostCalls = 0 /\ phase = 0
Store ==
    /\ phase = 0 /\ stored' = source /\ phase' = 1
    /\ UNCHANGED <<source, current, output, hostCalls>>
Change ==
    /\ phase = 1 /\ current' = (source + 1) % 3 /\ phase' = 2
    /\ UNCHANGED <<source, stored, output, hostCalls>>
Read ==
    /\ phase = 2 /\ phase' = 3
    /\ output' = IF Fault = "read-alias" THEN current ELSE stored
    /\ hostCalls' = IF source = 0 /\ Fault # "call-on-miss" THEN 0 ELSE 1
    /\ UNCHANGED <<source, current, stored>>
Overwrite ==
    /\ phase = 3 /\ phase' = 4
    /\ stored' = IF Fault = "keep-old-slot" THEN stored ELSE 3
    /\ UNCHANGED <<source, current, output, hostCalls>>
Done == /\ phase = 4 /\ UNCHANGED vars
Next == Store \/ Change \/ Read \/ Overwrite \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity ==
    /\ phase >= 3 => output = source /\ hostCalls = (IF source = 0 THEN 0 ELSE 1)
    /\ phase = 4 => stored = 3
EventuallyDone == <>(phase = 4)
====
