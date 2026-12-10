---- MODULE NativeNumeric ----
EXTENDS Integers, TLC
CONSTANT Fault
VARIABLES initial, source, saved, measured, literal, interval, phase
vars == <<initial, source, saved, measured, literal, interval, phase>>
Clamp(x) == IF x < -8 THEN -8 ELSE IF x > 8 THEN 8 ELSE x
Init ==
    /\ initial \in -10..10 /\ source = initial
    /\ literal \in -7..7 /\ saved = 0 /\ measured = FALSE
    /\ interval = -10..10 /\ phase = 0
Capture ==
    /\ phase = 0 /\ saved' = source /\ phase' = 1
    /\ UNCHANGED <<initial, source, measured, literal, interval>>
Replace ==
    /\ phase = 1 /\ source' = -source /\ phase' = 2
    /\ UNCHANGED <<initial, saved, measured, literal, interval>>
Observe ==
    /\ phase = 2 /\ phase' = 3
    /\ LET x == Clamp(IF Fault = "read-replaced" THEN source ELSE saved)
       IN measured' = (IF Fault = "invert-comparison" THEN x > literal ELSE x < literal)
    /\ interval' = IF Fault = "reverse-bound"
                   THEN {x \in interval : (x < literal) # measured'}
                   ELSE {x \in interval : (x < literal) = measured'}
    /\ UNCHANGED <<initial, source, saved, literal>>
Done == /\ phase = 3 /\ UNCHANGED vars
Next == Capture \/ Replace \/ Observe \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 3 => measured = (initial < literal) /\ initial \in interval
EventuallyDone == <>(phase = 3)
====
