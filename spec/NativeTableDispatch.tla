---- MODULE NativeTableDispatch ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* A dense br_table dispatcher with the selector removed from the
\* arguments. An adjacent table belonging to another group is reachable
\* only if the unsigned range check is omitted.
VARIABLES arms,first,args,index,done
vars == <<arms,first,args,index,done>>
Init == /\ arms \in {2,4,12} /\ first \in {0,4} /\ args \in 0..2
        /\ index \in 0..(arms+1) /\ done = FALSE
Next == \/ /\ ~done /\ done' = TRUE /\ UNCHANGED <<arms,first,args,index>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Hit == index < arms
Target(i) == <<i+1, [j \in 1..args |-> j]>>
Table == [j \in 0..(first+arms+1) |->
          IF j<first THEN Target(20+j) ELSE Target(j-first)]
Before == IF Hit THEN Target(index) ELSE <<>>
After == IF Hit \/ Fault = "no-bound"
         THEN Table[IF Fault = "no-base" THEN index ELSE first+index] ELSE <<>>
Parity == done => Before = After
\* Local declarations, blocks, selector, br_table including default,
\* end/get*/call/return per arm, then end/unreachable/end.
Original == 1+2*(arms+1)+2+2+arms+1+arms*(4+2*args)+3
Indirect == 1+2+Lit(arms)+1+2+1+1+2*args+2+Bit(first>0)*(Lit(first)+1)+3+1
Report == done /\ Indirect+arms < Original =>
    Pair("table-dispatch",Original,Indirect+arms,
         IF Hit THEN 4+args ELSE 3, IF Hit THEN 6+args+2*Bit(first>0) ELSE 5,
         <<arms,first,args,index>>)
====
