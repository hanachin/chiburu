---- MODULE NativeSavedWorld ----
EXTENDS Naturals, TLC
CONSTANT Fault
VARIABLES owner, loaded, seen, child, slot, restored, captured, phase
vars == <<owner, loaded, seen, child, slot, restored, captured, phase>>
Init ==
    /\ owner \in 1..2 /\ loaded = owner /\ seen = 0
    /\ child \in 1..2 /\ slot \in 1..2 /\ captured = 0
    /\ restored = 0 /\ phase = 0
Inspect ==
    /\ phase = 0 /\ seen' = owner /\ phase' = 1
    /\ UNCHANGED <<owner, loaded, child, slot, restored, captured>>
Redefine ==
    /\ phase = 1 /\ loaded' = 3 - owner /\ phase' = 2
    /\ UNCHANGED <<owner, seen, child, slot, restored, captured>>
Bind ==
    /\ phase = 2 /\ phase' = 3
    /\ captured' = IF Fault = "lookup-current-body" THEN loaded ELSE seen
    /\ UNCHANGED <<owner, loaded, seen, child, slot, restored>>
Read ==
    /\ phase = 3 /\ phase' = 4
    /\ restored' = IF slot = 1 THEN child ELSE IF Fault = "invent-capture" THEN child ELSE 0
    /\ UNCHANGED <<owner, loaded, seen, child, slot, captured>>
Dispatch ==
    /\ phase = 4 /\ phase' = 5
    /\ seen' = IF Fault = "keep-old-lookup" THEN seen ELSE loaded
    /\ UNCHANGED <<owner, loaded, child, slot, restored, captured>>
Done == /\ phase = 5 /\ UNCHANGED vars
Next == Inspect \/ Redefine \/ Bind \/ Read \/ Dispatch \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity ==
    /\ phase >= 3 => captured = owner
    /\ phase >= 4 => restored = (IF slot = 1 THEN child ELSE 0)
    /\ phase = 5 => seen = loaded
EventuallyDone == <>(phase = 5)
====
