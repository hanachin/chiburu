---- MODULE NativeHeapContributions ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* A stored mode, a flow edge and a bound observation are independent
\* set contributions. Even an already present effect belongs to its writer.
Facts == 1..3
VARIABLES old,current,body,changed,pinned,aborted,replayed,result,done
vars == <<old,current,body,changed,pinned,aborted,replayed,result,done>>
Init ==
    /\ old \in SUBSET Facts /\ current \in {{},{1},{2,3}}
    /\ body \in {{1},{1,2},{3},{1,2,3}}
    /\ changed \in BOOLEAN /\ pinned \in BOOLEAN /\ aborted \in BOOLEAN
    /\ result=current /\ replayed=FALSE /\ done=FALSE
Output == IF aborted THEN old ELSE old \cup body
Journal == IF Fault="delta" THEN Output \ old ELSE body
Replay ==
    /\ ~done
    /\ replayed'=(/\ (~pinned \/ Fault="mutable")
                  /\ (~aborted \/ Fault="rollback")
                  /\ (~changed \/ 3 \notin body \/ Fault="bound")
                  /\ old \cup Journal = Output)
    /\ result'=(IF replayed' THEN (IF Fault="inherit" THEN Output ELSE current \cup Journal)
                ELSE current)
    /\ done'=TRUE /\ UNCHANGED <<old,current,body,changed,pinned,aborted>>
Next == Replay \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Parity == done =>
    IF replayed THEN
       /\ ~pinned /\ ~(changed /\ 3 \in body)
       /\ result=(IF aborted THEN current ELSE current \cup body)
    ELSE result=current
Report == done => Measure("heap-contributions","solves",1,Bit(~replayed),
       <<Cardinality(old),Cardinality(body),Bit(changed),Bit(pinned),Bit(aborted)>>)
====
