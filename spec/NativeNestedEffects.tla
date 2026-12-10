---- MODULE NativeNestedEffects ----
EXTENDS Sequences
CONSTANT Fault
VARIABLES outer, inner, fails, log, phase
Vars == <<outer, inner, fails, log, phase>>

First == IF outer THEN (IF inner THEN "inner-present" ELSE "inner-missing") ELSE "outer-no"
Init == /\ outer \in BOOLEAN /\ inner \in BOOLEAN /\ fails \in BOOLEAN
        /\ log = <<>> /\ phase = "branch"
Branch ==
    /\ phase = "branch"
    /\ log' = <<IF Fault = "drop-inner" /\ outer THEN "outer-no" ELSE First>>
    /\ phase' = IF fails /\ Fault # "resume-failure" THEN "done" ELSE "join"
    /\ UNCHANGED <<outer, inner, fails>>
Join ==
    /\ phase = "join"
    /\ log' = Append(log, "marker")
    /\ phase' = "tail"
    /\ UNCHANGED <<outer, inner, fails>>
Finish ==
    /\ phase = "tail"
    /\ log' = IF Fault = "duplicate-tail" THEN log \o <<"tail", "tail">>
               ELSE Append(log, "tail")
    /\ phase' = "done"
    /\ UNCHANGED <<outer, inner, fails>>
Next == Branch \/ Join \/ Finish \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" =>
    log = (IF fails THEN <<First>> ELSE <<First, "marker", "tail">>)
EventuallyDone == <>(phase = "done")
====
