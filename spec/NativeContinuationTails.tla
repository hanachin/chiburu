---- MODULE NativeContinuationTails ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES scenario, path, input, phase, shared, observation
vars == <<scenario, path, input, phase, shared, observation>>

Cases == {"closed", "explicit-return", "operand", "label", "type", "different"}
Init == /\ scenario \in Cases /\ path \in 0..1 /\ input \in {-1, 0, 1}
        /\ phase = 0 /\ shared = FALSE /\ observation = <<>>
Choose == /\ phase = 0 /\ phase' = 1
          /\ shared' = (scenario \in {"closed", "explicit-return"}
                        \/ (scenario = "operand" /\ Fault = "ignore-operand")
                        \/ (scenario = "label" /\ Fault = "ignore-label")
                        \/ (scenario = "type" /\ Fault = "ignore-type")
                        \/ (scenario = "different" /\ Fault = "ignore-code"))
          /\ UNCHANGED <<scenario, path, input, observation>>
Prefix(p, x) == x + 2 * p
Original(c, p, x) ==
    LET a == Prefix(p, x)
        y == IF c = "different" /\ p = 1 THEN a - 1 ELSE a + 1
    IN <<a, y, 2 * y>>
Helper(x) == <<x, x + 1, 2 * (x + 1)>>
Run == /\ phase = 1 /\ phase' = 2
       /\ observation' =
             IF ~shared THEN Original(scenario, path, input)
             ELSE IF scenario \in {"operand", "type", "label"} THEN <<"invalid">>
             ELSE IF scenario = "explicit-return" /\ Fault = "omit-return"
                     THEN <<"extra-operand">>
             ELSE Helper(IF Fault = "omit-local" THEN 0 ELSE Prefix(path, input))
       /\ UNCHANGED <<scenario, path, input, shared>>
Done == /\ phase = 2 /\ UNCHANGED vars
Next == Choose \/ Run \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == phase = 2 => observation = Original(scenario, path, input)
EventuallyDone == <>(phase = 2)
====
