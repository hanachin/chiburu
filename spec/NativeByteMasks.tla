--------------------------- MODULE NativeByteMasks ---------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
VARIABLES bytes, at, match
vars == <<bytes, at, match>>
Init == /\ bytes \in UNION {[1..n -> {37, 48, 103, 255}] : n \in 0..5}
        /\ at = 1 /\ match = <<>>
Hex(b) == b \in 48..57 \/ b \in 65..70 \/ b \in 97..102
Done == at + 2 > Len(bytes) \/ match # <<>>
Matches(i) == /\ bytes[i] = 37 /\ ~Hex(bytes[i + 1]) /\ ~Hex(bytes[i + 2])
Advance ==
    /\ ~Done /\ UNCHANGED bytes
    /\ IF Matches(at) /\ (Bug # "skip-high-byte" \/ bytes[at + 2] < 128)
       THEN /\ UNCHANGED at
            /\ match' = IF Bug = "wrong-end" THEN <<at - 1, at + 1>> ELSE <<at - 1, at + 2>>
       ELSE /\ UNCHANGED match
            /\ at' = at + 1
Spec == Init /\ [][Advance \/ (Done /\ UNCHANGED vars)]_vars /\ WF_vars(Advance)
Starts == {i \in 1..(Len(bytes) - 2) : Matches(i)}
First == CHOOSE i \in Starts : \A j \in Starts : i <= j
Parity == Done => match = IF Starts = {} THEN <<>> ELSE <<First - 1, First + 2>>
EventuallyDone == <>Done
=============================================================================
