---- MODULE NativeSlotAllocation ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* local_slots colors by conflict. large_locals assigns an interval
\* slot only after its previous end, separately for each numeric type.
\* A gap in a live set need not be usable by the interval allocator.
Ranges == {{0,1},{1,2},{2,3},{0,3},{1},{3}}
Keys == 1..3
VARIABLES uses,ty,method,order,next,map
vars == <<uses,ty,method,order,next,map>>
Lo(s) == CHOOSE i \in s : \A j \in s : i<=j
Hi(s) == CHOOSE i \in s : \A j \in s : i>=j
Init ==
    /\ uses \in [Keys -> Ranges] /\ ty \in {<<1,1,1>>,<<1,2,1>>}
    /\ method \in {"interval","conflict"}
    /\ order \in {p \in [Keys -> Keys] :
          Cardinality({p[i] : i \in Keys})=3 /\
          \A i,j \in Keys : i<j => (IF method="interval"
               THEN Lo(uses[p[i]]) <= Lo(uses[p[j]])
               ELSE Cardinality(uses[p[i]]) >= Cardinality(uses[p[j]]))}
    /\ next=1 /\ map = [i \in Keys |-> 0]
Conflict(i,j) ==
    \/ (Fault # "type" /\ ty[i]#ty[j])
    \/ IF method="interval" THEN
          IF Fault="endpoint" THEN Hi(uses[j])>Lo(uses[i]) ELSE Hi(uses[j])>=Lo(uses[i])
       ELSE (uses[i] \cap uses[j]) \ (IF Fault="zero" THEN {0} ELSE {}) # {}
Assign ==
    /\ next \in Keys
    /\ LET i == order[next]
           free == {k \in Keys : \A j \in Keys : map[j]=k => ~Conflict(i,j)}
       IN map'=[map EXCEPT ![i]=Lo(free)]
    /\ next'=next+1 /\ UNCHANGED <<uses,ty,order,method>>
Done == next=4
Next == Assign \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Parity == Done =>
    \A i,j \in Keys : i#j /\ map[i]=map[j] =>
       ty[i]=ty[j] /\ uses[i] \cap uses[j]={}
Report == Done => Measure(method,"local-slots",3,Cardinality({map[i] : i \in Keys}),map)
====
