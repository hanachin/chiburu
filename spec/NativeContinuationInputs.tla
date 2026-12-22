---- MODULE NativeContinuationInputs ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* Two activations of one continuation. The owner exposes a nested rate.
\* The other operand is an opaque array, observed only after the next event.
\* Rate zero represents a missing field; a present nil is encoded as one.
VARIABLES rate, array, n, step, result, hits
vars == <<rate, array, n, step, result, hits>>

Init ==
    /\ rate \in [1..2 -> 0..2]
    /\ array \in [1..2 -> 1..2]
    /\ n \in [1..2 -> 0..1]
    /\ step = 1 /\ result = <<>> /\ hits = 0

Key(i) ==
    CASE Fault = "ignore-read" -> 0
      [] Fault = "missing-is-nil" -> IF rate[i] = 0 THEN 1 ELSE rate[i]
      [] Fault = "inspect-array" -> <<rate[i], array[i]>>
      [] OTHER -> rate[i]

\* A post-event write through the moved register must still be visible
\* through the original alias. Observe both array identities.
Observe(amount, target, alias) ==
    <<amount, target, IF target = alias THEN amount ELSE 0>>

Apply ==
    /\ step <= 2
    /\ LET hit == step = 2 /\ Key(1) = Key(step)
           known == IF hit THEN rate[1] ELSE rate[step]
           arg == IF hit /\ Fault = "reuse-argument" THEN n[1] ELSE n[step]
           carried == IF hit /\ Fault = "reuse-array" THEN array[1] ELSE array[step]
           target == IF Fault = "copy-array" THEN 3 ELSE carried
       IN /\ result' = Append(result, Observe(arg + known, target, array[step]))
          /\ hits' = hits + (IF hit THEN 1 ELSE 0)
    /\ step' = step + 1
    /\ UNCHANGED <<rate, array, n>>

Next == Apply \/ (step = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == /\ \A i \in 1..Len(result) :
                 result[i] = Observe(n[i] + rate[i], array[i], array[i])
          /\ (step = 3 => hits = (IF rate[1] = rate[2] THEN 1 ELSE 0))
EventuallyDone == <>(step = 3)
====
