---- MODULE NativeRegexpLookahead ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES bytes, negative, at, match
Vars == <<bytes, negative, at, match>>
Hex(b) == b \in 48..57 \/ b \in 65..70 \/ b \in 97..102
Ahead(i) == IF i + 2 <= Len(bytes) THEN Hex(bytes[i+1]) /\ Hex(bytes[i+2]) ELSE FALSE
Accepts(i) == bytes[i] = 37 /\ IF negative THEN ~Ahead(i) ELSE Ahead(i)
EngineAhead(i) ==
  IF Fault = "negate-each" /\ negative
  THEN IF i + 2 <= Len(bytes) THEN ~Hex(bytes[i+1]) /\ ~Hex(bytes[i+2]) ELSE TRUE
  ELSE IF negative THEN ~Ahead(i) ELSE Ahead(i)
HasHigh(i) == \E j \in i..Len(bytes) : j <= i+2 /\ bytes[j] > 127
EngineAccepts(i) ==
  /\ bytes[i] = 37
  /\ EngineAhead(i)
  /\ (Fault # "reject-short" \/ i + 2 <= Len(bytes))
  /\ (Fault # "skip-high" \/ ~HasHigh(i))
Init ==
  /\ bytes \in UNION {[1..n -> {37, 48, 103, 255}] : n \in 0..5}
  /\ negative \in BOOLEAN
  /\ at = 1
  /\ match = <<>>
Done == at > Len(bytes) \/ match # <<>>
Advance ==
  /\ ~Done
  /\ UNCHANGED <<bytes, negative>>
  /\ IF EngineAccepts(at)
     THEN /\ UNCHANGED at
          /\ match' = <<at-1, IF Fault = "consume-lookahead" THEN at+2 ELSE at>>
     ELSE /\ at' = at+1
          /\ UNCHANGED match
Spec == Init /\ [][Advance \/ (Done /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Advance)
Starts == {i \in 1..Len(bytes) : Accepts(i)}
First == CHOOSE i \in Starts : \A j \in Starts : i <= j
Parity == Done => match = IF Starts = {} THEN <<>> ELSE <<First-1, First>>
EventuallyDone == <>Done
====
