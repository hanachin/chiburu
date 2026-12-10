---- MODULE NativeDirectConstants ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES name, phase, actual
vars == <<name,phase,actual>>
Cases == {"direct","inherited","autoload","missing","nil","override"}
Init == /\ name \in Cases /\ phase = 0 /\ actual = ""
Expected(n) == CASE n = "direct" -> "value"
                 [] n = "autoload" -> "refuse"
                 [] n = "nil" -> "unproven"
                 [] n = "override" -> "dispatch"
                 [] OTHER -> "NameError"
Result(n) == CASE n = "inherited" /\ Fault = "allow-inherited" -> "value"
               [] n = "autoload" /\ Fault = "assume-loaded" -> "value"
               [] n = "nil" /\ Fault = "assume-capture-present" -> "NameError"
               [] n = "override" /\ Fault = "ignore-override" -> "NameError"
               [] OTHER -> Expected(n)
Run == /\ phase = 0 /\ phase' = 1 /\ actual' = Result(name) /\ UNCHANGED name
Done == /\ phase = 1 /\ UNCHANGED vars
Next == Run \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 1 => actual = Expected(name)
EventuallyDone == <>(phase = 1)
====
