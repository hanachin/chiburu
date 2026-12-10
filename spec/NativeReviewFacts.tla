---- MODULE NativeReviewFacts ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES observed, current, steps, changed, result
Vars == <<observed, current, steps, changed, result>>

Atoms == {1, 2}
Inputs == {<<>>, <<1>>, <<1, 1>>, <<1, 2>>, <<2, 1>>}
Init ==
    /\ observed \in SUBSET Atoms /\ current = observed
    /\ steps \in Inputs /\ changed = FALSE /\ result = <<>>
Publish ==
    /\ ~changed /\ result = <<>>
    /\ current' \in SUBSET Atoms /\ changed' = TRUE
    /\ UNCHANGED <<observed, steps, result>>
Read ==
    /\ result = <<>>
    /\ result' = <<IF Fault = "reuse-stale-key" THEN TRUE ELSE current = observed,
                   IF Fault = "drop-repeat" /\ steps = <<1, 1>> THEN <<1>> ELSE steps>>
    /\ UNCHANGED <<observed, current, steps, changed>>
Done == /\ result # <<>> /\ UNCHANGED Vars
Spec == Init /\ [][Publish \/ Read \/ Done]_Vars /\ WF_Vars(Read)
Parity == result = <<>> \/ result = <<current = observed, steps>>
EventuallyDone == <>(result # <<>>)
====
