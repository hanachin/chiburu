------------------------- MODULE NativeCheckedSpan -------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
VARIABLES expected, reply, calls, result
vars == <<expected, reply, calls, result>>

Missing == 0
HostError == 3
Pending == 4
InvalidWire == 5
Spans == {Missing, 1, 2} \* 1 and 2 stand for different concrete spans.

Init ==
    /\ expected \in Spans
    /\ reply \in Spans \cup {HostError}
    /\ calls = 0
    /\ result = Pending

Advance ==
    /\ result = Pending
    /\ calls' = calls + 1
    /\ UNCHANGED <<expected, reply>>
    /\ result' = CASE reply = HostError ->
                          IF Bug = "swallow-error" THEN expected ELSE reply
                   [] expected = reply -> expected
                   [] Bug = "accept-wrong-offset" /\ reply # Missing /\ expected # Missing -> expected
                   [] Bug = "accept-missing-match" /\ reply = Missing -> expected
                   [] OTHER -> InvalidWire

Spec == Init /\ [][Advance \/ (result # Pending /\ UNCHANGED vars)]_vars /\ WF_vars(Advance)
Parity == result # Pending =>
    /\ calls = 1
    /\ result = IF reply = HostError THEN reply
                 ELSE IF reply = expected THEN expected ELSE InvalidWire
EventuallyDone == <> (result # Pending)
=============================================================================
