---- MODULE NativePartialAdmission ----
EXTENDS Naturals
CONSTANT Fault

\* The first visit to an arithmetic interval observes a projected input.
\* On the next visit the suffix may write a field changed by the caller.
\* Only work and dependencies in the verified prefix count toward replay.
VARIABLES first, input, sameContext, update, ops, conflict, suffix, representable, budget,
          done, probed, applied, result
facts == <<first, input, sameContext, update, ops, conflict, suffix, representable, budget>>
vars == <<facts, done, probed, applied, result>>

Init ==
    /\ first \in 0..1 /\ input \in 0..1
    /\ sameContext \in BOOLEAN /\ ops \in 2..3
    /\ update \in BOOLEAN /\ conflict \in BOOLEAN /\ suffix \in BOOLEAN
    /\ representable \in BOOLEAN /\ budget \in BOOLEAN
    /\ done = FALSE /\ probed = FALSE /\ applied = FALSE /\ result = <<>>

\* An input signature controls scheduling. A conflict means that an
\* observed field differs from the saved value used in the proof.
Run(n, changed) ==
    LET amount == n + (IF changed THEN 2 ELSE 1)
        field == IF update THEN amount ELSE 0
    IN <<amount, IF suffix THEN 3 ELSE field>>

Apply ==
    /\ ~done
    /\ LET repeat == (first = input \/ Fault = "ignore-input")
                      /\ (sameContext \/ Fault = "pool-contexts")
           candidate == update \/ (repeat /\ (ops > 2 \/ suffix))
           probe == candidate /\ (budget \/ Fault = "unbounded")
           allowed == /\ probe /\ (representable \/ Fault = "skip-proof")
                      /\ (update \/ ops > 2 \/ Fault = "credit-suffix")
                      /\ (~conflict \/ Fault = "ignore-access")
                      /\ (~suffix \/ Fault # "include-suffix")
       IN /\ probed' = probe /\ applied' = allowed
          /\ result' = IF allowed THEN Run(input, FALSE) ELSE Run(input, conflict)
    /\ done' = TRUE
    /\ UNCHANGED facts

Next == Apply \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == done =>
    /\ result = Run(input, conflict)
    /\ probed = (budget /\ (update \/ (sameContext /\ first = input /\ (ops > 2 \/ suffix))))
    /\ applied = (probed /\ (update \/ ops > 2) /\ representable /\ ~conflict)
EventuallyDone == <>done
====
