---- MODULE NativeIndexLayout ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* One rooted private call graph. 1 and 2 have the same body. A pinned
\* function may have its identity observed, even with an identical body.
\* Function 3 is dead. Local IDs here are relative to an import prefix.
VARIABLES pinned, base, uses, live, done
vars == <<pinned,base,uses,live,done>>
Init == /\ pinned \in BOOLEAN /\ base \in {0,126,127}
        /\ uses \in [1..3 -> 1..3] /\ live = {0} /\ done = FALSE
Canon(i) == IF i = 2 /\ (~pinned \/ Fault = "merge-root") THEN 1 ELSE i
Targets == {Canon(1),Canon(2),4}
Step ==
    /\ ~done
    /\ live' = (live \cup (IF Fault = "lost-edge" THEN Targets \ {4} ELSE Targets))
    /\ done' = (live = live')
    /\ UNCHANGED <<pinned,base,uses>>
Next == Step \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Target(j) == <<1,2,4>>[j]
Weight(i) == (IF Canon(1)=i THEN uses[1] ELSE 0)
           + (IF Canon(2)=i THEN uses[2] ELSE 0) + (IF i=4 THEN uses[3] ELSE 0)
Earlier(j,i) == IF Fault = "cold-first" THEN j<i
                ELSE Weight(j)>Weight(i) \/ (Weight(j)=Weight(i) /\ j<i)
Index(i) == base + Cardinality({j \in live : Earlier(j,i)})
Map(j) == Index(Canon(Target(j)))
Body(i) == IF i=2 THEN 1 ELSE i
Parity == done =>
    /\ Targets \subseteq live /\ 3 \notin live
    /\ (pinned => Map(1) # Map(2))
    /\ \A j \in 1..3 : \E i \in live : Index(i)=Map(j) /\ Body(i)=Body(Target(j))
Sorted == done => \A i,j \in live : Weight(i)>Weight(j) => Index(i)<Index(j)
Old(j) == uses[j]*Uleb(base+Target(j))
New(j) == uses[j]*Uleb(Map(j))
IndexBound == done => New(1)+New(2)+New(3) <= Old(1)+Old(2)+Old(3)
Report == done =>
    LET f == <<Bit(pinned),base>> \o uses
    IN /\ Measure("canonical-functions","bodies",5,Cardinality(live),f)
       /\ Measure("hot-indices","operand-bytes",Old(1)+Old(2)+Old(3),New(1)+New(2)+New(3),f)
====
