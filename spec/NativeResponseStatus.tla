---- MODULE NativeResponseStatus ----
EXTENDS Integers
CONSTANT Fault
VARIABLES input, output
Vars == <<input, output>>

Inputs == [status: {99, 100, 199, 200, 204, 304, 399},
           installed: SUBSET {204, 304, 399}, getter: {"normal", "overridden"}]
Status(i) == IF i.getter = "normal" THEN i.status ELSE 204
Source(i) ==
    LET status == Status(i)
        info == IF status >= 100 THEN status < 200 ELSE FALSE
        drop == status \in i.installed
    IN <<info, drop, IF info THEN TRUE ELSE drop>>
Projected(i) ==
    LET status == i.status
        info == status >= 100 /\
                (IF Fault = "include-upper-bound" THEN status <= 200 ELSE status < 200)
        drop == status \in (IF Fault = "stale-membership" THEN {204, 304} ELSE i.installed)
    IN <<info, drop, info \/ drop>>
Init == /\ input \in Inputs /\ output = <<>>
Evaluate ==
    /\ output = <<>>
    /\ output' = IF input.getter = "normal" \/ Fault = "ignore-override"
                 THEN Projected(input) ELSE Source(input)
    /\ UNCHANGED input
Done == /\ output # <<>> /\ UNCHANGED Vars
Spec == Init /\ [][Evaluate \/ Done]_Vars /\ WF_Vars(Evaluate)
Parity == output = <<>> \/ output = Source(input)
EventuallyDone == <>(output # <<>>)
====
