---- MODULE NativeContinuationSlots ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES input, phase, shared, observation
Vars == <<input, phase, shared, observation>>

\* Each lowered continuation has two named scratch slots. The model
\* abstracts transitive direct-call closure, lexical control and type/body
\* equality as separate conditions on canonicalization.
Cases == {"private", "other-reader", "open-call", "conditional",
          "read-before-write", "different-body", "protected", "positional"}
Inputs == [scenario: Cases, path: 1..2, first: 1..2, second: 3..4]
Safe == input.scenario = "private"
Reference(i) ==
    LET a == IF i.scenario = "read-before-write" THEN i.path + 4 ELSE i.first
        b == IF i.scenario = "different-body" /\ i.path = 2 THEN i.second + 1 ELSE i.second
    IN <<a, b, IF i.scenario = "other-reader" /\ i.path = 2 THEN i.second ELSE 0>>

Init == /\ input \in Inputs /\ phase = "choose"
        /\ shared = FALSE /\ observation = <<>>

Choose ==
    /\ phase = "choose" /\ phase' = "execute"
    /\ shared' =
        (Safe \/ (Fault = "allow-external-reader" /\ input.scenario = "other-reader")
             \/ (Fault = "allow-open-call" /\ input.scenario = "open-call")
             \/ (Fault = "allow-branch" /\ input.scenario = "conditional")
             \/ (Fault = "allow-early-read" /\ input.scenario = "read-before-write")
             \/ (Fault = "ignore-body" /\ input.scenario = "different-body")
             \/ (Fault = "ignore-protection" /\ input.scenario = "protected")
             \/ (Fault = "ignore-positional" /\ input.scenario = "positional"))
    /\ UNCHANGED <<input, observation>>

Execute ==
    /\ phase = "execute" /\ phase' = "done"
    /\ observation' = IF ~shared THEN Reference(input)
                          ELSE <<IF Fault = "conflate-slots" THEN input.second ELSE input.first,
                                  input.second, 0>>
    /\ UNCHANGED <<input, shared>>

Next == Choose \/ Execute \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ (shared => Safe)
          /\ (phase = "done" => observation = Reference(input))
EventuallyDone == <>(phase = "done")
====
