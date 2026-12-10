------------------------- MODULE NativeBoundedMap --------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
VARIABLES input, at, array, calls, failure
vars == <<input, at, array, calls, failure>>
Init == /\ input \in UNION {[1..n -> {0, 1, 2}] : n \in 0..2}
        /\ array = input /\ at = 1 /\ calls = <<>> /\ failure = 0
Done == at > Len(input) \/ failure # 0
Advance == /\ ~Done
           /\ calls' = IF Bug = "reverse-calls" THEN <<input[at]>> \o calls
                       ELSE Append(calls, input[at])
           /\ IF input[at] = 0
              THEN /\ failure' = at /\ at' = at
                   /\ array' = IF Bug = "lose-prefix" THEN input ELSE array
              ELSE /\ at' = at + 1 /\ UNCHANGED failure
                   /\ array' = [array EXCEPT ![at] = 10 + input[at]]
           /\ UNCHANGED input
Spec == Init /\ [][Advance \/ (Done /\ UNCHANGED vars)]_vars /\ WF_vars(Advance)
Failures == {i \in 1..Len(input) : input[i] = 0}
ReferenceFailure == IF Failures = {} THEN 0
                    ELSE CHOOSE i \in Failures : \A j \in Failures : i <= j
LastCall == IF ReferenceFailure = 0 THEN Len(input) ELSE ReferenceFailure
ReferenceArray == [i \in 1..Len(input) |->
    IF ReferenceFailure = 0 \/ i < ReferenceFailure THEN 10 + input[i] ELSE input[i]]
Parity == Done => /\ failure = ReferenceFailure /\ array = ReferenceArray
                  /\ calls = SubSeq(input, 1, LastCall)
EventuallyDone == <>Done
============================================================================
