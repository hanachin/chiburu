---- MODULE NativeDemandPropagation ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* projection_reads/callees.rs: a root calls a helper via a child,
\* the helper forwards a parameter, and the leaf can call the helper
\* back. Project demands onto one finite graph with stable object IDs.
Nodes == 1..3
Fields == {"read","write"}
VARIABLES child, other, recursive, access, pending, seen, reads, writes
vars == <<child,other,recursive,access,pending,seen,reads,writes>>
Init ==
    /\ child \in Nodes /\ other \in Nodes /\ recursive \in BOOLEAN
    /\ access \in SUBSET Fields
    /\ pending = {<<1,1>>,<<1,other>>} /\ seen = {}
    /\ reads = {} /\ writes = {}
Visit(t) ==
    LET obj == t[2]
        follow == CASE t[1]=1 -> {<<2,IF obj=1 THEN child ELSE obj>>}
                    [] t[1]=2 -> IF Fault="one-hop" THEN {} ELSE {<<3,obj>>}
                    [] recursive -> {<<2,obj>>}
                    [] OTHER -> {}
        atLeaf == t[1]=3
    IN /\ t \in pending /\ seen'=seen \cup {t}
       /\ pending' = ((pending \ {t}) \cup follow) \ seen'
       /\ reads' = IF atLeaf /\ "read" \in access THEN reads \cup {obj} ELSE reads
       /\ writes' = IF atLeaf /\ "write" \in access /\ Fault # "drop-write"
                    THEN writes \cup {IF Fault="alias" THEN child ELSE obj} ELSE writes
       /\ UNCHANGED <<child,other,recursive,access>>
Done == pending = {}
Next == (\E t \in pending : Visit(t)) \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Touched == {child,IF other=1 THEN child ELSE other}
Parity == Done =>
    /\ reads = (IF "read" \in access THEN Touched ELSE {})
    /\ writes = (IF "write" \in access THEN Touched ELSE {})
Bound == /\ pending \cap seen = {}
         /\ Cardinality(seen) <= 3*Cardinality(Nodes)
Report == Done => Measure("field-demand","field-slots",2*Cardinality(Nodes),
                           Cardinality(reads)+Cardinality(writes),
                           <<child,other,Bit(recursive),Cardinality(access)>>)
====
