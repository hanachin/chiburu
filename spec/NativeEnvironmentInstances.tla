---- MODULE NativeEnvironmentInstances ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES scenario, phase, observation
vars == <<scenario, phase, observation>>
Cases == {"closed", "external", "noncanonical", "write", "rebind", "escape"}

Init == /\ scenario \in Cases /\ phase = 0 /\ observation = <<>>
Expected(c) == IF c = "closed" THEN <<TRUE, TRUE, TRUE, TRUE, TRUE>> ELSE <<"declined">>
CaptureAllowed == scenario \notin {"external", "noncanonical"}
CompletionAllowed == scenario \notin {"write", "rebind", "escape"}
Captured == CaptureAllowed
            \/ (scenario = "external" /\ Fault = "ignore-external")
            \/ (scenario = "noncanonical" /\ Fault = "ignore-resource")
Accepted == CompletionAllowed
            \/ (scenario = "write" /\ Fault = "ignore-write")
            \/ (scenario = "rebind" /\ Fault = "ignore-rebind")
            \/ (scenario = "escape" /\ Fault = "ignore-escape")

Bind ==
    LET refs == <<7, 9, 11, 13>>
        roots == <<refs[1], IF Fault = "duplicate-root" THEN 8 ELSE refs[1], refs[2]>>
        next == <<refs[2], IF Fault = "lose-cycle" THEN 0 ELSE refs[1]>>
        resource == IF Fault = "duplicate-resource" THEN 15 ELSE refs[3]
        identity == IF Fault = "lose-identity" THEN 1 ELSE refs[1]
    IN <<roots[1] = roots[2], next[1] = roots[3] /\ next[2] = roots[1],
         resource = refs[3], identity = roots[1], refs[2] = 9>>

Run == /\ phase = 0 /\ phase' = 1
       /\ observation' = IF Captured /\ Accepted THEN Bind ELSE <<"declined">>
       /\ UNCHANGED scenario
Done == /\ phase = 1 /\ UNCHANGED vars
Next == Run \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 1 => observation = Expected(scenario)
EventuallyDone == <>(phase = 1)
====
