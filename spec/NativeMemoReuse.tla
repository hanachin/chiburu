---- MODULE NativeMemoReuse ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* A zero result is cached only when the memo uses a separate flag.
\* A single syntactic site in a loop is not a single execution.
VARIABLES separate,loop,exclusive,first,phase
vars == <<separate,loop,exclusive,first,phase>>
Init == /\ separate \in BOOLEAN /\ loop \in BOOLEAN /\ exclusive \in BOOLEAN
        /\ first \in 0..1 /\ phase="place"
Next == \/ /\ phase="place" /\ phase'="run" /\ UNCHANGED <<separate,loop,exclusive,first>>
        \/ (phase="run" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(phase="run")
Once == exclusive /\ (~loop \/ Fault="loop")
Count == IF loop THEN 3 ELSE IF exclusive THEN 1 ELSE 2
Reuse == ~Once /\ (separate \/ Fault="nil")
\* Each invocation of the payload is observable. After a first nil
\* a second computation can return a nonzero value.
OldCalls == IF Count>1 /\ ~separate /\ first=0 THEN 2 ELSE 1
NewCalls == IF Once THEN Count ELSE IF Reuse THEN 1 ELSE OldCalls
Parity == phase="run" => NewCalls=OldCalls
Report == phase="run" =>
    LET f == <<Bit(separate),Bit(loop),Bit(exclusive),first>>
    IN /\ Measure("memo-guard","guard-tests",Count,IF Once \/ Reuse THEN 0 ELSE Count,f)
       /\ Measure("memo-transport","forwarded-values",0,IF Reuse THEN Count-1 ELSE 0,f)
====
