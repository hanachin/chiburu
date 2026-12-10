---- MODULE NativeProjectionAdmission ----
EXTENDS Naturals, FiniteSets
CONSTANT Fault
VARIABLES fields, writeFields, ready, phase, result
vars == <<fields, writeFields, ready, phase, result>>

Init ==
    /\ fields = {} /\ writeFields = {} /\ ready = {}
    /\ phase = "probe" /\ result = "pending"

Discover ==
    /\ phase = "probe"
    /\ fields' = IF Fault = "omit-field" THEN {"root"} ELSE {"root", "child"}
    /\ writeFields' = {"result"}
    /\ phase' = "check"
    /\ UNCHANGED <<ready, result>>

Preflight ==
    /\ phase = "check"
    /\ ready' = IF Fault = "skip-callee" THEN {"root"} ELSE {"root", "child"}
    /\ phase' = "unstable"
    /\ UNCHANGED <<fields, writeFields, result>>

Restart ==
    /\ phase = "unstable" /\ Fault # "emit-unstable"
    /\ phase' = "stable" /\ UNCHANGED <<fields, writeFields, ready, result>>

Emit ==
    /\ phase = "stable" \/ (Fault = "emit-unstable" /\ phase = "unstable")
    /\ result' = phase
    /\ phase' = "done"
    /\ UNCHANGED <<fields, writeFields, ready>>

Done == /\ phase = "done" /\ UNCHANGED vars
Next == Discover \/ Preflight \/ Restart \/ Emit \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity ==
    result # "pending" => result = "stable" /\ fields = {"root", "child"}
        /\ ready = {"root", "child"} /\ writeFields = {"result"}
EventuallyDone == <>(phase = "done")
====
