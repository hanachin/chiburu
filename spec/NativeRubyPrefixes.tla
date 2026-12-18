---- MODULE NativeRubyPrefixes ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* call_prefix: ENTER jumps over defaults for supplied optionals.
\* hash_delegate_prefix: only a known hit can avoid conversion.
\* assignment_prefix: share a pure String computation and resume
\* the indexed assignment at the original receiver, even on errors.
VARIABLES argc,hit,receiver,changed,raises,done
vars == <<argc,hit,receiver,changed,raises,done>>
Init == /\ argc \in 1..3 /\ hit \in BOOLEAN /\ receiver \in {1,2}
        /\ changed \in BOOLEAN /\ raises \in BOOLEAN /\ done=FALSE
Next == \/ /\ ~done /\ done'=TRUE /\ UNCHANGED <<argc,hit,receiver,changed,raises>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Bound == [i \in 1..3 |-> IF i<=argc THEN 10+i ELSE i]
Jump == IF Fault="arity" THEN 1 ELSE argc
Regs == [i \in 1..3 |-> IF i<=Jump THEN 10+i ELSE i]
FastHit == (hit \/ Fault="miss") /\ ~changed
Shortcut == ~changed \/ Fault="mutation"
Trace(r,convert,mutate) ==
    <<Bit(mutate), IF raises THEN <<>> ELSE <<r,Bit(convert),Bound[1]>>, raises>>
Parity == done =>
    /\ Bound=Regs
    /\ Trace(receiver,~hit,changed)=
       Trace(IF Shortcut /\ Fault="receiver" THEN 1 ELSE receiver,~FastHit /\ ~hit,changed /\ ~Shortcut)
Report == done =>
    /\ Measure("call-prefix","entry-ops",1+3-argc,0,<<argc>>)
    /\ Measure("hash-delegate","lookup-prefixes",1,Bit(~FastHit),<<Bit(hit),Bit(changed)>>)
    /\ Measure("assignment-prefix","body-copies",2,IF Shortcut THEN 1 ELSE 2,<<Bit(changed)>>)
====
