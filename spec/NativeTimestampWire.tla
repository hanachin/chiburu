---------------------------- MODULE NativeTimestampWire ----------------------------
EXTENDS Integers, FiniteSets
CONSTANT Fault
VARIABLES operation, status, span, width, fields, utf8, checked
vars == <<operation, status, span, width, fields, utf8, checked>>

Operations == {"now", "offset", "dst", "format"}
Width == CASE operation = "now" -> 12
           [] operation \in {"offset", "dst"} -> 4
           [] OTHER -> 7
Outer == status \in 0..1 /\ span
Success == Outer /\ status = 0 /\ width = Width /\ fields
           /\ (operation = "format" => utf8)
HostError == Outer /\ status = 1

Init == /\ operation \in Operations /\ status \in 0..2 /\ span \in BOOLEAN
        /\ width \in {0, 4, 7, 12, 20} /\ fields \in BOOLEAN /\ utf8 \in BOOLEAN
        /\ checked = "pending"

Check == /\ checked = "pending"
         /\ checked' =
            IF status = 1 /\ (span \/ Fault = "skip-span") THEN "error"
            ELSE IF (span \/ Fault = "skip-span") /\ status = 0
                 /\ (width = Width \/ Fault = "skip-width")
                 /\ (fields \/ Fault = "skip-fields")
                 /\ (operation # "format" \/ utf8 \/ Fault = "skip-utf8")
              THEN "ok" ELSE "reject"
         /\ UNCHANGED <<operation, status, span, width, fields, utf8>>

Spec == Init /\ [][Check]_vars
Agreement == checked = "pending" \/
    ((checked = "ok") = Success /\ (checked = "error") = HostError)
====================================================================================
