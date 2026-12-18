---- MODULE NativeCallIndexUpdates ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* updates::apply re-indexes the changed callers. Keep multiplicity,
\* order, and references to unchanged targets.
Keys == 1..3
Edges(rows) == {<<i,j,rows[i][j]>> : i \in Keys, j \in 1..2}
VARIABLES rows,index,edit,done
vars == <<rows,index,edit,done>>
Init == /\ rows \in [Keys -> {<<1,2>>,<<2,2>>,<<3,1>>}]
        /\ index=Edges(rows) /\ edit \in Keys /\ done=FALSE
Apply ==
    /\ ~done /\ done'=TRUE
    /\ rows'=[rows EXCEPT ![edit] = <<2,2>>]
    /\ LET rest == {e \in index : e[1]#edit \/ Fault="stale"}
           fresh == {<<edit,j,rows'[edit][j]>> : j \in 1..(IF Fault="dedup" THEN 1 ELSE 2)}
       IN index' = rest \cup fresh
    /\ UNCHANGED edit
Next == Apply \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Parity == index=Edges(rows)
Report == done => Measure("index-update","sites-scanned",Cardinality(index),Len(rows[edit]),<<edit>>)
====
