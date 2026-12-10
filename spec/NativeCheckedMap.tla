------------------------- MODULE NativeCheckedMap --------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
VARIABLES input, at, mapped, failure
vars == <<input, at, mapped, failure>>
Init == /\ input \in UNION {[1..n -> {0, 1, 2}] : n \in 0..4}
        /\ at = 1 /\ mapped = <<>> /\ failure = 0
Done == at > Len(input) \/ failure # 0
Advance == /\ ~Done
           /\ IF input[at] = 0 /\ Bug # "skip-raise"
              THEN /\ failure' = at /\ UNCHANGED <<at, mapped>>
              ELSE /\ at' = at + 1
                   /\ mapped' = IF Bug = "reverse-output"
                                THEN <<10 + input[at]>> \o mapped
                                ELSE Append(mapped, 10 + input[at])
                   /\ UNCHANGED failure
           /\ UNCHANGED input
Spec == Init /\ [][Advance \/ (Done /\ UNCHANGED vars)]_vars /\ WF_vars(Advance)
Failures == {i \in 1..Len(input) : input[i] = 0}
ReferenceFailure == IF Failures = {} THEN 0
                    ELSE CHOOSE i \in Failures : \A j \in Failures : i <= j
ReferenceResult == [i \in 1..Len(input) |-> 10 + input[i]]
Observed == IF failure # 0 THEN IF Bug = "publish-prefix" THEN mapped ELSE <<>> ELSE mapped
Parity == Done => /\ failure = ReferenceFailure
                  /\ Observed = IF ReferenceFailure = 0 THEN ReferenceResult ELSE <<>>
EventuallyDone == <>Done
============================================================================
