---- MODULE NativeArrayReturnJoin ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES left, right, arm, borrowed, frozen, merged, row, aliases, mutable, phase, result
Vars == <<left, right, arm, borrowed, frozen, merged, row, aliases, mutable, phase, result>>

Rows == {<<1>>, <<2>>, <<1, 2>>, <<2, 1>>}
Inputs == <<left, right, arm, borrowed, frozen>>
Init == /\ left \in Rows /\ right \in Rows /\ arm \in 1..2
        /\ borrowed \in BOOLEAN /\ frozen \in BOOLEAN /\ phase = "exits"
        /\ merged = FALSE /\ row = <<>> /\ aliases = FALSE /\ mutable = FALSE /\ result = <<>>

Selected == IF arm = 1 THEN left ELSE right
Compatible == /\ (~borrowed \/ Fault = "copy-borrowed")
              /\ (~frozen \/ Fault = "drop-freeze")
              /\ (Len(left) = Len(right) \/ Fault = "ignore-length")
Join == /\ phase = "exits" /\ phase' = "joined" /\ merged' = Compatible
        /\ row' = CASE merged' /\ Fault = "wrong-edge" -> left
                       [] merged' /\ Len(left) < Len(Selected) -> SubSeq(Selected, 1, Len(left))
                       [] OTHER -> Selected
        /\ aliases' = (borrowed /\ ~merged') /\ mutable' = (~frozen \/ merged')
        /\ UNCHANGED <<Inputs, result>>

\* The caller mutates the result, then observes its preexisting alias.
Observe(items, alias, writable) == <<items, writable, IF alias /\ writable THEN 7 ELSE items[1]>>
Use == /\ phase = "joined" /\ phase' = "done"
       /\ result' = Observe(row, aliases, mutable)
       /\ UNCHANGED <<Inputs, merged, row, aliases, mutable>>

Next == Join \/ Use \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => result = Observe(Selected, borrowed, ~frozen)
EventuallyDone == <>(phase = "done")
====
