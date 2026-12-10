---- MODULE NativeForwardJoin ----
EXTENDS Integers
CONSTANT Fault
VARIABLES outer, inner, initial, hazard, phase, merged, result, effects
Vars == <<outer,inner,initial,hazard,phase,merged,result,effects>>
Init == /\ outer \in BOOLEAN /\ inner \in BOOLEAN /\ initial \in 0..2
        /\ hazard \in {"none","host","unwind","different-store"}
        /\ phase = "entry" /\ merged = FALSE /\ result = 0 /\ effects = 0
Direct == IF outer THEN (IF inner THEN initial+1 ELSE 10) ELSE 20
DirectEffects == IF outer /\ inner /\ hazard # "none" THEN 1 ELSE 0
Admitted == hazard = "none" \/ Fault = "cross-effect"
Select(p,a,b) == IF p THEN a ELSE b
Join == /\ phase = "entry" /\ phase' = "done" /\ merged' = Admitted
        /\ result' = IF Admitted
                     THEN Select(outer,
                                 Select(IF Fault = "swap-inner" THEN ~inner ELSE inner,
                                        IF Fault = "drop-register" THEN 1 ELSE initial+1,10),
                                 20)
                     ELSE Direct
        /\ effects' = IF Admitted THEN 0 ELSE DirectEffects
        /\ UNCHANGED <<outer,inner,initial,hazard>>
Next == Join \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => (result = Direct /\ effects = DirectEffects /\ (merged => hazard = "none"))
EventuallyDone == <>(phase = "done")
====
