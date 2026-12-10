---- MODULE NativeLowerPresence ----
EXTENDS Naturals
CONSTANT Fault
VARIABLES path, before, current, phase, fact, result
vars == <<path,before,current,phase,fact,result>>
Cases == {"stable","join","write","loop","prefix","nonnull"}
Init == /\ path \in Cases /\ before \in BOOLEAN /\ current = before
        /\ phase = 0 /\ fact = "unknown" /\ result = FALSE
Learn == /\ phase = 0 /\ phase' = 1
         /\ fact' = IF path = "prefix"
                     THEN IF Fault = "learn-empty-prefix" THEN "present" ELSE "unknown"
                     ELSE IF before THEN "present" ELSE "nil"
         /\ UNCHANGED <<path,before,current,result>>
Edge == /\ phase = 1 /\ phase' = 2
        /\ current' = IF path \in {"join","write","loop"} THEN ~before ELSE current
        /\ fact' = CASE path = "join" /\ Fault # "keep-one-arm" -> "unknown"
                      [] path = "write" /\ Fault # "keep-redefined-slot" -> "unknown"
                      [] path = "loop" /\ Fault # "keep-loop-slot" -> "unknown"
                      [] OTHER -> fact
        /\ UNCHANGED <<path,before,result>>
Run == /\ phase = 2 /\ phase' = 3
       /\ result' = IF fact = "unknown" THEN current ELSE fact = "present"
       /\ UNCHANGED <<path,before,current,fact>>
Done == /\ phase = 3 /\ UNCHANGED vars
Next == Learn \/ Edge \/ Run \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 3 => result = current
EventuallyDone == <>(phase = 3)
====
