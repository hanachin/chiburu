---- MODULE NativeBoundaryEstimate ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* projection_reads::callees::sites computes the maximum on forward
\* paths, ignoring back edges. This is an estimate, not a safety proof.
Nodes == 1..6
Succ == <<{2,4},{3},{5},{5},{2,6},{}>>
Paths == {{1,2,3,5,6},{1,4,5,6}}
VARIABLES sends, common, pc, counts, best
vars == <<sends,common,pc,counts,best>>
Init == /\ sends \in SUBSET Nodes /\ common \in BOOLEAN
        /\ pc=1 /\ counts=[i \in Nodes |-> 0] /\ best=0
Max(x,y) == IF x>y THEN x ELSE y
Scan ==
   /\ pc \in Nodes
   /\ LET n == counts[pc]+Bit(pc \in sends)
      IN /\ counts' = [i \in Nodes |->
              IF i>pc /\ i \in Succ[pc] THEN
                  IF Fault="add-arms" THEN counts[i]+n ELSE Max(counts[i],n)
              ELSE counts[i]]
         /\ best'=Max(best,n)
   /\ pc'=pc+1 /\ UNCHANGED <<sends,common>>
Done == pc=7
Next == Scan \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Sites == IF common /\ best>0 /\ Fault # "first" THEN best-1 ELSE best
Oracle == {Cardinality(p \cap sends) : p \in Paths}
Longest == CHOOSE n \in Oracle : \A m \in Oracle : n>=m
Parity == Done => Sites = (IF common /\ Longest>0 THEN Longest-1 ELSE Longest)
\* Evaluate an opportunity after the first use. A single matching site
\* cannot meet the cost threshold. No input is excluded for its cost.
Estimate(d,a) == Sites>1 /\ (Sites-1)*d >= 32+Sites*a
Report == Done => \A decisions \in {8,16,32}, args \in {1,4} :
    LET cost == Sites*decisions
        estimated == IF Estimate(decisions,args) THEN decisions+32+Sites*args ELSE cost
    IN Measure("call-boundary","estimated-units",cost,estimated,
               <<Sites,decisions,args,Bit(common)>>)
====
