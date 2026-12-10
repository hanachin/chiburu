---- MODULE NativeEffectJoin ----
EXTENDS Sequences
CONSTANT Fault
VARIABLES arm, stores, results, prior, readonly, liveRead, boxed, phase, trace, result, joined
Vars == <<arm, stores, results, prior, readonly, liveRead, boxed, phase, trace, result, joined>>
Inputs == <<arm, stores, results, prior, readonly, liveRead, boxed>>
Init == /\ arm \in {1, 2}
        /\ stores \in {<<1, 1>>, <<1, 2>>}
        /\ results \in {<<1, 1>>, <<1, 2>>}
        /\ prior \in BOOLEAN /\ readonly \in BOOLEAN
        /\ liveRead \in BOOLEAN /\ boxed \in BOOLEAN
        /\ phase = "entry" /\ trace = <<>> /\ result = <<>> /\ joined = FALSE

Admissible == stores[1] = stores[2] /\ results[1] = results[2] /\ prior /\ (readonly \/ ~liveRead) /\ ~boxed
Select == /\ phase = "entry" /\ phase' = "edge"
          /\ joined' =
                /\ (stores[1] = stores[2] \/ Fault = "ignore-store")
                /\ (results[1] = results[2] \/ Fault = "ignore-result")
                /\ (prior \/ Fault = "use-edge-slot")
                /\ (readonly \/ ~liveRead \/ Fault = "ignore-write")
                /\ (~boxed \/ Fault = "forget-box")
          /\ UNCHANGED <<Inputs, trace, result>>
Edge == /\ phase = "edge" /\ phase' = "tail"
        /\ trace' = IF joined /\ Fault = "drop-edge" THEN <<>> ELSE <<arm, "marker">>
        /\ UNCHANGED <<Inputs, result, joined>>
Continue == /\ phase = "tail" /\ phase' = "done"
        /\ trace' = Append(trace, "tail")
        /\ LET incoming == IF joined THEN 1 ELSE arm
           IN result' = <<stores[incoming], results[incoming]>>
        /\ UNCHANGED <<Inputs, joined>>
Next == Select \/ Edge \/ Continue \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ (joined => Admissible)
          /\ (phase = "done" =>
                trace = <<arm, "marker", "tail">> /\ result = <<stores[arm], results[arm]>>)
EventuallyDone == <>(phase = "done")
====
