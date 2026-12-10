---------------------------- MODULE NativeBinaryDfa --------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
VARIABLES input, at, state
vars == <<input, at, state>>
Alphabet == {44, 64, 65, 255}
Init == /\ input \in UNION {[1..n -> Alphabet] : n \in 0..6}
        /\ at = 1 /\ state = "start"
Done == at > Len(input)
Text(b) == b # 44 /\ b # 64
Read(q, b) ==
    CASE q = "start" -> IF Text(b) /\ (Bug # "drop-high" \/ b < 128) THEN "local" ELSE "dead"
      [] q = "local" -> IF b = 64 THEN "need-domain" ELSE IF Text(b) THEN "local" ELSE "dead"
      [] q = "need-domain" -> IF Text(b) THEN "domain" ELSE "dead"
      [] q = "domain" -> IF b = 44 THEN "start" ELSE IF Text(b) THEN "domain" ELSE "dead"
      [] OTHER -> "dead"
Advance == /\ ~Done /\ UNCHANGED input
           /\ at' = at + 1 /\ state' = Read(state, input[at])
Spec == Init /\ [][Advance \/ (Done /\ UNCHANGED vars)]_vars /\ WF_vars(Advance)
Address(s) == \E k \in 2..(Len(s)-1):
    /\ s[k] = 64
    /\ \A i \in 1..Len(s): i = k \/ Text(s[i])
RECURSIVE Addresses(_)
Addresses(s) ==
    \/ s = <<>>
    \/ Address(s)
    \/ \E k \in 4..Len(s):
         /\ s[k] = 44
         /\ Address(SubSeq(s, 1, k-1))
         /\ Addresses(SubSeq(s, k+1, Len(s)))
Accept == state \in {"start", "domain"}
          \/ (Bug = "accept-local" /\ state = "local")
          \/ (Bug = "accept-empty-domain" /\ state = "need-domain")
Parity == Done => (Accept <=> Addresses(input))
EventuallyDone == <>Done
=============================================================================
