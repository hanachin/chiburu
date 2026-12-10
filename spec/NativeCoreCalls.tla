---- MODULE NativeCoreCalls ----
EXTENDS Integers
CONSTANT Fault
VARIABLES link, source, target, compatible, channels, override, phase, result
Vars == <<link, source, target, compatible, channels, override, phase, result>>
Init == /\ link \in {"plain", "fixed", "primitive"}
        /\ source \in BOOLEAN /\ target \in BOOLEAN /\ compatible \in BOOLEAN
        /\ channels \in BOOLEAN /\ override \in BOOLEAN
        /\ phase = "entry" /\ result = "pending"

Expected == CASE link = "plain" -> IF override THEN "override" ELSE "ordinary"
              [] ~source \/ ~channels -> "refused"
              [] link = "fixed" -> IF ~target THEN "refused"
                                   ELSE IF compatible THEN "fixed" ELSE "type-error"
              [] override -> "refused"
              [] OTHER -> "primitive"

Dispatch ==
    /\ phase = "entry" /\ phase' = "done"
    /\ result' =
        CASE link = "plain" -> IF override THEN "override" ELSE "ordinary"
          [] (~source /\ Fault # "unverified-source") \/ (~channels /\ Fault # "channels") -> "refused"
          [] link = "fixed" -> IF ~target /\ Fault # "changed-target" THEN "refused"
                               ELSE IF compatible \/ Fault = "receiver-class" THEN "fixed" ELSE "type-error"
          [] override /\ Fault # "overridden-primitive" -> "refused"
          [] OTHER -> "primitive"
    /\ UNCHANGED <<link, source, target, compatible, channels, override>>
Next == Dispatch \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => result = Expected
EventuallyDone == <>(phase = "done")
====
