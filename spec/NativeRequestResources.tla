---- MODULE NativeRequestResources ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES useOverride, phase, binding, cursor, first, second, returned
Vars == <<useOverride,phase,binding,cursor,first,second,returned>>
Init == /\ useOverride \in BOOLEAN /\ phase = 0 /\ binding = 0
        /\ cursor = [i \in 0..1 |-> 0] /\ first = -1 /\ second = -1 /\ returned = -1
FirstRead ==
    /\ phase = 0 /\ phase' = 1 /\ first' = cursor[0]
    /\ cursor' = [cursor EXCEPT ![0] = @ + 1]
    /\ returned' = 0 /\ UNCHANGED <<useOverride,binding,second>>
SetBinding ==
    /\ phase = 1 /\ phase' = 2 /\ binding' = IF useOverride THEN 1 ELSE 0
    /\ UNCHANGED <<useOverride,cursor,first,second,returned>>
SecondRead ==
    /\ phase = 2 /\ phase' = 3
    /\ LET id == IF Fault = "ignore-override" THEN 0 ELSE binding
           pos == IF Fault = "reset-cursor" THEN 0 ELSE cursor[id]
       IN /\ second' = pos /\ cursor' = [cursor EXCEPT ![id] = pos + 1]
    /\ returned' = IF Fault = "replace-identity" THEN binding ELSE returned
    /\ UNCHANGED <<useOverride,binding,first>>
Spec == Init /\ [][FirstRead \/ SetBinding \/ SecondRead \/ (phase = 3 /\ UNCHANGED Vars)]_Vars
    /\ WF_Vars(FirstRead) /\ WF_Vars(SetBinding) /\ WF_Vars(SecondRead)
Parity == phase = 3 =>
    /\ first = 0 /\ returned = 0
    /\ IF useOverride THEN second = 0 /\ cursor[0] = 1 /\ cursor[1] = 1
                       ELSE second = 1 /\ cursor[0] = 2 /\ cursor[1] = 0
EventuallyDone == <>(phase = 3)
====
