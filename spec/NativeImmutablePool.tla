---- MODULE NativeImmutablePool ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* frame::pack_tables and frozen literal bytes. The prefix may contain
\* equal bytes but is reserved for writes. Headers are distinct objects.
Words == {<<0>>,<<0,1>>,<<1,2>>,<<2,1>>,<<0,1,2>>,<<0,1,0>>}
VARIABLES a,b,pool,pos,done
vars == <<a,b,pool,pos,done>>
Init == /\ a \in Words /\ b \in Words /\ Len(a)>=Len(b)
        /\ pool = <<0>> \o a /\ pos = 1 /\ done = FALSE
Start == IF Fault = "prefix" THEN 1 ELSE 2
Offsets == {j \in Start..(Len(pool)-Len(b)+1) : SubSeq(pool,j,j+Len(b)-1)=b}
Match == {n \in 0..(Len(b)-1) : SubSeq(a,Len(a)-n+1,Len(a))=SubSeq(b,1,n)}
Overlap == IF Fault = "overlap" THEN 1 ELSE CHOOSE n \in Match : \A m \in Match : n >= m
Pack ==
    /\ ~done /\ done'=TRUE
    /\ IF Offsets # {} THEN
           /\ pos' = CHOOSE j \in Offsets : \A i \in Offsets : j<=i
           /\ UNCHANGED pool
       ELSE /\ pos' = Len(pool)+1-Overlap
            /\ pool' = pool \o SubSeq(b,Overlap+1,Len(b))
    /\ UNCHANGED <<a,b>>
Next == Pack \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Parity == done =>
    /\ pos>1 /\ SubSeq(pool,2,1+Len(a))=a /\ SubSeq(pool,pos,pos+Len(b)-1)=b
    /\ Len(pool)<=1+Len(a)+Len(b)
Report == done => Measure("immutable-pool","data-bytes",Len(a)+Len(b),Len(pool)-1,<<Len(a)>> \o a \o b)
====
