---- MODULE NativeRegexpMetadata ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES kind, host, phase, actual
vars == <<kind,host,phase,actual>>
Kinds == {"duplicate", "property", "named-and-unnamed", "posix"}
Init == /\ kind \in Kinds /\ host \in {"ok","error","mismatch"}
        /\ phase = 0 /\ actual = <<>>
ExpectedShape(k) == CASE k = "duplicate" -> <<0,1,2,3>>
                      [] k = "property" -> <<16,1>>
                      [] k = "posix" -> <<0,1>>
                      [] OTHER -> <<0,1>>
Shape(k) == CASE k = "duplicate" /\ Fault = "lose-order" -> <<0,2,1,3>>
              [] k = "property" /\ Fault = "lose-fixed-mode" -> <<0,1>>
              [] k = "posix" /\ Fault = "confuse-posix-property" -> <<16,1>>
              [] k = "named-and-unnamed" /\ Fault = "count-unnamed" -> <<0,2>>
              [] OTHER -> ExpectedShape(k)
Expected == IF host = "ok" THEN ExpectedShape(kind) ELSE <<host>>
Run == /\ phase = 0 /\ phase' = 1
       /\ actual' = IF host = "ok" \/ (host = "mismatch" /\ Fault = "trust-reply")
                     THEN Shape(kind) ELSE <<host>>
       /\ UNCHANGED <<kind,host>>
Done == /\ phase = 1 /\ UNCHANGED vars
Next == Run \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 1 => actual = Expected
EventuallyDone == <>(phase = 1)
====
