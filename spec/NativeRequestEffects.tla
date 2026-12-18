---- MODULE NativeRequestEffects ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* request_gc::effects. Functions 2 and 3 occur in the closed table,
\* and 1 calls 2's signature indirectly. 3 can call 4 in a cycle.
\* Direct calls and same-signature constraints have different directions.
Ids == 1..4
Both == {"state","host"}
VARIABLES same, cycle, services, needs, pending
vars == <<same,cycle,services,needs,pending>>
Seed(i) == (IF i=4 THEN {} ELSE {"state"}) \cup
           (IF i \in services THEN {"host"} ELSE {})
Users(i) == CASE i=1 -> IF Fault="reverse" THEN {2} ELSE {}
              [] i=2 -> {1} \cup (IF same THEN {3} ELSE {})
              [] i=3 -> (IF same /\ Fault#"split" THEN {2} ELSE {}) \cup
                         (IF cycle /\ Fault#"cycle" THEN {4} ELSE {})
              [] OTHER -> {3}
Init == /\ same \in BOOLEAN /\ cycle \in BOOLEAN /\ services \in SUBSET Ids
        /\ needs = [i \in Ids |-> Seed(i)]
        /\ pending = {i \in Ids : Seed(i)#{}}
Done == pending={}
Propagate ==
    /\ ~Done
    /\ \E i \in pending :
       LET changed == {j \in Users(i) : ~(needs[i] \subseteq needs[j])}
       IN /\ pending' = (pending \ {i}) \cup changed
          /\ needs' = [j \in Ids |-> IF j \in changed THEN needs[j] \cup needs[i] ELSE needs[j]]
    /\ UNCHANGED <<same,cycle,services>>
Next == Propagate \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
\* Independent reachability oracle for the four-node graph.
Reach(i) == CASE i=1 -> IF same THEN Ids ELSE {1,2}
              [] i=2 -> IF same THEN {2,3,4} ELSE {2}
              [] i=4 /\ ~cycle -> {4}
              [] OTHER -> IF same THEN {2,3,4} ELSE {3,4}
Parity == Done => \A i \in Ids : needs[i] = UNION {Seed(j) : j \in Reach(i)}
\* Cost of context local.get operations along 1->2 and 3->4, once each.
Report == Done =>
    Measure("request-context","ops",2*Cardinality(Both),Cardinality(needs[2])+Cardinality(needs[4]),
            <<Bit(same),Bit(cycle)>> \o [i \in Ids |-> Bit(i \in services)])
====
