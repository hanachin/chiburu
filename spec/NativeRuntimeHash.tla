------------------------- MODULE NativeRuntimeHash --------------------------
EXTENDS Integers, Sequences
CONSTANT Bug
VARIABLES input, at, entries, failed
vars == <<input, at, entries, failed>>
Keys == 0..2
Values == 0..1
Missing == -1
Actions == [key : Keys, value : Values, ok : BOOLEAN]
Init == /\ input \in UNION {[1..n -> Actions] : n \in 0..3}
        /\ at = 1 /\ failed = FALSE
        /\ entries = [k \in Keys |-> Missing]
Done == at > Len(input) \/ failed
Advance == /\ ~Done
           /\ LET op == input[at]
                  write == op.ok \/ Bug = "write-failed"
              IN /\ entries' = IF write
                               THEN [entries EXCEPT ![op.key] =
                                   IF Bug = "erase-nil" /\ op.value = 0 THEN Missing
                                   ELSE IF Bug = "first-wins" /\ @ # Missing THEN @
                                   ELSE op.value]
                               ELSE entries
                 /\ failed' = ~op.ok
                 /\ at' = IF op.ok THEN at + 1 ELSE at
           /\ UNCHANGED input
Spec == Init /\ [][Advance \/ (Done /\ UNCHANGED vars)]_vars /\ WF_vars(Advance)
Errors == {i \in 1..Len(input) : ~input[i].ok}
Stop == IF Errors = {} THEN Len(input) + 1
        ELSE CHOOSE i \in Errors : \A j \in Errors : i <= j
Expected(key) == LET writes == {i \in 1..(Stop - 1) : input[i].key = key}
                 IN IF writes = {} THEN Missing
                    ELSE input[CHOOSE i \in writes : \A j \in writes : i >= j].value
Parity == Done => /\ failed = (Errors # {})
                  /\ entries = [key \in Keys |-> Expected(key)]
EventuallyDone == <>Done
============================================================================
