---- MODULE NativeEmissionOutline ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES input, second, choice, result
Vars == <<input, second, choice, result>>

Init ==
    /\ input \in 0..2 /\ second \in 0..2 /\ choice \in BOOLEAN
    /\ result = <<>>

Expected ==
    IF choice
    THEN <<input + 1, input + second + 1, <<input, input + 1>>>>
    ELSE <<input, second, <<>>>>

Emit ==
    LET first == input + 1
        next == first + second
        calls == IF Fault = "swap-effects" THEN <<first, input>> ELSE <<input, first>>
        locals == IF Fault = "swap-writeback" THEN <<next, first>> ELSE <<first, next>>
    IN /\ result = <<>>
       /\ result' = IF choice \/ Fault = "ignore-condition"
                    THEN Append(locals, calls)
                    ELSE <<input, second, <<>>>>
       /\ UNCHANGED <<input, second, choice>>

Done == /\ result # <<>> /\ UNCHANGED Vars
Spec == Init /\ [][Emit \/ Done]_Vars /\ WF_Vars(Emit)
Parity == result = <<>> \/ result = Expected
EventuallyDone == <>(result # <<>>)
====
