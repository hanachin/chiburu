---- MODULE NativeFixedAccess ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* request_gc::plan_accesses. Forward address, optional store value,
\* constant offset and state to a generic memory helper.
VARIABLES offset, store, sites, index, fixed
vars == <<offset,store,sites,index,fixed>>
Init == /\ offset \in {0,63,64,8192} /\ store \in BOOLEAN /\ sites \in {11,12,20}
        /\ index \in {127,128} /\ fixed=0
Plan == sites>=12 /\ (index<128 \/ Fault="wide")
Done == fixed#0
Next == \/ /\ ~Done /\ fixed'=IF Plan THEN 1 ELSE 2
           /\ UNCHANGED <<offset,store,sites,index>>
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Call(v,d) == <<9>> \o (IF v THEN <<42>> ELSE <<>>) \o <<d,1>>
Parity == fixed=1 =>
    /\ index<128
    /\ Call(store /\ Fault#"drop",IF Fault="offset" THEN 0 ELSE offset)=Call(store,offset)
\* Only changed code and the new function entry. Assume a shared
\* signature and one-byte indices for the generic call and locals.
Report == fixed=1 =>
    LET gets == 2+Bit(store)
        definition == 4+2*gets+Lit(offset)+2
    IN Pair("fixed-access",sites*(4+Lit(offset)),sites*4+definition,
            3,2+gets+2,<<offset,Bit(store),sites,index>>)
====
