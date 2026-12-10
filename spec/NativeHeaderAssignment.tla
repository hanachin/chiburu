---- MODULE NativeHeaderAssignment ----
EXTENDS Sequences
CONSTANT Fault
VARIABLES receiver, raises, old, headers, writes, phase
Vars == <<receiver, raises, old, headers, writes, phase>>

Receivers == {"first", "second"}
Init ==
    /\ receiver \in Receivers /\ raises \in BOOLEAN
    /\ old = [r \in Receivers |-> "original"]
    /\ headers = old /\ writes = <<>> /\ phase = "compute"
Compute ==
    /\ phase = "compute"
    /\ phase' = IF raises /\ Fault # "write-after-raise" THEN "done" ELSE "store"
    /\ UNCHANGED <<receiver, raises, old, headers, writes>>
Store ==
    LET target == IF Fault = "reuse-receiver" THEN "first" ELSE receiver
    IN /\ phase = "store"
       /\ headers' = [headers EXCEPT ![target] = "formatted"]
       /\ writes' = IF Fault = "repeat-store" THEN <<target, target>> ELSE <<target>>
       /\ phase' = "done"
       /\ UNCHANGED <<receiver, raises, old>>
Next == Compute \/ Store \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" =>
    /\ headers = (IF raises THEN old ELSE [old EXCEPT ![receiver] = "formatted"])
    /\ writes = (IF raises THEN <<>> ELSE <<receiver>>)
EventuallyDone == <>(phase = "done")
====
