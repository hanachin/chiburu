---- MODULE NativeHashIterationEffects ----
EXTENDS Naturals
CONSTANT Fault
VARIABLES scenario, phase, formalAlias, accepted
vars == <<scenario, phase, formalAlias, accepted>>
Cases == 0..8
\* Aliasing write, same-class other argument, fresh copy, current key,
\* unrelated key, and an unknown receiver in a native body.
\* The returned Array carries a Hash argument through return or throw.
\* Cases 6 and 7 bind the same summary to different actual arguments.
\* Case 8 has disagreeing exits and must retain possible aliasing.
ReturnSlots(c) == IF c = 8 THEN {0, 1} ELSE {0}
Actual(c, slot) == IF c = 7 \/ (c = 8 /\ slot = 0) THEN "other" ELSE "iterated"
BoundAlias(c) ==
    LET slots == IF Fault = "keep-one-exit" THEN {0} ELSE ReturnSlots(c)
        origins == {Actual(c, slot) : slot \in slots}
    IN CASE Fault = "fresh-returned-argument" -> FALSE
         [] Fault = "forget-argument-binding" -> TRUE
         [] OTHER -> "iterated" \in origins
RubyAdmits(c) == c \in {1, 2, 3, 7}
Init == /\ scenario \in Cases /\ phase = 0 /\ formalAlias = FALSE /\ accepted = FALSE
Bind ==
    /\ phase = 0 /\ phase' = 1
    /\ formalAlias' = CASE scenario \in 6..8 -> BoundAlias(scenario)
                       [] Fault = "ignore-argument" /\ scenario = 0 -> FALSE
                       [] OTHER -> scenario \in {0, 3, 4, 5}
    /\ UNCHANGED <<scenario, accepted>>
Check ==
    /\ phase = 1 /\ phase' = 2
    /\ accepted' = (~formalAlias \/ scenario = 3
                     \/ (Fault = "ignore-key" /\ scenario = 4)
                     \/ (Fault = "ignore-unknown" /\ scenario = 5))
    /\ UNCHANGED <<scenario, formalAlias>>
Done == /\ phase = 2 /\ UNCHANGED vars
Next == Bind \/ Check \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 2 => accepted = RubyAdmits(scenario)
EventuallyDone == <>(phase = 2)
====
