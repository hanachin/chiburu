---- MODULE NativeExactResult ----
EXTENDS Sequences
CONSTANT Fault
VARIABLES exit, candidates, phase, result, trace, exact
Vars == <<exit, candidates, phase, result, trace, exact>>
Inputs == <<exit, candidates>>
Init == /\ exit \in {"left", "right", "error"}
        /\ candidates \in {<<"identity", "identity">>, <<"identity", "other">>}
        /\ phase = "entry" /\ result = "pending" /\ trace = <<>> /\ exact = FALSE
Expected == CASE exit = "left" -> candidates[1]
              [] exit = "right" -> candidates[2]
              [] OTHER -> "raised"
Select == /\ phase = "entry" /\ phase' = "body"
          /\ exact' = (candidates[1] = candidates[2] \/ Fault = "ignore-mixed")
          /\ UNCHANGED <<Inputs, result, trace>>
Execute == /\ phase = "body" /\ phase' = "done"
           /\ trace' = IF exact /\ Fault = "skip-body" THEN <<>> ELSE <<"effect">>
           /\ result' = CASE exit = "error" /\ Fault # "lose-error" -> "raised"
                           [] exact /\ Fault = "copy-identity" -> "copy"
                           [] exact -> candidates[1]
                           [] OTHER -> Expected
           /\ UNCHANGED <<Inputs, exact>>
Next == Select \/ Execute \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => result = Expected /\ trace = <<"effect">>
EventuallyDone == <>(phase = "done")
====
