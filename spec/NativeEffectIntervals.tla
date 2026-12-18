---- MODULE NativeEffectIntervals ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* A verified read, an opaque call, then a delete in the resumed frame.
\* The call can write through a different reference and can raise after
\* writing. Observations include key membership even when the value is nil.
VARIABLES pc, target, effect, frozen, override, direct, planned, fact
vars == <<pc, target, effect, frozen, override, direct, planned, fact>>
Values == {"absent", "nil", "value"}
Initial(v) == [table |-> [i \in 1..2 |-> v], trace |-> <<>>, exit |-> "normal"]

Init ==
    /\ pc = 1 /\ target \in 1..2 /\ effect \in {"none", "write", "raise"}
    /\ frozen \in BOOLEAN /\ override \in BOOLEAN
    /\ fact \in Values /\ direct = Initial(fact) /\ planned = direct

Call(s) ==
    LET t == IF effect = "none" THEN s ELSE [s EXCEPT !.table[target] = "value"]
    IN [t EXCEPT !.trace = Append(@, <<"call", s.table[1]>>),
                 !.exit = IF effect = "raise" THEN "raised" ELSE "normal"]

Delete(s) ==
    IF override THEN [s EXCEPT !.trace = Append(@, "override")]
    ELSE IF frozen THEN [s EXCEPT !.exit = "frozen"]
    ELSE [s EXCEPT !.table[1] = "absent",
                   !.trace = Append(@, IF s.table[1] = "value" THEN "value" ELSE "nil")]

Omit(s) == [s EXCEPT !.trace = Append(@, "nil")]
Fold(s, known) ==
    IF (known = "absent" \/ (Fault = "nil-is-missing" /\ known = "nil"))
        /\ (~frozen \/ Fault = "ignore-freeze")
        /\ (~override \/ Fault = "ignore-hook")
    THEN Omit(s) ELSE Delete(s)

Step ==
    /\ pc <= 2
    /\ IF pc = 1
       THEN /\ direct' = Call(direct)
            /\ planned' = IF Fault = "hoist" THEN Call(Delete(planned)) ELSE Call(planned)
            /\ fact' = IF effect # "none" /\ target = 1 /\ Fault # "ignore-alias"
                       THEN "unknown" ELSE fact
       ELSE /\ direct' = IF direct.exit = "raised" THEN direct ELSE Delete(direct)
            /\ planned' = IF planned.exit = "raised" /\ Fault # "resume-after-raise"
                          THEN planned ELSE Fold(planned, fact)
            /\ UNCHANGED fact
    /\ pc' = pc + 1
    /\ UNCHANGED <<target, effect, frozen, override>>

Next == Step \/ (pc = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(pc = 3)
Parity == direct = planned
====
