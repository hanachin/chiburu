---- MODULE NativeExceptionJoin ----
EXTENDS Naturals
CONSTANT Fault
VARIABLES edge, phase, message, trace, effect, route
vars == <<edge, phase, message, trace, effect, route>>
Class(e) == e % 2
Trace(e) == e + 10
Init ==
    /\ edge \in 0..3 /\ phase = 0 /\ message = 4 /\ trace = 4
    /\ effect = 4 /\ route = 4
Arrive ==
    /\ phase = 0 /\ phase' = 1 /\ effect' = edge
    /\ UNCHANGED <<edge, message, trace, route>>
Assign ==
    /\ phase = 1 /\ phase' = 2 /\ message' = edge
    /\ trace' = IF Fault = "cross-trace" THEN Trace((edge+1)%4) ELSE Trace(edge)
    /\ route' = IF Fault = "drop-partition" THEN 0 ELSE Class(edge)
    /\ effect' = IF Fault = "drop-effect" THEN 4 ELSE effect
    /\ UNCHANGED edge
Resume == /\ phase = 2 /\ UNCHANGED vars
Next == Arrive \/ Assign \/ Resume
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 2 => message = edge /\ trace = Trace(edge) /\ effect = edge /\ route = Class(edge)
EventuallyDone == <>(phase = 2)
====
