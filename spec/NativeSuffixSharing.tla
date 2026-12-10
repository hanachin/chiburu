---------------------------- MODULE NativeSuffixSharing ----------------------------
EXTENDS Integers, Sequences
CONSTANT Bug
VARIABLES test, left, right, checked, result
vars == <<test, left, right, checked, result>>
Trace(events, response) == [events |-> events, response |-> response]
Init == /\ test \in BOOLEAN /\ left \in 200..201 /\ right \in 200..201
        /\ checked = FALSE /\ result = Trace(<<>>, 0)
Reference == IF test THEN Trace(<<"h1", "h2">>, left) ELSE Trace(<<"h2">>, right)
SharedExit == IF left = right \/ Bug = "wrong-exit" THEN left ELSE right
Run == /\ ~checked /\ checked' = TRUE
       /\ LET choice == IF Bug = "swap-branch" THEN ~test ELSE test
              events == IF choice /\ Bug # "lost-host" THEN <<"h1", "h2">> ELSE <<"h2">>
          IN result' = Trace(events, IF choice THEN left ELSE SharedExit)
       /\ UNCHANGED <<test, left, right>>
Finish == checked /\ UNCHANGED vars
Spec == Init /\ [][Run \/ Finish]_vars /\ WF_vars(Run)
Parity == checked => result = Reference
EventuallyDone == <>checked
=============================================================================
