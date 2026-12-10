---------------------------- MODULE NativeHostEach ---------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
VARIABLES input, at, prefix, calls, failure
vars == <<input, at, prefix, calls, failure>>

Outcomes == {"ok", "skip", "host-error", "range", "invalid-wire"}
Init == /\ input \in UNION {[1..n -> Outcomes] : n \in 0..4}
        /\ at = 1 /\ prefix = <<>> /\ calls = <<>> /\ failure = "none"
Done == at > Len(input) \/ failure # "none"
Value(i) == <<i, i + 1>>
Advance ==
    /\ ~Done
    /\ LET result == input[at]
           called == result # "range"
       IN /\ calls' = IF called /\ Bug # "omit-call" THEN Append(calls, at) ELSE calls
          /\ IF result \in {"ok", "skip"} \/ Bug = "skip-error"
             THEN /\ prefix' = IF result = "ok" THEN Append(prefix, Value(at)) ELSE prefix
                  /\ at' = at + 1 /\ UNCHANGED failure
             ELSE /\ failure' = result /\ UNCHANGED at
                  /\ prefix' = IF Bug = "lose-prefix" THEN <<>> ELSE prefix
    /\ UNCHANGED input
Spec == Init /\ [][Advance \/ (Done /\ UNCHANGED vars)]_vars /\ WF_vars(Advance)

Errors == {i \in 1..Len(input) : input[i] \notin {"ok", "skip"}}
FirstError == IF Errors = {} THEN Len(input) + 1
              ELSE CHOOSE i \in Errors : \A j \in Errors : i <= j
CallLimit == IF FirstError <= Len(input) /\ input[FirstError] # "range"
             THEN FirstError ELSE FirstError - 1
Parity ==
    Done => /\ at = FirstError
            /\ failure = IF FirstError > Len(input) THEN "none" ELSE input[FirstError]
            /\ calls = [i \in 1..CallLimit |-> i]
            /\ prefix = SelectSeq([i \in 1..(FirstError - 1) |->
                                     IF input[i] = "ok" THEN Value(i) ELSE <<>>],
                                    LAMBDA value : value # <<>>)
EventuallyDone == <>Done
=============================================================================
