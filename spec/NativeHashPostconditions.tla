---- MODULE NativeHashPostconditions ----
EXTENDS Naturals
CONSTANT Fault
VARIABLES scenario, phase, normal, known
vars == <<scenario, phase, normal, known>>
Cases == 0..5
\* Two normal writes, one missing write, exceptional write only, write
\* before a possible aliasing overwrite, loop-only write, guaranteed write.
NormalWrite(c) == c \in {0,5}
Init == /\ scenario \in Cases /\ phase = 0 /\ normal = FALSE /\ known = FALSE
Analyze == /\ phase = 0 /\ phase' = 1 /\ normal' = NormalWrite(scenario)
           /\ UNCHANGED <<scenario, known>>
Call == /\ phase = 1 /\ phase' = 2
        /\ known' = (normal \/ (scenario = 2 /\ Fault = "error-write")
                            \/ (scenario = 3 /\ Fault = "ignore-alias")
                            \/ (scenario = 4 /\ Fault = "ignore-loop-bypass"))
        /\ UNCHANGED <<scenario, normal>>
Done == /\ phase = 2 /\ UNCHANGED vars
Next == Analyze \/ Call \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 2 => known = NormalWrite(scenario)
EventuallyDone == <>(phase = 2)
====
