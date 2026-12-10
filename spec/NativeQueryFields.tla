-------------------------- MODULE NativeQueryFields --------------------------
EXTENDS Integers
CONSTANT Bug
Fields == 1..4
Parts == {"missing", "empty", "text"}
VARIABLES parts, present, valid, done, result
vars == <<parts, present, valid, done, result>>
Outcome(values, error) == [values |-> values, error |-> error]
Init == /\ parts \in [Fields -> Parts] /\ present \in BOOLEAN /\ valid \in BOOLEAN
        /\ done = FALSE /\ result = Outcome([i \in Fields |-> "nil"], FALSE)
Reference == Outcome([i \in Fields |->
    IF present /\ valid /\ parts[i] = "text" THEN parts[i] ELSE "nil"], present /\ ~valid)
Run == /\ ~done /\ done' = TRUE
       /\ result' = Outcome([i \in Fields |->
            LET j == IF Bug = "wrong-index" /\ i = 2 THEN 3 ELSE i
            IN IF present /\ valid /\ (parts[j] = "text" \/
                 (Bug = "keep-empty" /\ parts[j] = "empty")) THEN parts[j] ELSE "nil"],
            present /\ ~valid /\ Bug # "swallow-invalid")
       /\ UNCHANGED <<parts, present, valid>>
Finish == done /\ UNCHANGED vars
Spec == Init /\ [][Run \/ Finish]_vars /\ WF_vars(Run)
Parity == done => result = Reference
EventuallyDone == <>done
=============================================================================
