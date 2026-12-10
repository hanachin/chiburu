---- MODULE NativeReferenceMemo ----
EXTENDS Integers, FiniteSets
CONSTANT Fault
VARIABLES initial, replacement, cached, observed, capacity, phase
Vars == <<initial,replacement,cached,observed,capacity,phase>>
Init == /\ initial \in SUBSET {1,2,3} /\ replacement \in SUBSET {1,2,3}
        /\ capacity \in {0,1} /\ cached = {} /\ observed = {} /\ phase = "read"
Read == /\ phase = "read" /\ cached' = IF capacity = 1 THEN initial ELSE {}
        /\ observed' = IF Fault = "drop-limit" /\ capacity = 0 THEN {} ELSE initial
        /\ phase' = "copy" /\ UNCHANGED <<initial,replacement,capacity>>
Copy == /\ phase = "copy"
        /\ observed' = IF Fault = "reuse-address" /\ capacity = 1 THEN cached ELSE replacement
        /\ cached' = IF Fault = "mutate-owned" THEN replacement ELSE cached
        /\ phase' = "done" /\ UNCHANGED <<initial,replacement,capacity>>
Next == Read \/ Copy \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ phase = "copy" => observed = initial
          /\ phase = "done" => observed = replacement
          /\ phase # "read" /\ capacity = 1 => cached = initial
EventuallyDone == <>(phase = "done")
====
