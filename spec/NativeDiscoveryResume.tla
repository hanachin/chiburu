---- MODULE NativeDiscoveryResume ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* Each demand widens one site. Resuming preserves the suspended
\* continuation, the remaining work queue and the exception destination.
\* The last pass always starts with fresh execution state and all demands.
Sites == 1..4
VARIABLES demands, pending, pc, learned, visits, saved, phase
vars == <<demands,pending,pc,learned,visits,saved,phase>>
Init ==
    /\ demands \in SUBSET Sites /\ pending \in BOOLEAN /\ pc=1
    /\ learned={} /\ visits=0 /\ saved=0 /\ phase="discover"
Visit ==
    /\ pc \in Sites
    /\ LET miss == phase="discover" /\ pc \in demands \ learned
       IN /\ learned' = IF miss THEN learned \cup {pc} ELSE learned
          /\ saved' = IF miss THEN saved+pc-1 ELSE saved
          /\ visits' = visits+1
          /\ pc' = IF miss THEN IF Fault="restart" THEN 1 ELSE pc ELSE pc+1
          /\ pending' = IF miss /\ Fault="discard" THEN FALSE ELSE pending
          /\ UNCHANGED <<phase,demands>>
Finish ==
    /\ pc=5 /\ phase # "done"
    /\ IF phase="discover"
       THEN /\ phase'=(IF Fault="dirty" THEN "done" ELSE "prove") /\ pc'=1
       ELSE /\ phase'="done" /\ UNCHANGED pc
    /\ UNCHANGED <<demands,learned,visits,pending,saved>>
\* Start the model with a pending rescue branch as an observable root.
Start == Init /\ pending
Next == Visit \/ Finish \/ (phase="done" /\ UNCHANGED vars)
Spec == Start /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(phase="done")
Reference == 8 + Cardinality(demands) + saved
Parity == phase="done" =>
    /\ pending /\ learned=demands
    /\ visits = 8 + Cardinality(demands)
    /\ visits <= Reference
Report == phase="done" => Measure("resume","visits",Reference,visits,
    <<Bit(1 \in demands),Bit(2 \in demands),Bit(3 \in demands),Bit(4 \in demands)>>)
====
