---- MODULE NativeCfgTails ----
EXTENDS Naturals
CONSTANT Fault
VARIABLES scenario, path, phase, shared, result
vars == <<scenario,path,phase,shared,result>>
Cases == 0..3
\* Closed matching suffix, unmatched instructions, incoming operand,
\* lexical transfer in an arm.
Expected(c,p) == 7 + c + p
Init == /\ scenario \in Cases /\ path \in 0..1 /\ phase = 0
        /\ shared = FALSE /\ result = 0
Choose == /\ phase = 0 /\ phase' = 1
          /\ shared' = (scenario = 0 \/ (scenario = 1 /\ Fault = "ignore-code")
                                  \/ (scenario = 2 /\ Fault = "ignore-stack")
                                  \/ (scenario = 3 /\ Fault = "ignore-label"))
          /\ UNCHANGED <<scenario,path,result>>
Run == /\ phase = 1 /\ phase' = 2
       /\ result' = IF shared /\ scenario # 0 THEN 0 ELSE Expected(scenario,path)
       /\ UNCHANGED <<scenario,path,shared>>
Done == /\ phase = 2 /\ UNCHANGED vars
Next == Choose \/ Run \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 2 => result = Expected(scenario,path)
EventuallyDone == <>(phase = 2)
====
