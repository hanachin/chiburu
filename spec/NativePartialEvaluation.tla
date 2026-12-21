---- MODULE NativePartialEvaluation ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* A prefix writes the cache, then either returns or calls a service twice.
\* The two paths to settings alias. Only the nonzero arm observes rate.
VARIABLES edit, quantity, step, actual, expected
vars == <<edit, quantity, step, actual, expected>>

Initial == [rate |-> 2, trace |-> 0, cache |-> 0, count |-> 0]
Init ==
    /\ edit \in {"none", "trace", "alias.rate", "cache", "method", "raise"}
    /\ quantity \in [1..2 -> 0..2]
    /\ step = 1
    /\ actual = <<>> /\ expected = <<>>

Edit(h) ==
    CASE edit = "trace" -> [h EXCEPT !.trace = 1]
      [] edit = "alias.rate" -> [h EXCEPT !.rate = 3]
      [] edit = "cache" -> [h EXCEPT !.cache = 7]
      [] OTHER -> h

\* The caller can observe allocation identity, writes before exceptions,
\* service order, and whether the short path performed any external read.
Direct(h, n, id, rate, raises) ==
    LET v == IF h.cache # 0 THEN h.cache ELSE IF n = 0 THEN 1 ELSE rate * n
        saved == [h EXCEPT !.cache = v, !.count = @ + 1]
    IN CASE n = 0 -> <<id, id, v, saved, <<>>>>
         [] raises -> <<"raised", saved, <<"first">>>>
         [] OTHER -> <<id, id, v, saved, <<"first", "second">>>>

Residual(h, n, id, raises) ==
    LET selected == IF n = 0 /\ Fault # "wrong-arm" THEN 1 ELSE Initial.rate * n
        saved == [h EXCEPT !.cache = selected, !.count = @ + (IF Fault = "repeat-prefix" THEN 2 ELSE 1)]
        events == IF Fault = "reverse-effects" THEN <<"second", "first">> ELSE <<"first", "second">>
    IN CASE n = 0 -> <<id, id, selected, saved, IF Fault = "speculate" THEN events ELSE <<>>>>
         [] raises /\ Fault # "drop-raise" -> <<"raised", saved, <<"first">>>>
         [] OTHER -> <<id, id, selected, saved, events>>

Run ==
    /\ step \in 1..2
    /\ LET h == IF step = 1 THEN Initial ELSE Edit(Initial)
           changed == step = 2 /\ edit = "method"
           raises == step = 2 /\ edit = "raise"
           rate == IF changed THEN 5 ELSE h.rate
           reuse == /\ (h.rate = Initial.rate \/ Fault = "ignore-alias")
                    /\ (h.cache = Initial.cache \/ Fault = "ignore-write")
                    /\ (~changed \/ Fault = "ignore-dispatch")
           direct == Direct(h, quantity[step], step, rate, raises)
           operand == IF Fault = "first-argument" THEN quantity[1] ELSE quantity[step]
           identity == IF Fault = "share-fresh" THEN 1 ELSE step
           replay == Residual(h, operand, identity, raises)
       IN /\ actual' = Append(actual, IF reuse THEN replay ELSE direct)
          /\ expected' = Append(expected, direct)
    /\ step' = step + 1
    /\ UNCHANGED <<edit, quantity>>

Next == Run \/ (step = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == actual = expected
EventuallyDone == <>(step = 3)
====
