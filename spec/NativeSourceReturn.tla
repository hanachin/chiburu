------------------------- MODULE NativeSourceReturn -------------------------
EXTENDS Integers
CONSTANT Bug
VARIABLES field, freshEscapes, returnSame, oldWrites, effect, done, result
vars == <<field, freshEscapes, returnSame, oldWrites, effect, done, result>>
Init == /\ field \in BOOLEAN /\ freshEscapes \in BOOLEAN /\ returnSame \in BOOLEAN
        /\ oldWrites \in BOOLEAN /\ effect \in {"none", "host", "raise"}
        /\ done = FALSE /\ result = [value |-> 0, escapes |-> FALSE, changes |-> FALSE, event |-> "none"]
CanJoin == /\ (returnSame \/ Bug = "different-return")
           /\ (~freshEscapes \/ Bug = "discard-escaped")
           /\ ~oldWrites
           /\ (effect = "none" \/ Bug = "drop-effect")
Reference == IF field
             THEN [value |-> IF returnSame THEN 200 ELSE 201, escapes |-> freshEscapes,
                   changes |-> oldWrites, event |-> effect]
             ELSE [value |-> 200, escapes |-> FALSE, changes |-> FALSE, event |-> "none"]
Run == /\ ~done /\ done' = TRUE
       /\ result' = IF CanJoin
                    THEN [value |-> 200, escapes |-> FALSE, changes |-> FALSE, event |-> "none"]
                    ELSE Reference
       /\ UNCHANGED <<field, freshEscapes, returnSame, oldWrites, effect>>
Finish == done /\ UNCHANGED vars
Spec == Init /\ [][Run \/ Finish]_vars /\ WF_vars(Run)
Parity == done => result = Reference
EventuallyDone == <>done
=============================================================================
