---- MODULE NativeResidualRepresentation ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* A conditional String is copied at a join. An observer may run after
\* an alias write or a change to the slot which supplied the condition.
VARIABLES condition, changed, written, utf8, use, n, result, done
vars == <<condition, changed, written, utf8, use, n, result, done>>
Init ==
    /\ condition \in BOOLEAN /\ changed \in BOOLEAN /\ written \in BOOLEAN
    /\ utf8 \in BOOLEAN /\ use \in {"bytes", "width", "chars", "identity", "integer"}
    /\ n \in 1..2 /\ result = <<>> /\ done = FALSE

Bytes(b) == IF b THEN (IF utf8 THEN <<195,169>> ELSE <<49,50>>) ELSE <<>>
Current == IF written THEN <<88>> ELSE Bytes(condition)
Observe(s, fresh) ==
    CASE use = "identity" -> <<fresh>>
      [] use = "chars" /\ s = <<195,169>> -> <<1>>
      [] use \in {"width", "chars"} -> <<Len(s)>>
      [] OTHER -> s

\* The tiny integer machine accepts 0..3. The final result of 2*n-1
\* fits for both inputs, even when its intermediate product overflows.
Checked == IF 2*n > 3 THEN <<"overflow", 0>> ELSE <<"value", 2*n-1>>
Reference == IF use = "integer" THEN Checked ELSE Observe(Current, TRUE)
UseBytes ==
    /\ ~changed \/ Fault = "reread"
    /\ ~written \/ Fault = "ignore-write"
    /\ use # "identity" \/ Fault = "share"
    /\ use # "chars" \/ ~utf8 \/ Fault = "count-bytes"

Apply ==
    /\ ~done
    /\ LET raw == Bytes(condition # changed)
       IN result' = IF use = "integer"
                    THEN IF 2*n <= 3 \/ Fault = "final-only" THEN <<"value", 2*n-1>> ELSE Checked
                    ELSE IF UseBytes
                         THEN IF use = "chars" THEN <<Len(raw)>> ELSE Observe(raw, FALSE)
                         ELSE Observe(Current, TRUE)
    /\ done' = TRUE
    /\ UNCHANGED <<condition, changed, written, utf8, use, n>>

Next == Apply \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == done => result = Reference
EventuallyDone == <>done
====
