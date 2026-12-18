---- MODULE NativePartialEvaluation ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* The saved receiver has two paths to the same settings object. A probe
\* observes rate, writes cache, and returns a fresh pair containing a
\* residual expression. Compare two invocations with independent inputs.
VARIABLES edit, quantity, step, actual, expected
vars == <<edit, quantity, step, actual, expected>>

Initial == [rate |-> 2, trace |-> 0, cache |-> 0]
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

\* Allocation identity is observable both within and between invocations.
Result(h, n, id, rate, raises) ==
    IF raises THEN <<"raised", h>>
    ELSE LET v == IF h.cache # 0 THEN h.cache ELSE rate * n
         IN <<id, id, v, [h EXCEPT !.cache = v]>>

Run ==
    /\ step \in 1..2
    /\ LET h == IF step = 1 THEN Initial ELSE Edit(Initial)
           changed == step = 2 /\ edit = "method"
           raises == step = 2 /\ edit = "raise"
           rate == IF changed THEN 5 ELSE h.rate
           reuse == /\ (h.rate = Initial.rate \/ Fault = "ignore-alias")
                    /\ (h.cache = Initial.cache \/ Fault = "ignore-write")
                    /\ (~changed \/ Fault = "ignore-dispatch")
                    /\ (~raises \/ Fault = "drop-raise")
           direct == Result(h, quantity[step], step, rate, raises)
           operand == IF Fault = "first-argument" THEN quantity[1] ELSE quantity[step]
           identity == IF Fault = "share-fresh" THEN 1 ELSE step
           replay == Result([h EXCEPT !.cache = 0], operand, identity, Initial.rate, FALSE)
       IN /\ actual' = Append(actual, IF reuse THEN replay ELSE direct)
          /\ expected' = Append(expected, direct)
    /\ step' = step + 1
    /\ UNCHANGED <<edit, quantity>>

Next == Run \/ (step = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == actual = expected
EventuallyDone == <>(step = 3)
====
