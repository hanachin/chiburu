---- MODULE NativeSnapshotInterval ----
EXTENDS Integers
CONSTANT Fault
VARIABLES input, source, snapshot, phase, narrowed, interval
Vars == <<input, source, snapshot, phase, narrowed, interval>>

\* The optional value is a character index, with -1 standing for nil.
\* The producer may have no integer interval. Capture preserves both the
\* identity of the evaluated value and any proof about its integer arm.
Values == {-1, 0, 1, 2, 3}
Inputs ==
    {i \in [value: Values, replacement: Values, bound: 0..3, known: BOOLEAN] :
         ~i.known \/ i.value <= i.bound}
SourceInterval == IF input.known /\ input.value # -1 THEN 0..input.bound ELSE {}

Init == /\ input \in Inputs /\ source = input.value /\ snapshot = -1
        /\ phase = "capture" /\ narrowed = FALSE /\ interval = {}

Capture ==
    /\ phase = "capture" /\ phase' = "refine"
    /\ snapshot' = source
    /\ source' = input.replacement
    /\ UNCHANGED <<input, narrowed, interval>>

Refine ==
    /\ phase = "refine" /\ phase' = "observe"
    /\ narrowed' = IF Fault = "read-replacement" THEN source # -1 ELSE snapshot # -1
    /\ UNCHANGED <<input, source, snapshot, interval>>

Observe ==
    /\ phase = "observe" /\ phase' = "done"
    /\ interval' =
        IF (narrowed \/ Fault = "allow-nil") /\ (input.known \/ Fault = "invent-bound")
            /\ Fault # "drop-source-bound"
        THEN 0..input.bound
        ELSE {}
    /\ UNCHANGED <<input, source, snapshot, narrowed>>

Next == Capture \/ Refine \/ Observe \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity ==
    /\ (phase \in {"observe", "done"} => narrowed = (input.value # -1))
    /\ (phase = "done" => interval = SourceInterval)
EventuallyDone == <>(phase = "done")
====
