---- MODULE NativeExceptionEncoding ----
EXTENDS Naturals, FiniteSets
CONSTANT Fault
VARIABLES chosen, phase, slots, observed, separate
vars == <<chosen, phase, slots, observed, separate>>

Rows == 0..2
Mode(i) == i * 4
Pointer(i) == i + 10
Frozen(i) == i = 2
Values(i) == [mode |-> Mode(i), pointer |-> Pointer(i), frozen |-> Frozen(i)]
Writes == {Mode(i) : i \in Rows}
Bound == IF Fault = "early-bound" THEN {0} ELSE Writes
Narrow(mode) == IF mode \in Bound THEN mode ELSE CHOOSE item \in Bound : TRUE

Init ==
    /\ chosen \in Rows /\ phase = 0 /\ separate = FALSE
    /\ slots = Values(0) /\ observed = Values(0)

Arrive ==
    /\ phase = 0 /\ phase' = 1
    /\ separate' = Frozen(chosen)
    /\ slots' = [Values(chosen) EXCEPT
                   !.pointer = IF Fault = "new-identity" THEN 99 ELSE @,
                   !.frozen = IF Fault = "drop-freeze" THEN FALSE ELSE @]
    /\ UNCHANGED <<chosen, observed>>

Resume ==
    /\ phase = 1 /\ phase' = 2
    /\ observed' = [slots EXCEPT !.mode = Narrow(@)]
    /\ UNCHANGED <<chosen, slots, separate>>

Done == /\ phase = 2 /\ UNCHANGED vars
Next == Arrive \/ Resume \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 2 => observed = Values(chosen) /\ separate = Frozen(chosen)
EventuallyDone == <>(phase = 2)
====
