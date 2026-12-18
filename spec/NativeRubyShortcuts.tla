---- MODULE NativeRubyShortcuts ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* empty_iteration walks the full traversal; guarded_call joins the
\* two false continuations only when the predicate probe has no effects.
VARIABLES arrays,changed,condition,result,effect,done
vars == <<arrays,changed,condition,result,effect,done>>
Init == /\ arrays \in [1..3 -> 0..1] /\ changed \in BOOLEAN
        /\ condition \in BOOLEAN /\ result \in BOOLEAN /\ effect \in BOOLEAN /\ done=FALSE
Next == \/ /\ ~done /\ done'=TRUE /\ UNCHANGED <<arrays,changed,condition,result,effect>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Empty == /\ (Fault="override" \/ ~changed)
         /\ \A i \in 1..(IF Fault="first" THEN 1 ELSE 3) : arrays[i]=0
Calls == arrays[1]+arrays[2]+arrays[3]+Bit(changed)
Join == ~effect \/ Fault="impure"
Reference == <<condition /\ result,Bit(condition /\ effect)>>
Shared == IF Join THEN <<condition /\ result,0>> ELSE Reference
Parity == done =>
    /\ (Empty => Calls=0)
    /\ Shared=Reference
Report == done =>
    /\ Measure("empty-each","runtime-traversals",3,IF Empty THEN 0 ELSE 3,arrays \o <<Bit(changed)>>)
    /\ Measure("guarded-splat","false-continuations",2,IF Join THEN 1 ELSE 2,<<Bit(effect)>>)
====
